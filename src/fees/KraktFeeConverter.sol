// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PriceReference} from "../libraries/PriceReference.sol";
import {PoolDiscoveryValuation} from "../launch/PoolDiscoveryValuation.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktHook} from "../market/KraktHook.sol";
import {FeePrice} from "./FeePrice.sol";
import {FeeImplementation} from "./FeeImplementation.sol";
import {InkV1} from "./InkV1.sol";
import {KraktBurner} from "./KraktBurner.sol";
import {KraktSwap} from "../market/KraktSwap.sol";
import {KraktSwapQuoter} from "../lens/KraktSwapQuoter.sol";
import {KraktFeeVault} from "./KraktFeeVault.sol";

/// @notice Checks a stock or wrapper balance against its expected amount.
/// @dev The tolerance rounds down to zero for targets below one billion base units.
/// @param actual Observed amount in base units.
/// @param target Expected amount on the same scale.
/// @return True when the absolute difference is at most one part per billion of the target.
function withinStockTolerance(uint256 actual, uint256 target) pure returns (bool) {
    return (actual > target ? actual - target : target - actual) <= target / 1e9;
}

/// @title KraktFeeConverter
/// @custom:project Krakt
/// @notice Sets the size, timing and execution limits for fee sales by the vault.
/// @dev Prices are wei per base unit of the original asset, scaled by 2**96. The vault owner configures
/// the operator and policy. The factory owner controls upgrades of the converter proxy.
contract KraktFeeConverter is FeeImplementation {
    using SafeCast for uint256;
    using StateLibrary for IPoolManager;

    /// @notice Effective terms for one sale, determined by automatic pricing or an owner override.
    struct Limits {
        /// @notice Maximum input in original asset units. Zero disables sales.
        uint128 maxIn;
        /// @notice Minimum seconds between reference updates for this asset.
        uint32 interval;
        /// @notice Maximum price impact relative to a smaller quote, in basis points.
        uint16 maxImpactBps;
        /// @notice Lowest permitted ETH quote per original asset unit, scaled by 2**96.
        uint160 minPriceX96;
        /// @notice Highest permitted ETH quote per original asset unit, scaled by 2**96.
        uint160 maxPriceX96;
    }

    /// @notice Last accepted or bounded price sample for a fee asset.
    struct Reference {
        /// @notice Reference in wei per original asset unit, scaled by 2**96.
        uint160 price;
        /// @notice Unix timestamp of the last price update.
        uint48 updated;
    }

    /// @notice Execution parameters the vault uses after checking the operator's proposed route.
    struct Sale {
        /// @notice Original asset or approved ERC-4626 wrapper traded on the router.
        address input;
        /// @notice Quoted input amount in base units of the input token.
        uint256 units;
        /// @notice Minimum ETH proceeds in wei. Zero instructs the vault to skip execution.
        uint256 minimum;
    }

    /// @notice Previews a wrapper deposit after rounding of the underlying amount.
    /// @param input ERC-4626 wrapper.
    /// @param amount Underlying amount in base units.
    /// @param maximum Original upper bound on shares minted.
    /// @return units Positive shares whose underlying value remains within the stock rounding tolerance.
    function checkedShares(address input, uint256 amount, uint256 maximum) external view returns (uint256 units) {
        IERC4626 wrapper = IERC4626(input);
        units = wrapper.previewDeposit(amount);
        if (units == 0 || units > maximum || !withinStockTolerance(wrapper.convertToAssets(units), amount)) revert InvalidValue();
    }

    /// @notice Checks a wrapper's underlying asset and the current value of its shares.
    /// @param input ERC-4626 wrapper.
    /// @param asset Expected underlying token.
    /// @param units Number of wrapper shares in base units.
    /// @param amount Expected underlying value in base units.
    function checkBacking(address input, address asset, uint256 units, uint256 amount) external view {
        IERC4626 wrapper = IERC4626(input);
        if (wrapper.asset() != asset || !withinStockTolerance(wrapper.convertToAssets(units), amount)) revert InvalidValue();
    }

    /// @notice The swap router that carries out every sale.
    KraktSwap public immutable router;
    /// @notice The quoter that prices every sale.
    KraktSwapQuoter public immutable quoter;
    /// @notice The fee vault whose coins are sold.
    KraktFeeVault public immutable vault;
    /// @notice Operator authorized to request sales and buybacks subject to the configured limits.
    address public operator;
    /// @notice True while the owner has stopped sales. The KRAKT buyback stops too. Claims stay open.
    bool public paused;
    mapping(address asset => Limits) private _overrides;
    /// @notice Latest price reference and update time per asset, including reference-only steps.
    mapping(address asset => Reference) public feeReference;

    /// @notice The operator was changed.
    /// @param operator The new operator.
    event OperatorSet(address indexed operator);
    /// @notice The owner stopped or resumed sales.
    /// @param paused True when stopped.
    event Paused(bool paused);
    /// @notice The owner set fixed limits for an asset. All zeros mean the asset is not sold.
    /// @param asset Fee token subject to the manual sale limits.
    /// @param maxIn The most units one sale may take.
    /// @param interval The shortest time between two sales, in seconds.
    /// @param maxImpactBps The allowed price impact of one sale, in basis points.
    /// @param minPriceX96 The lowest accepted price, in wei per raw unit times 2**96.
    /// @param maxPriceX96 The highest accepted price, in wei per raw unit times 2**96.
    event LimitsSet(address indexed asset, uint128 maxIn, uint32 interval, uint16 maxImpactBps, uint160 minPriceX96, uint160 maxPriceX96);
    /// @notice A step sampled an asset's price.
    /// @param asset Sale token whose reference price was sampled.
    /// @param price The new reference price, in wei per raw unit times 2**96.
    /// @param salePermitted False when the step only updated the reference.
    event ReferenceSet(address indexed asset, uint160 price, bool salePermitted);

    /// @notice The caller is not the owner, the operator or the contract that the function requires.
    error Unauthorized();
    /// @notice Sales are paused, or the asset has no approved sale size right now.
    error Disabled();
    /// @notice An argument, address or setting is outside its allowed range.
    error InvalidValue();
    /// @notice The wait since the asset's last sample is not over.
    error TooSoon();
    /// @notice The quoted price is outside the asset's limits or below the operator's minimum.
    error PriceOutOfBounds();
    /// @notice The sale would move the price more than its limit allows.
    error InsufficientLiquidity();

    /// @notice Binds the converter to the quoter's router and that router's fee vault.
    /// @param quoter_ The swap quoter.
    /// @param operator_ The first operator.
    constructor(KraktSwapQuoter quoter_, address operator_)
        FeeImplementation(keccak256(abi.encode("krakt.converter.v1", quoter_, quoter_.router(), quoter_.router().feeVault())))
    {
        quoter = quoter_;
        router = quoter_.router();
        vault = router.feeVault();
        if (address(vault) == address(0) || vault.swapRouter() != address(router)) revert InvalidValue();
        _setOperator(operator_);
    }

    /// @notice Sets the proxy's operator and default sale policy during construction.
    /// @dev The second initializer argument is reserved.
    /// @param operator_ Account authorized to submit conversions and purchases.
    function initializeFeeProxy(address operator_, address) external override constructingProxy {
        _setOperator(operator_);
        salePace = SalePace(30, 300, 20, 2_000);
        saleGuard = SaleGuard(100, 500);
        priceRange = PriceRange(500, 300, 700);
        saleStep = SaleStep(20, 200);
        ratePace = RatePace(42, 50_000);
    }

    address private constant USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;
    address private constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address private constant USDT0 = 0x0200C29006150606B650577BBE7B6248F58470c1;
    uint256 private constant Q96 = 1 << 96;
    // Pricing sample only. A sale may be smaller or much larger than this amount.
    uint256 private constant SAMPLE_USD = 100;
    /// @notice Global parameters for automatic sale sizing and sampling.
    struct SalePace {
        /// @notice Minimum seconds between samples of one asset.
        uint32 interval;
        /// @notice Denominator of the backlog fraction, in seconds.
        uint32 targetSeconds;
        /// @notice Baseline sale size in whole US dollars.
        uint32 baseUsd;
        /// @notice Maximum share of qualified pool depth per sale, in basis points.
        uint16 depthFractionBps;
    }

    /// @notice How fast fee coins are sold. See `setSalePace`.
    SalePace public salePace = SalePace(30, 300, 20, 2_000);
    /// @notice The pace of automatic sales was set.
    /// @param interval The shortest time between two sales of an asset, in seconds.
    /// @param targetSeconds Denominator of the target backlog fraction, in seconds.
    /// @param baseUsd The usual size of one sale, in whole US dollars.
    /// @param depthFractionBps The part of the pool depth one sale may use, in basis points.
    event SalePaceSet(uint32 interval, uint32 targetSeconds, uint32 baseUsd, uint16 depthFractionBps);

    /// @notice Bound on trade impact for automatic sales and on reference movement for all sales.
    struct SaleGuard {
        /// @notice Maximum discount from the scaled smaller quote, in basis points.
        uint16 maxImpactBps;
        /// @notice Maximum price movement per observation in basis points. Zero disables the movement check.
        uint16 maxMoveBps;
    }

    /// @notice Current automatic impact bound and per-sample movement limit.
    SaleGuard public saleGuard = SaleGuard(100, 500);
    /// @notice The owner updated the impact and reference movement limits.
    /// @param maxImpactBps Maximum impact for automatic sales, in basis points.
    /// @param maxMoveBps Maximum movement per sample in basis points. Zero disables this check.
    event SaleGuardSet(uint16 maxImpactBps, uint16 maxMoveBps);
    /// @notice The price source for automatic limits. Zero until `configureInk`.
    PoolDiscoveryValuation public valuation;
    /// @notice Bounded ETH rate used when sizing automatic sales and buybacks.
    struct EthRate {
        /// @notice Wei worth one US dollar.
        uint208 weiPerUsd;
        /// @notice Unix timestamp of the rate update.
        uint48 updated;
    }

    /// @notice Most recent bounded ETH rate. Each observation is limited by elapsed time and a per-step cap.
    EthRate public ethRate;
    /// @notice The ETH/USD rate at an asset's last sample, in wei per dollar.
    mapping(address asset => uint256) public feeReferenceWeiPerUsd;
    /// @notice True when the owner set fixed limits for an asset instead of the automatic ones.
    mapping(address asset => bool) public manual;

    /// @notice Price tolerances around the reference derived from qualified liquidity.
    struct PriceRange {
        /// @notice Maximum deviation in either direction, in basis points.
        uint16 maxDeviationBps;
        /// @notice Additional downside allowance for a registered market, in basis points.
        uint16 marketExtraBps;
        /// @notice Alternative downside allowance for a KRAKT pair with two market fees, in basis points.
        uint16 kraktExtraBps;
    }

    /// @notice Permitted range around the automatic price reference.
    PriceRange public priceRange = PriceRange(500, 300, 700);
    /// @notice The price range of automatic sales was set.
    /// @param maxDeviationBps The most a sale price may differ from the approved pools, up or down, in basis points.
    /// @param marketExtraBps The extra room below it for a Krakt coin, whose own trade fees lower the price.
    /// @param kraktExtraBps The same for a Krakt coin paired with KRAKT, which pays the fees of two markets.
    event PriceRangeSet(uint16 maxDeviationBps, uint16 marketExtraBps, uint16 kraktExtraBps);

    /// @notice Limits on use of locked liquidity and execution slippage.
    struct SaleStep {
        /// @notice Share of a registered market's locked virtual input reserve available per automatic sale, in basis points.
        uint16 marketReserveBps;
        /// @notice Maximum shortfall from the route quote for all sales, in basis points.
        uint16 maxSlippageBps;
    }

    /// @notice Current reserve fraction and slippage limits.
    SaleStep public saleStep = SaleStep(20, 200);
    /// @notice The step limits of sales were set.
    /// @param marketReserveBps The part of a Krakt coin's locked reserve one sale may use, in basis points.
    /// @param maxSlippageBps The most a sale may return below its quote, in basis points.
    event SaleStepSet(uint16 marketReserveBps, uint16 maxSlippageBps);

    /// @notice Rate limits on changes to the shared wei-per-dollar reference.
    struct RatePace {
        /// @notice Maximum relative rate change per elapsed second, in parts per million.
        uint32 ppmPerSecond;
        /// @notice Maximum change in one observation, in parts per million.
        uint32 maxStepPpm;
    }

    /// @notice Rate adjustment limits, initially 42 parts per million per second and 5% per observation.
    RatePace public ratePace = RatePace(42, 50_000);
    /// @notice The pace of the shared ETH/USD rate was set.
    /// @param ppmPerSecond The most the rate moves per second since its last step, in millionths.
    /// @param maxStepPpm The most the rate moves in one step, in millionths.
    event RatePaceSet(uint32 ppmPerSecond, uint32 maxStepPpm);
    /// @notice Automatic limits were switched on for Ink.
    /// @param weiPerUsd The starting ETH/USD rate, in wei per dollar.
    /// @param valuation The price source.
    event InkConfigured(uint256 weiPerUsd, address indexed valuation);
    /// @notice An asset went back from fixed to automatic limits.
    /// @param asset Fee token returned to automatic pricing and sizing.
    event AutomaticLimitsRestored(address indexed asset);
    /// @notice The shared ETH/USD rate was updated.
    /// @param weiPerUsd The new rate, in wei per dollar.
    event EthRateSet(uint256 weiPerUsd);

    /// @notice Enables automatic sale limits once on Ink, using the approved stablecoin bridges.
    /// @dev Vault owner only. The valuation must return a qualified native price. The supplied rate seeds the first observation.
    /// @param nativePerUsd Initial wei per USD, positive and at most one ether.
    /// @param source Valuation contract configured for Ink USDC and the router's wrapped native token.
    function configureInk(uint256 nativePerUsd, address source) external onlyOwner {
        PoolDiscoveryValuation price = PoolDiscoveryValuation(source);
        if (
            block.chainid != 57073 || address(valuation) != address(0) || nativePerUsd == 0 || nativePerUsd > 1 ether
                || price.usdAsset() != USDC || price.usdScale() != 1e6 || price.weth() != router.wrappedNative() || !router.feeBridges(USDC)
                || !router.feeBridges(USDG) || !router.feeBridges(USDT0) || vault.krakt() == address(0)
                || address(vault.converter()) != address(this)
        ) revert InvalidValue();
        valuation = price;
        (uint256 live,) = _perDollar(address(0));
        if (live == 0) revert InvalidValue();
        _storeRate(nativePerUsd);
        emit InkConfigured(nativePerUsd, source);
    }

    /// @dev The valuation supplies the approved dollar scale or a qualified pool price. ETH always needs a pool.
    function _perDollar(address asset) private view returns (uint256 units, uint256 depth) {
        PoolDiscoveryValuation.Source source;
        bool qualified;
        (units, source, depth, qualified) = valuation.feePriceInfoDetailed(asset, 1 ether);
        bool dollar = asset != address(0) && source == PoolDiscoveryValuation.Source.Stable;
        if (!qualified || (!dollar && source != PoolDiscoveryValuation.Source.Pool) || depth < valuation.feePoolDepthUsd()) return (0, 0);
    }

    /// @dev Bounds the live rate relative to the last observation. A missing qualified rate disables automatic sales.
    /// Buybacks can still draw on the configured balance fraction. `behind` indicates the rate was clamped.
    function _nativeRate() private view returns (uint256 rate, uint256 depth, bool behind) {
        (rate, depth) = _perDollar(address(0));
        if (rate == 0) return (0, 0, false);
        EthRate memory last = ethRate;
        RatePace memory pace = ratePace;
        uint256 move = last.weiPerUsd * Math.min((block.timestamp - last.updated) * pace.ppmPerSecond, pace.maxStepPpm) / 1e6;
        uint256 bounded = Math.min(Math.max(rate, last.weiPerUsd - move), last.weiPerUsd + move);
        behind = bounded != rate;
        rate = bounded;
    }

    /// @dev Checkpoint the bounded rate and restart the elapsed-time allowance.
    function _storeRate(uint256 rate) private {
        ethRate = EthRate(rate.toUint208(), uint48(block.timestamp));
        emit EthRateSet(rate);
    }

    /// @notice Lets the burner advance the shared rate with each buyback step. Nobody else can move it outside a sale.
    function syncRate() external {
        if (msg.sender != vault.buybackWallet()) revert Unauthorized();
        if (address(valuation) == address(0)) return;
        (uint256 rate,,) = _nativeRate();
        if (rate != 0) _storeRate(rate);
    }

    /// @notice The most ETH the buyback may spend now, before the burner's own liquidity check.
    /// @dev The dollar rate only sizes a buy. Without a usable one the buyback goes on with its part of the held ETH.
    /// @return cap The amount in wei.
    function maxBuyWei() external view returns (uint256 cap) {
        uint256 weiPerUsd;
        if (address(valuation) != address(0)) (weiPerUsd,,) = _nativeRate();
        cap = KraktBurner(payable(vault.buybackWallet())).fundedBudget(weiPerUsd);
    }

    /// @notice Signed V1 accounting activates only after the V1 owner separately selects this vault
    /// and disables V1's own referral allocation. The V1 vault owes existing creditors independently.
    /// @return True when V1 sends platform fees to this vault with V1 referral allocation disabled.
    function v1RewardsActive() public view returns (bool) {
        return block.chainid == InkV1.CHAIN && InkV1.LEDGER.treasury() == address(vault) && InkV1.LEDGER.referralShareBps() == 0;
    }

    /// @notice Snapshots V1 ledger credit before a KraktSwap hop.
    /// @dev Returns zeros if V1 reward attribution is inactive. Otherwise the pool must use the pinned V1 adapter.
    /// @param poolId Identifier of the V1 pool used for the hop.
    /// @return token Registered market token.
    /// @return quote Market quote asset, or zero for ETH.
    /// @return prior Outstanding V1 credit of this vault in quote base units.
    function observeV1(bytes32 poolId) external view returns (address token, address quote, uint256 prior) {
        if (!v1RewardsActive()) return (address(0), address(0), 0);
        KraktHook.PoolConfig memory pool = KraktHook(payable(InkV1.HOOK)).poolConfig(poolId);
        if (pool.adapter != InkV1.ADAPTER || pool.token == address(0)) revert InvalidValue();
        return (pool.token, pool.quote, InkV1.LEDGER.quoteOwed(pool.quote, address(vault)));
    }

    /// @notice Bounds the V1 platform fee eligible for the order's reward recipients.
    /// @dev Excludes credit above the order's fee, including fees from nested project jobs. For a sale the
    /// calculation reconstructs the smallest gross output consistent with the net quote and V1 rounding.
    /// @param token Registered V1 token.
    /// @param quote V1 quote asset, or zero for ETH.
    /// @param prior V1 credit recorded before this hop.
    /// @param amountIn Exact swap input in base units.
    /// @param amountOut Net swap output in base units.
    /// @param buy True when the hop buys the registered token.
    /// @return Eligible fee in quote base units, capped by the increase in outstanding V1 credit.
    function eligibleV1(address token, address quote, uint256 prior, uint256 amountIn, uint256 amountOut, bool buy)
        external
        view
        returns (uint256)
    {
        if (!v1RewardsActive()) return 0;
        uint256 accrued = InkV1.LEDGER.quoteOwed(quote, address(vault));
        if (accrued <= prior) return 0;
        (address asset, address venue, uint16 platform, uint16 project,) = KraktMarket(InkV1.MARKET).tradeInfo(token);
        if (asset != quote || venue != InkV1.ADAPTER) revert InvalidValue();
        if (platform == 0) return 0;
        uint256 bps = uint256(platform) + project;
        uint256 gross = buy ? amountIn : Math.ceilDiv(amountOut * 10_000, 10_000 - bps);
        uint256 totalFee = Math.ceilDiv(gross * bps, 10_000);
        return Math.min(accrued - prior, totalFee * platform / bps);
    }

    /// @dev Resolve the registered market, never an arbitrary hook on an operator-supplied path.
    function _market(address asset) private view returns (address quote, KraktLiquidity adapter) {
        KraktBurner burner = KraktBurner(payable(vault.buybackWallet()));
        address venue;
        uint64 launched;
        if (asset != vault.krakt()) {
            (quote, venue,,, launched) = KraktHook(payable(vault.hook())).marketCore().tradeInfo(asset);
            if (launched != 0) {
                if (venue != KraktHook(payable(vault.hook())).adapter()) revert InvalidValue();
                return (quote, KraktLiquidity(venue));
            }
        }
        address v1 = burner.v1Market();
        if (v1 != address(0)) {
            (quote, venue,,, launched) = KraktMarket(v1).tradeInfo(asset);
            if (launched != 0 && venue == burner.adapter()) return (quote, KraktLiquidity(venue));
        }
        return (address(0), KraktLiquidity(address(0)));
    }

    /// @notice Checks whether a hop sells a registered token into its approved quote pool.
    /// @param hop Proposed market exit with the manager, pool parameters and token pair.
    /// @return True if the route matches the canonical pool and the quote is supported.
    function isMarketExit(KraktSwap.Hop calldata hop) external view returns (bool) {
        (address quote, KraktLiquidity adapter) = _market(hop.from);
        if (address(adapter) == address(0) || hop.to != quote || address(adapter.poolManager()) != hop.venue) return false;
        if (hop.from == vault.krakt() && quote != address(0)) return false;
        if (quote != address(0) && quote != router.wrappedNative() && quote != vault.krakt() && !router.feeBridges(quote)) return false;
        PoolKey memory key = adapter.poolKey(hop.from);
        (address a, address b) = hop.from < quote ? (hop.from, quote) : (quote, hop.from);
        return Currency.unwrap(key.currency0) == a && Currency.unwrap(key.currency1) == b && address(key.hooks) == hop.hooks
            && key.fee == hop.fee && key.tickSpacing == hop.tickSpacing;
    }

    /// @dev Convert a quote budget to launch-token units. Cap a step to `saleStep`'s part of its locked virtual input reserve.
    function _launchUnits(address asset, KraktLiquidity adapter, address quote, uint256 budget)
        private
        view
        returns (uint256 units, uint256 cap)
    {
        (uint160 sqrtPrice,,,) = adapter.poolManager().getSlot0(PoolIdLibrary.toId(adapter.poolKey(asset)));
        if (sqrtPrice == 0 || budget == 0) return (0, 0);
        uint128 locked = adapter.lockedLiquidityAt(asset, sqrtPrice);
        if (locked == 0) return (0, 0);
        units = PriceReference.quote(sqrtPrice, budget, quote < asset);
        uint256 reserve = asset < quote ? Math.mulDiv(locked, Q96, sqrtPrice) : Math.mulDiv(locked, sqrtPrice, Q96);
        cap = Math.mulDiv(reserve, saleStep.marketReserveBps, 10_000);
    }

    /// @dev Convert the sample ETH value into asset units. For KRAKT pairs apply both markets' reserve caps.
    function _marketBudget(address asset, address quote, KraktLiquidity adapter, uint256 eth)
        private
        view
        returns (uint256 units, uint256 cap)
    {
        uint256 budget;
        if (quote == address(0) || quote == router.wrappedNative()) {
            budget = eth;
        } else if (quote == vault.krakt()) {
            (, KraktLiquidity first) = _market(quote);
            (uint256 tokens, uint256 maxTokens) = _launchUnits(quote, first, address(0), eth);
            if (tokens == 0) return (0, 0);
            (units, cap) = _launchUnits(asset, adapter, quote, tokens);
            cap = Math.min(cap, Math.mulDiv(units, maxTokens, tokens));
            return (units, cap);
        } else {
            // Both approvals are required. A bridge alone never gives its coin a dollar price.
            uint256 scale = valuation.feeDollars(quote);
            if (scale == 0 || !router.feeBridges(quote)) return (0, 0);
            budget = SAMPLE_USD * scale;
        }
        return _launchUnits(asset, adapter, quote, budget);
    }

    /// @dev Size against the reviewed wrapper, then normalize back to raw underlying units.
    function _outsideUnits(address asset) private view returns (uint256 units, uint256 depth) {
        address wrapper = router.feeWrappers(asset);
        address input = wrapper == address(0) ? asset : wrapper;
        (units, depth) = _perDollar(input);
        units *= SAMPLE_USD;
        if (wrapper != address(0) && units != 0) {
            if (IERC4626(wrapper).asset() != asset) revert InvalidValue();
            units = IERC4626(wrapper).convertToAssets(units);
        }
    }

    /// @notice Effective per-sale and price limits. Zero capacity means there is no approved sale right now.
    /// @param asset Original fee token.
    /// @return maxIn Input cap in original token units, before checking the route or pause status.
    /// @return interval Minimum seconds between price observations.
    /// @return maxImpactBps Maximum price impact in basis points.
    /// @return minPriceX96 Minimum wei per original unit, scaled by 2**96.
    /// @return maxPriceX96 Maximum wei per original unit, scaled by 2**96.
    function limits(address asset)
        external
        view
        returns (uint128 maxIn, uint32 interval, uint16 maxImpactBps, uint160 minPriceX96, uint160 maxPriceX96)
    {
        (Limits memory lim,,) = _saleTerms(asset);
        return (lim.maxIn, lim.interval, lim.maxImpactBps, lim.minPriceX96, lim.maxPriceX96);
    }

    /// @notice Quotes the size and earliest sampling time for a batch before route checks.
    /// @param asset Original fee token.
    /// @param id Batch identifier for this asset.
    /// @return amount Maximum original token units available for this batch under current limits.
    /// @return nextAt Earliest Unix timestamp based on the last observation. Zero if unsampled, paused or exhausted.
    function suggestedSale(address asset, uint256 id) external view returns (uint128 amount, uint256 nextAt) {
        if (paused) return (0, 0);
        (uint256 total,, uint256 sold,,,,) = vault.batches(asset, id);
        if (sold == total) return (0, 0);
        (Limits memory lim,,) = _saleTerms(asset);
        amount = Math.min(total - sold, lim.maxIn).toUint128();
        Reference memory prev = feeReference[asset];
        if (prev.price != 0) nextAt = uint256(prev.updated) + lim.interval;
    }

    /// @notice Configures automatic sale frequency, backlog sizing and depth limits.
    /// @dev The larger of the baseline and the backlog fraction is subject to liquidity caps.
    /// @param interval Minimum seconds between samples of an asset, at least one.
    /// @param targetSeconds Target time in seconds used to size a step as interval divided by target time, from the interval to 30 days.
    /// @param baseUsd Positive baseline size in whole US dollars.
    /// @param depthFractionBps Share of qualified pool depth available per sale, from 1 to 10,000 basis points.
    function setSalePace(uint32 interval, uint32 targetSeconds, uint32 baseUsd, uint16 depthFractionBps) external onlyOwner {
        if (
            interval == 0 || targetSeconds < interval || targetSeconds > 30 days || baseUsd == 0
                || depthFractionBps == 0 || depthFractionBps > 10_000
        ) revert InvalidValue();
        salePace = SalePace(interval, targetSeconds, baseUsd, depthFractionBps);
        emit SalePaceSet(interval, targetSeconds, baseUsd, depthFractionBps);
    }

    /// @notice Sets the impact bound for automatic sales and the movement bound for all price observations.
    /// @param maxImpactBps Maximum discount from a scaled smaller quote, from 1 to 1,000 basis points.
    /// @param maxMoveBps Maximum movement per observation, below 10,000 basis points. Larger moves advance
    /// the reference without selling. Zero disables this check only.
    function setSaleGuard(uint16 maxImpactBps, uint16 maxMoveBps) external onlyOwner {
        if (maxImpactBps == 0 || maxImpactBps > 1_000 || maxMoveBps >= 10_000) revert InvalidValue();
        saleGuard = SaleGuard(maxImpactBps, maxMoveBps);
        emit SaleGuardSet(maxImpactBps, maxMoveBps);
    }

    /// @notice Sets the price range for automatic sales. Each downside allowance plus the base must be below 10,000 bps.
    /// @param maxDeviationBps Base tolerance in either direction, from 1 to 5,000 basis points.
    /// @param marketExtraBps Additional downside allowance for registered markets, in basis points.
    /// @param kraktExtraBps Alternative downside allowance for markets paired with KRAKT, in basis points.
    function setPriceRange(uint16 maxDeviationBps, uint16 marketExtraBps, uint16 kraktExtraBps) external onlyOwner {
        if (
            maxDeviationBps == 0 || maxDeviationBps > 5_000 || uint256(maxDeviationBps) + marketExtraBps >= 10_000
                || uint256(maxDeviationBps) + kraktExtraBps >= 10_000
        ) revert InvalidValue();
        priceRange = PriceRange(maxDeviationBps, marketExtraBps, kraktExtraBps);
        emit PriceRangeSet(maxDeviationBps, marketExtraBps, kraktExtraBps);
    }

    /// @notice Sets the largest sale of a Krakt coin and how far below its quote a sale may return.
    /// @param marketReserveBps The part of the coin's locked reserve, 1 to 10,000 basis points.
    /// @param maxSlippageBps The most below the quote, up to 5,000 basis points. Holds for fixed limits too.
    function setSaleStep(uint16 marketReserveBps, uint16 maxSlippageBps) external onlyOwner {
        if (marketReserveBps == 0 || marketReserveBps > 10_000 || maxSlippageBps > 5_000) revert InvalidValue();
        saleStep = SaleStep(marketReserveBps, maxSlippageBps);
        emit SaleStepSet(marketReserveBps, maxSlippageBps);
    }

    /// @notice Sets how fast the shared ETH/USD rate follows the pools.
    /// @param ppmPerSecond The most it moves per second since its last step, 1 to 1,000,000 millionths.
    /// @param maxStepPpm The most it moves in one step, 1 to 500,000 millionths (50%).
    function setRatePace(uint32 ppmPerSecond, uint32 maxStepPpm) external onlyOwner {
        if (ppmPerSecond == 0 || ppmPerSecond > 1_000_000 || maxStepPpm == 0 || maxStepPpm > 500_000) revert InvalidValue();
        ratePace = RatePace(ppmPerSecond, maxStepPpm);
        emit RatePaceSet(ppmPerSecond, maxStepPpm);
    }

    /// @dev A manual override bypasses automatic pricing. ETH and wrapped ETH require no sale.
    function _saleTerms(address asset) private view returns (Limits memory lim, uint256 rate, bool behind) {
        if (manual[asset]) return (_overrides[asset], 0, false);
        if (address(valuation) == address(0) || asset == address(0) || asset == router.wrappedNative()) {
            return (lim, 0, false);
        }
        uint256 depth;
        (rate, depth, behind) = _nativeRate();
        if (rate != 0) lim = _automaticLimits(asset, rate * SAMPLE_USD, depth);
    }

    /// @dev Apply the tighter of the registered market reserve and qualified depth limits to the desired sale.
    function _automaticLimits(address asset, uint256 eth, uint256 depth) private view returns (Limits memory lim) {
        uint256 units;
        uint256 lockedCap = type(uint128).max;
        PriceRange memory range = priceRange;
        uint256 below = range.maxDeviationBps;
        // A registered market must always respect its locked reserve, even if listed as a dollar.
        (address quote, KraktLiquidity adapter) = _market(asset);
        if (address(adapter) != address(0)) {
            (units, lockedCap) = _marketBudget(asset, quote, adapter, eth);
            below += quote == vault.krakt() ? range.kraktExtraBps : range.marketExtraBps;
        } else {
            uint256 tokenDepth;
            (units, tokenDepth) = _outsideUnits(asset);
            depth = Math.min(depth, tokenDepth);
        }
        if (units == 0 || lockedCap == 0) return lim;
        // Derive the price from the unmodified sample, never from a liquidity-clipped sale amount.
        uint256 price = Math.mulDiv(eth, Q96, units);
        if (price < 2 || price > type(uint160).max) return lim;
        uint256 highest = price * (10_000 + uint256(range.maxDeviationBps)) / 10_000;
        if (highest > type(uint160).max) return lim;
        SalePace memory pace = salePace;
        uint256 desired = Math.max(
            Math.mulDiv(units, pace.baseUsd, SAMPLE_USD),
            Math.mulDiv(vault.pendingSale(asset), pace.interval, pace.targetSeconds, Math.Rounding.Ceil)
        );
        uint256 depthUsd = Math.mulDiv(depth, pace.depthFractionBps, 10_000);
        uint256 depthCap = Math.mulDiv(units, depthUsd, SAMPLE_USD * 1 ether);
        uint256 cap = Math.min(Math.min(desired, lockedCap), Math.min(depthCap, type(uint128).max));
        return Limits(
            cap.toUint128(), pace.interval, saleGuard.maxImpactBps, (price * (10_000 - below) / 10_000).toUint160(), highest.toUint160()
        );
    }

    /// @notice Removes the owner's fixed limits, so the asset follows the automatic ones again.
    /// @param asset Fee token whose manual sale limits should be removed.
    function restoreAutomatic(address asset) external onlyOwner {
        delete _overrides[asset];
        delete manual[asset];
        emit AutomaticLimitsRestored(asset);
    }

    /// @notice The owner of the fee vault, who also controls this contract.
    /// @return Current vault owner.
    function owner() public view returns (address) {
        return vault.owner();
    }

    /// @dev Restricts policy changes to the current vault owner.
    modifier onlyOwner() {
        if (msg.sender != owner()) revert Unauthorized();
        _;
    }

    /// @notice Changes the wallet that may start sales and buybacks.
    /// @param next The new operator. It cannot be the owner, the treasury, the signer or one of the fee contracts.
    function setOperator(address next) external onlyOwner {
        _setOperator(next);
    }

    /// @dev Verify operator separation against current owner, treasury, signer and fee contract addresses.
    function _setOperator(address next) private {
        if (
            next == address(0) || next == owner() || next == vault.treasury() || next == vault.buybackWallet()
                || next == vault.attributionSigner() || next == address(vault) || next == address(this)
        ) revert InvalidValue();
        operator = next;
        emit OperatorSet(next);
    }

    /// @notice Pauses or resumes sale planning and buybacks. Claims and WETH unwrapping remain available.
    /// @param value True to pause.
    function setPaused(bool value) external onlyOwner {
        paused = value;
        emit Paused(value);
    }

    /// @notice Applies fixed sale limits to a single asset.
    /// @dev Vault owner only. Disabling sales clears the reference and ignores the remaining parameters.
    /// A nonzero override preserves the previous reference and sample time.
    /// @param asset Original token, excluding wrapped native tokens for active sales.
    /// @param maxIn Maximum input in token base units. Zero disables sales of this asset.
    /// @param interval Minimum seconds between samples, at least one.
    /// @param maxImpactBps Maximum discount from a scaled smaller quote, from 1 to 1,000 basis points.
    /// @param minPriceX96 Positive lower price bound in wei per original unit, scaled by 2**96.
    /// @param maxPriceX96 Upper price bound on the same scale, at least the lower bound.
    function setLimits(address asset, uint128 maxIn, uint32 interval, uint16 maxImpactBps, uint160 minPriceX96, uint160 maxPriceX96)
        external
        onlyOwner
    {
        manual[asset] = true;
        if (maxIn == 0) {
            delete _overrides[asset];
            delete feeReference[asset];
            delete feeReferenceWeiPerUsd[asset];
            emit LimitsSet(asset, 0, 0, 0, 0, 0);
            return;
        }
        if (
            asset.code.length == 0 || asset == router.wrappedNative() || interval == 0 || maxImpactBps == 0 || maxImpactBps > 1_000
                || minPriceX96 == 0 || minPriceX96 > maxPriceX96
        ) revert InvalidValue();
        _overrides[asset] = Limits(maxIn, interval, maxImpactBps, minPriceX96, maxPriceX96);
        emit LimitsSet(asset, maxIn, interval, maxImpactBps, minPriceX96, maxPriceX96);
    }

    /// @notice Checks a proposed fee sale and updates the applicable price references.
    /// @dev Only the vault may submit the operator's request. The first observation, a large asset move or
    /// a lagging ETH rate can update reference data without permitting a sale.
    /// @param caller Operator that called the vault.
    /// @param asset Original fee token before wrapping.
    /// @param amount Requested sale in original token base units.
    /// @param least Positive minimum ETH output in wei requested by the operator.
    /// @param deadline Last valid Unix timestamp, no more than ten minutes ahead.
    /// @param paths Candidate routes to ETH with their input shares.
    /// @return sale Approved input and ETH minimum. A zero minimum means no swap may execute.
    function planSale(address caller, address asset, uint128 amount, uint256 least, uint256 deadline, KraktSwap.Path[] calldata paths)
        external
        returns (Sale memory sale)
    {
        if (msg.sender != address(vault) || caller != operator) revert Unauthorized();
        (Limits memory lim, uint256 rate, bool behind) = _saleTerms(asset);
        if (paused || lim.maxIn == 0) revert Disabled();
        if (amount == 0 || amount > lim.maxIn || least == 0 || deadline < block.timestamp || deadline > block.timestamp + 10 minutes) {
            revert InvalidValue();
        }
        Reference memory prev = feeReference[asset];
        if (prev.price != 0 && block.timestamp < uint256(prev.updated) + lim.interval) revert TooSoon();

        sale.input = router.feeWrappers(asset);
        if (asset == vault.krakt() && sale.input != address(0)) revert InvalidValue();
        if (sale.input == address(0)) {
            sale.input = asset;
            sale.units = amount;
        } else {
            IERC4626 wrapper = IERC4626(sale.input);
            if (wrapper.asset() != asset) revert InvalidValue();
            sale.units = wrapper.previewDeposit(amount);
            if (sale.units == 0 || !close(wrapper.convertToAssets(sale.units), amount)) revert InvalidValue();
        }

        uint128 expected = quoter.quoteFees(sale.input, address(0), sale.units, paths).toUint128();
        if (expected < least) revert PriceOutOfBounds();
        uint160 price = ((uint256(expected) << 96) / amount).toUint160();
        if (rate != 0) _storeRate(rate);
        if (price < lim.minPriceX96 || price > lim.maxPriceX96) {
            // Sell nothing, but keep this step so the rate catches up with a real ETH move by itself.
            if (behind) return sale;
            revert PriceOutOfBounds();
        }
        uint256 depthFloor = _depthFloor(sale.input, sale.units, lim.maxImpactBps, paths);
        if (expected < depthFloor) revert InsufficientLiquidity();

        // An ETH move alone never counts as a move of the coin. After a larger move of the coin itself the reference
        // follows by one step at a time, so sales go on without the owner. The minimum is always in current wei.
        uint256 floor;
        uint256 ceiling = type(uint160).max;
        uint256 step = saleGuard.maxMoveBps;
        if (step != 0) {
            uint256 basis = FeePrice.sale(prev.price, price, feeReferenceWeiPerUsd[asset], rate);
            floor = Math.ceilDiv(basis * (10_000 - step), 10_000);
            ceiling = Math.min(ceiling, basis * (10_000 + step) / 10_000);
        }
        uint160 next = prev.price == 0 ? price : Math.min(Math.max(price, floor), ceiling).toUint160();
        feeReference[asset] = Reference(next, uint48(block.timestamp));
        feeReferenceWeiPerUsd[asset] = rate;
        bool execute = prev.price != 0 && price >= floor && price <= ceiling;
        emit ReferenceSet(asset, next, execute);
        if (!execute) return sale;

        uint256 refFloor = Math.mulDiv(Math.max(floor, lim.minPriceX96), amount, 1 << 96, Math.Rounding.Ceil);
        sale.minimum = Math.max(Math.max(depthFloor, refFloor), Math.max(least, Math.ceilDiv(uint256(expected) * (10_000 - uint256(saleStep.maxSlippageBps)), 10_000)));
    }

    /// @dev Compare the actual order to a one-tenth probe through the same paths and include this floor in execution.
    function _depthFloor(address input, uint256 units, uint16 impact, KraktSwap.Path[] calldata paths) private returns (uint256) {
        uint256 probe = Math.max(1, units / 10);
        uint128 small = quoter.quoteFees(input, address(0), probe, paths).toUint128();
        if (small == 0) revert InsufficientLiquidity();
        uint256 scaled = Math.mulDiv(small, units, probe, Math.Rounding.Ceil);
        return Math.mulDiv(scaled, 10_000 - impact, 10_000, Math.Rounding.Ceil);
    }

    /// @notice Whether an amount is close enough to its target for a share-based stock coin.
    /// @param actual The measured amount.
    /// @param target The expected amount.
    /// @return True within the rounding allowance.
    function close(uint256 actual, uint256 target) public pure returns (bool) {
        return withinStockTolerance(actual, target);
    }
}
