// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IV3PoolFactory, IV3PoolState, V3PoolDiscovery} from "../libraries/V3PoolDiscovery.sol";
import {V4PoolDiscovery} from "../libraries/V4PoolDiscovery.sol";
import {PriceReference} from "../libraries/PriceReference.sol";

/// @title IUsdAssetDecimals
/// @custom:project Krakt
/// @notice Reads the decimal precision of a token used as a dollar reference.
interface IUsdAssetDecimals {
    /// @notice The token's decimals.
    /// @return The number of decimals.
    function decimals() external view returns (uint8);
}

/// @title IV3PoolTokens
/// @custom:project Krakt
/// @notice The pair and fee tier of a Uniswap v3 pool, used to confirm a route's pool against the factory.
interface IV3PoolTokens {
    /// @notice The pool's first token, the one with the lower address.
    /// @return The token address.
    function token0() external view returns (address);

    /// @notice The pool's second token, the one with the higher address.
    /// @return The token address.
    function token1() external view returns (address);

    /// @notice The pool's fee tier.
    /// @return The fee, in hundredths of a basis point.
    function fee() external view returns (uint24);
}

/// @title PoolDiscoveryValuation
/// @custom:project Krakt
/// @notice Converts 18-decimal USD values into quote base units for launch pricing and fee settlement.
/// @dev Launch routes use pool discovery and may use configured fallback rates. Fee valuations use only
/// approved pools and dollar assets. Both paths estimate value at the queried block.
contract PoolDiscoveryValuation is Ownable2Step {
    /// @notice Origin of a valuation. Check `qualified` separately for the applicable liquidity and depth criteria.
    /// @dev `None` means unpriced, `Stable` values a dollar asset at par, `Pool` uses pool observations,
    /// and `Fallback` identifies a launch route that used an owner-configured rate.
    enum Source {
        None,

        Stable,

        Pool,

        Fallback
    }

    /// @notice One leg of an explicit valuation route passed to `amountForUsdVia`.
    struct PriceHop {
        /// @notice `HOP_V4` or `HOP_V3`. Any other value makes the route unusable.
        uint8 kind;
        /// @notice The v3 pool, for a `HOP_V3` leg. It must be the factory's pool for its pair and fee.
        address pool;
        /// @notice The v4 pool key, for a `HOP_V4` leg.
        PoolKey key;
    }

    /// @notice The depth and provenance of one pricing leg.
    struct HopAssessment {
        /// @notice Input the leg can take at about 1% price impact, in USD with 18 decimals.
        uint256 depthUsd;
        /// @notice Whether a pool priced the leg.
        bool priceConfirmed;
        /// @notice Whether the leg rests on an owner-set fallback rate.
        bool usedFallback;
    }

    /// @notice Owner-approved pool used to price fees.
    struct FeePool {
        /// @notice The pool contract of a v3-style exchange, or zero for a Uniswap v4 pool.
        address pool;
        /// @notice The v4 pool key. For a v3-style pool only its two currencies, with the other fields zero.
        PoolKey key;
    }

    /// @notice Maximum approved fee pools per asset.
    uint256 public constant MAX_FEE_POOLS = 8;
    /// @dev Maximum number of pool hops from a priced asset to an approved dollar asset.
    uint256 private constant MAX_FEE_HOPS = 3;
    /// @notice `PriceHop.kind` of a Uniswap v4 leg.
    uint8 public constant HOP_V4 = 1;
    /// @notice `PriceHop.kind` of a Uniswap v3 leg.
    uint8 public constant HOP_V3 = 2;
    /// @notice Window of the v3 time-weighted average price, in seconds (30 minutes).
    uint32 public constant TWAP_SECONDS = 1_800;
    /// @notice Minimum v4-to-v3 liquidity ratio for preferring v4 when both pools have prices.
    /// A v3 time-weighted price meeting the depth floor always takes precedence.
    uint256 public constant V3_PREFERENCE = 10;
    /// @dev Approximate one percent price impact by taking half a percent of the virtual input reserve.
    uint256 private constant IMPACT_DIVISOR = 200;
    /// @notice The Uniswap v4 `StateView` contract that reads v4 pool state.
    IStateView public immutable stateView;
    /// @notice The chain's USD stablecoin, valued at exactly $1.
    address public immutable usdAsset;
    /// @notice 10 to the power of `usdAsset`'s decimals.
    uint256 public immutable usdScale;
    /// @notice Minimum in-range liquidity for each leg of a qualified default launch route. Zero disables this
    /// check. Explicit pool hops are checked for depth independently.
    uint128 public minLiquidity;
    /// @notice Minimum depth at approximately 1% price impact, in 18-decimal USD. Applies to launch routes and
    /// to qualification of the aggregate fee price. Zero disables this check.
    uint256 public minDepthUsd;
    /// @notice Owner-set rate used when no pool prices a quote, in the quote's base units per 1 USD. Zero for none.
    mapping(address quote => uint256 amount) public fallbackQuotePerUsd;
    /// @notice The Uniswap v3 factory. Zero until `configureV3`, and v3 pools are not used until then.
    address public v3Factory;
    /// @notice The chain's wrapped native ETH, which stands for native ETH in v3 pools.
    address public weth;

    /// @notice Base units per dollar for assets valued at par in fee pricing. Zero means unapproved.
    mapping(address coin => uint256 scale) public feeDollars;
    /// @dev The approved pools of each asset. Native ETH is the zero address.
    mapping(address asset => FeePool[]) private _feePools;
    /// @dev The assets with a non-empty list.
    address[] private _feeAssets;
    /// @notice Minimum depth of each candidate fee route at approximately 1% price impact, in 18-decimal USD.
    uint256 public feePoolDepthUsd = 100 ether;
    /// @notice Maximum spread between the two central fee quotes, in basis points of the lower quote.
    uint16 public feePoolSpreadBps = 500;

    /// @notice Emitted when the owner sets `minLiquidity`.
    /// @param minLiquidity The new floor, in the pool's liquidity units.
    event MinLiquiditySet(uint128 minLiquidity);

    /// @notice Emitted when the owner updates fee route depth and spread thresholds.
    /// @param minDepthUsd The least depth of a pool at 1% price impact, in USD with 18 decimals.
    /// @param maxSpreadBps The most the two middle prices may differ, in basis points.
    event FeePoolRulesSet(uint256 minDepthUsd, uint16 maxSpreadBps);

    /// @notice Emitted when the owner sets `minDepthUsd`.
    /// @param minDepthUsd The new floor, in USD with 18 decimals.
    event MinDepthUsdSet(uint256 minDepthUsd);

    /// @notice Emitted once, when the owner configures v3.
    /// @param factory The Uniswap v3 factory.
    /// @param weth The chain's wrapped native ETH.
    event V3Configured(address indexed factory, address indexed weth);

    /// @notice Emitted when the owner sets a quote's fallback rate.
    /// @param quote The quote token, or zero for native ETH.
    /// @param quotePerUsd The new rate, in the quote's base units per 1 USD. Zero removes it.
    event FallbackRateSet(address indexed quote, uint256 quotePerUsd);

    /// @notice Emitted when the owner replaces the pools that price an asset for fee sales.
    /// @param asset The asset, or zero for native ETH.
    /// @param pools The new list, empty when the asset was removed.
    event FeePoolsSet(address indexed asset, FeePool[] pools);

    /// @notice Emitted when the owner adds or removes a dollar reference for fee pricing.
    /// @param coin Token whose eligibility as a dollar reference changed.
    /// @param approved Whether it now counts as one dollar.
    event FeeDollarSet(address indexed coin, bool approved);

    /// @notice A pool or a coin cannot be approved to price fees.
    error InvalidFeePool();
    /// @notice A required contract has no code or a fee pricing threshold is out of range.
    error InvalidValuation();
    /// @notice `configureV3` is called a second time.
    error AlreadyConfigured();

    /// @notice Creates the valuation contract.
    /// @dev Reads `usdAsset`'s decimals once. Reverts with `InvalidValuation` when `stateView_` or `usdAsset_` has
    /// no code.
    /// @param owner_ The owner, who sets the floors and fallback rates.
    /// @param stateView_ The Uniswap v4 `StateView` contract.
    /// @param usdAsset_ The chain's USD stablecoin.
    constructor(address owner_, address stateView_, address usdAsset_) Ownable(owner_) {
        if (stateView_.code.length == 0 || usdAsset_.code.length == 0) revert InvalidValuation();
        stateView = IStateView(stateView_);
        usdAsset = usdAsset_;
        usdScale = 10 ** uint256(IUsdAssetDecimals(usdAsset_).decimals());
        feeDollars[usdAsset_] = usdScale;
    }

    /// @notice Enables v3 pool discovery for launch pricing. Can be configured only once.
    /// @dev Only the owner. Reverts with `AlreadyConfigured` when v3 is already configured and with
    /// `InvalidValuation` when either address has no code.
    /// @param factory_ The Uniswap v3 factory.
    /// @param weth_ The chain's wrapped native ETH.
    function configureV3(address factory_, address weth_) external onlyOwner {
        if (v3Factory != address(0)) revert AlreadyConfigured();
        if (factory_.code.length == 0 || weth_.code.length == 0) revert InvalidValuation();
        v3Factory = factory_;
        weth = weth_;
        emit V3Configured(factory_, weth_);
    }

    /// @notice Sets the raw in-range liquidity floor for every leg of a qualified default route. Only the owner.
    /// @param minLiquidity_ The floor, in the pool's liquidity units. Zero disables it.
    function setMinLiquidity(uint128 minLiquidity_) external onlyOwner {
        minLiquidity = minLiquidity_;
        emit MinLiquiditySet(minLiquidity_);
    }

    /// @notice Sets the depth floor at 1% price impact for every leg of a qualified route. Only the owner.
    /// @param minDepthUsd_ The floor, in USD with 18 decimals. Zero disables it.
    function setMinDepthUsd(uint256 minDepthUsd_) external onlyOwner {
        minDepthUsd = minDepthUsd_;
        emit MinDepthUsdSet(minDepthUsd_);
    }

    /// @notice Sets depth and spread requirements for approved fee pools. Owner only.
    /// @param minDepthUsd_ Minimum depth per route at approximately 1% price impact, at least $1 in 18-decimal USD.
    /// @param maxSpreadBps_ Maximum difference between the two central quotes, relative to the lower quote,
    /// in basis points. Capped at 5,000. A wider spread yields no price for an even number of quotes.
    function setFeePoolRules(uint256 minDepthUsd_, uint16 maxSpreadBps_) external onlyOwner {
        if (minDepthUsd_ < 1 ether || maxSpreadBps_ > 5_000) revert InvalidValuation();
        (feePoolDepthUsd, feePoolSpreadBps) = (minDepthUsd_, maxSpreadBps_);
        emit FeePoolRulesSet(minDepthUsd_, maxSpreadBps_);
    }

    /// @notice Sets a fallback launch rate for an asset. Owner only.
    /// @dev Launch routes that use a fallback cannot qualify. `referenceAmount` uses this rate independently
    /// of pool availability for assets other than `usdAsset`.
    /// @param quote The quote token, or zero for native ETH.
    /// @param quotePerUsd_ The rate, in the quote's base units per 1 USD. Zero removes it.
    function setFallbackRate(address quote, uint256 quotePerUsd_) external onlyOwner {
        fallbackQuotePerUsd[quote] = quotePerUsd_;
        emit FallbackRateSet(quote, quotePerUsd_);
    }

    /// @notice Converts USD using the configured USD asset or the owner's fallback rate.
    /// @dev This reference is independent of current pool prices.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return The quote amount, in the quote's base units. Zero for a quote with no fallback rate.
    function referenceAmount(address quote, uint256 usdValue) external view returns (uint256) {
        return (quote == usdAsset ? usdScale : fallbackQuotePerUsd[quote]) * usdValue / 1 ether;
    }

    /// @notice The quote amount worth `usdValue`, from the default routes, qualified or not.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    function amountForUsd(address quote, uint256 usdValue) external view returns (uint256 quoteAmount) {
        (quoteAmount,,,,) = _priceDetailed(quote, usdValue);
    }

    /// @notice The default-route valuation with its source and the route's raw liquidity.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    /// @return source Where the price came from.
    /// @return liquidity The smallest raw in-range liquidity of the chosen route's legs. The largest value for
    /// `usdAsset`, zero for a fallback rate.
    function priceInfo(address quote, uint256 usdValue) external view returns (uint256 quoteAmount, Source source, uint128 liquidity) {
        (quoteAmount, source, liquidity,,) = _priceDetailed(quote, usdValue);
    }

    /// @notice The default-route valuation with its source, its depth, and whether every leg meets the floors.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when nothing prices it.
    /// @return source Where the price came from.
    /// @return depthUsd The smallest depth at 1% price impact of the chosen route's legs, in USD with 18 decimals.
    /// The largest value for `usdAsset`, zero for a route resting on a fallback rate.
    /// @return qualified Whether every leg of the chosen route was priced by a pool and meets `minDepthUsd` and
    /// `minLiquidity`.
    function priceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, Source source, uint256 depthUsd, bool qualified)
    {
        (quoteAmount, source,, depthUsd, qualified) = _priceDetailed(quote, usdValue);
    }

    /// @notice Prices an amount for fee settlement through approved pools or dollar assets.
    /// @dev Uses current pool prices along routes of up to three hops. Discards routes below `feePoolDepthUsd`
    /// then checks the aggregate depth against `minDepthUsd`. Launch fallback rates are excluded.
    /// @param quote The asset, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The amount in the asset's base units. Zero when its approved pools give no price now.
    /// @return source `Stable` for an approved dollar coin, `Pool` for a pool price, `None` without a price.
    /// @return depthUsd Lower median route depth in 18-decimal USD, or the maximum uint256 for a dollar asset.
    /// @return qualified Whether there is a price and the depth meets `minDepthUsd`.
    function feePriceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, Source source, uint256 depthUsd, bool qualified)
    {
        (quoteAmount, depthUsd) = _feeValue(quote, usdValue, 0);
        if (quoteAmount == 0) return (0, Source.None, 0, false);
        source = feeDollars[quote] != 0 ? Source.Stable : Source.Pool;
        qualified = depthUsd >= minDepthUsd;
    }

    /// @notice Adds or removes an asset valued at one dollar for fee pricing. Owner only.
    /// @dev The primary `usdAsset` is permanent. Native ETH, its configured wrapper and assets with fee pools
    /// cannot be registered as dollar assets.
    /// @param coin Token whose decimal precision defines one dollar of base units.
    /// @param approved True to value the asset at par, false to remove that designation.
    function setFeeDollar(address coin, bool approved) external onlyOwner {
        if (coin.code.length == 0 || coin == usdAsset || _sameAsset(coin, address(0)) || _feePools[coin].length != 0) {
            revert InvalidFeePool();
        }
        feeDollars[coin] = approved ? 10 ** uint256(IUsdAssetDecimals(coin).decimals()) : 0;
        emit FeeDollarSet(coin, approved);
    }

    /// @notice Replaces the approved fee pools for an asset. Owner only. An empty list removes the asset.
    /// @dev Pools must be distinct, initialized and include the asset exactly once. A nonempty list must yield
    /// a nonzero aggregate quote for $1 at registration. Individual routes may be unusable.
    /// @param asset The asset, or zero for native ETH. Wrapped ETH means native ETH.
    /// @param pools The new list, at most `MAX_FEE_POOLS`.
    function setFeePools(address asset, FeePool[] calldata pools) external onlyOwner {
        if (_sameAsset(asset, address(0))) asset = address(0);
        if (feeDollars[asset] != 0 || pools.length > MAX_FEE_POOLS) revert InvalidFeePool();
        FeePool[] storage list = _feePools[asset];
        bool listed = list.length != 0;
        delete _feePools[asset];
        for (uint256 i; i < pools.length; ++i) {
            FeePool calldata item = pools[i];
            address c0 = Currency.unwrap(item.key.currency0);
            address c1 = Currency.unwrap(item.key.currency1);
            if (c0 >= c1 || _sameAsset(asset, c0) == _sameAsset(asset, c1)) revert InvalidFeePool();
            if (
                item.pool != address(0)
                    && (_firstWord(item.pool, IV3PoolTokens.token0.selector) != uint160(c0)
                        || _firstWord(item.pool, IV3PoolTokens.token1.selector) != uint160(c1)
                        || item.key.fee != 0
                        || item.key.tickSpacing != 0
                        || address(item.key.hooks) != address(0))
            ) revert InvalidFeePool();
            (uint160 sqrtPrice,) = _feePoolState(item);
            if (sqrtPrice == 0) revert InvalidFeePool();
            for (uint256 j; j < i; ++j) {
                if (keccak256(abi.encode(pools[j])) == keccak256(abi.encode(item))) revert InvalidFeePool();
            }
            list.push(item);
        }
        if (pools.length != 0) {
            (uint256 amount,) = _feeValue(asset, 1 ether, 0);
            if (amount == 0) revert InvalidFeePool();
            if (!listed) _feeAssets.push(asset);
        } else if (listed) {
            uint256 at;
            while (_feeAssets[at] != asset) ++at;
            _feeAssets[at] = _feeAssets[_feeAssets.length - 1];
            _feeAssets.pop();
        }
        emit FeePoolsSet(asset, pools);
    }

    /// @notice The approved pools of an asset.
    /// @param asset The asset, or zero for native ETH.
    /// @return The pools, empty when the asset has none.
    function feePools(address asset) external view returns (FeePool[] memory) {
        return _feePools[asset];
    }

    /// @notice Every asset with approved pools, in no fixed order. Zero is native ETH.
    /// @return Assets configured for fee pricing.
    function feeAssets() external view returns (address[] memory) {
        return _feeAssets;
    }

    /// @dev Sort amounts and route depths independently after filtering out unpriced and shallow routes.
    /// Use the lower median depth. For even counts, average the central amounts only if their spread relative
    /// to the lower amount is within `feePoolSpreadBps`. Otherwise return zero for both values.
    function _feeValue(address asset, uint256 usdValue, uint256 hops) private view returns (uint256 units, uint256 depth) {
        uint256 scale = feeDollars[asset];
        if (scale != 0) return (usdValue * scale / 1 ether, type(uint256).max);
        if (hops == MAX_FEE_HOPS) return (0, 0);
        FeePool[] storage list = _feePools[_sameAsset(asset, address(0)) ? address(0) : asset];
        uint256[] memory amounts = new uint256[](list.length);
        uint256[] memory depths = new uint256[](list.length);
        uint256 count;
        for (uint256 i; i < list.length; ++i) {
            (uint256 amount, uint256 room) = _feeLeg(list[i], asset, usdValue, hops);
            if (amount == 0 || room < feePoolDepthUsd) continue;
            _insert(amounts, count, amount);
            _insert(depths, count++, room);
        }
        if (count == 0) return (0, 0);
        units = amounts[count / 2];
        depth = depths[(count - 1) / 2];
        if (count % 2 == 0) {
            uint256 lower = amounts[count / 2 - 1];
            if (units - lower > FullMath.mulDiv(lower, feePoolSpreadBps, 10_000)) return (0, 0);
            units = (units + lower) / 2;
        }
    }

    /// @dev Prices one hop from the paired asset. Route depth cannot exceed its shallowest leg.
    function _feeLeg(FeePool memory item, address asset, uint256 usdValue, uint256 hops)
        private
        view
        returns (uint256 units, uint256 depth)
    {
        address c0 = Currency.unwrap(item.key.currency0);
        bool otherIs0 = !_sameAsset(asset, c0);
        (uint256 amountIn, uint256 otherDepth) = _feeValue(otherIs0 ? c0 : Currency.unwrap(item.key.currency1), usdValue, hops + 1);
        if (amountIn == 0) return (0, 0);
        (uint160 sqrtPrice, uint128 liquidity) = _feePoolState(item);
        if (sqrtPrice == 0 || liquidity == 0) return (0, 0);
        units = PriceReference.quote(sqrtPrice, amountIn, otherIs0);
        depth = _depthUsd(liquidity, sqrtPrice, otherIs0, amountIn, usdValue);
        if (otherDepth < depth) depth = otherDepth;
    }

    /// @dev The current price and in-range liquidity. A v3-style pool that fails to answer counts as having no price.
    function _feePoolState(FeePool memory item) private view returns (uint160 sqrtPrice, uint128 liquidity) {
        if (item.pool == address(0)) {
            PoolId id = PoolIdLibrary.toId(item.key);
            (sqrtPrice,,,) = stateView.getSlot0(id);
            return (sqrtPrice, stateView.getLiquidity(id));
        }
        uint256 price = _firstWord(item.pool, IV3PoolState.slot0.selector);
        uint256 inRange = _firstWord(item.pool, IV3PoolState.liquidity.selector);
        if (price <= type(uint160).max && inRange <= type(uint128).max) return (uint160(price), uint128(inRange));
    }

    /// @dev Reads the first ABI word across pool implementations with different return tuples.
    /// A failed or short response yields zero.
    function _firstWord(address pool, bytes4 selector) private view returns (uint256 word) {
        (bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSelector(selector));
        if (ok && data.length >= 32) word = abi.decode(data, (uint256));
    }

    /// @dev Inserts a value into the first `count` sorted entries.
    function _insert(uint256[] memory sorted, uint256 count, uint256 value) private pure {
        while (count != 0 && sorted[count - 1] > value) {
            sorted[count] = sorted[count - 1];
            --count;
        }
        sorted[count] = value;
    }

    /// @notice Prices a USD amount through an explicit sequence of Uniswap pools.
    /// @dev Encode `(address from, PriceHop[] hops)` with `abi.encode`. Start from the configured USD asset
    /// or native ETH and finish in the requested quote. Malformed ABI data can revert.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @param route The ABI-encoded route, or empty for the default routes.
    /// @return quoteAmount The quote amount, in the quote's base units. Zero when the route is unusable.
    function amountForUsdVia(address quote, uint256 usdValue, bytes calldata route) external view returns (uint256 quoteAmount) {
        if (route.length == 0) {
            (quoteAmount,,,,) = _priceDetailed(quote, usdValue);
            return quoteAmount;
        }
        (address from, PriceHop[] memory hops) = abi.decode(route, (address, PriceHop[]));
        return _priceVia(quote, usdValue, from, hops);
    }

    /// @dev Measure each hop against the same USD value. A nonzero depth floor also requires a qualified
    /// native reference when the route starts in native ETH.
    function _priceVia(address quote, uint256 usdValue, address from, PriceHop[] memory hops) private view returns (uint256 amount) {
        if (usdValue == 0 || hops.length == 0) return 0;
        address current;
        uint256 requiredDepth = minDepthUsd;
        if (from == usdAsset) {
            amount = usdValue * usdScale / 1 ether;
            current = usdAsset;
        } else if (from == address(0)) {
            bool nativeQualified;
            (amount,,,, nativeQualified) = _priceDetailed(address(0), usdValue);
            if (amount == 0) return 0;
            if (requiredDepth != 0 && !nativeQualified) return 0;
            current = address(0);
        } else {
            return 0;
        }
        for (uint256 i; i < hops.length && amount != 0; ++i) {
            uint256 hopDepth;
            (amount, current, hopDepth) = _hop(hops[i], current, amount, usdValue);
            if (requiredDepth != 0 && hopDepth < requiredDepth) return 0;
        }
        if (!_sameAsset(current, quote)) return 0;
    }

    /// @dev Prices one explicit hop by its kind. An unknown kind returns zero.
    function _hop(PriceHop memory hop, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        if (hop.kind == HOP_V4) return _v4Hop(hop.key, current, amountIn, usdValue);
        if (hop.kind == HOP_V3) return _v3Hop(hop.pool, current, amountIn, usdValue);
        return (0, current, 0);
    }

    /// @dev Prices a v4 hop at the pool's spot price. Returns zero when the hop does not start in `current` or the
    /// pool is not initialized or has no in-range liquidity.
    function _v4Hop(PoolKey memory key, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        bool zeroForOne;
        if (_sameAsset(current, c0)) zeroForOne = true;
        else if (!_sameAsset(current, c1)) return (0, current, 0);
        PoolId id = PoolIdLibrary.toId(key);
        (uint160 sqrtPrice,,,) = stateView.getSlot0(id);
        uint128 liq = stateView.getLiquidity(id);
        if (sqrtPrice == 0 || liq == 0) return (0, current, 0);
        depthUsd = _depthUsd(liq, sqrtPrice, zeroForOne, amountIn, usdValue);
        return (PriceReference.quote(sqrtPrice, amountIn, zeroForOne), zeroForOne ? c1 : c0, depthUsd);
    }

    /// @dev Prices a v3 hop at the pool's 30-minute average price, or its spot price when the pool's history is too
    /// short.
    function _v3Hop(address pool, address current, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, address next, uint256 depthUsd)
    {
        if (v3Factory == address(0) || pool.code.length == 0) return (0, current, 0);
        (address t0, address t1, bool ok) = _v3Pair(pool);
        if (!ok) return (0, current, 0);
        bool zeroForOne;
        if (_sameAsset(current, t0)) zeroForOne = true;
        else if (!_sameAsset(current, t1)) return (0, current, 0);
        uint128 liq = IV3PoolState(pool).liquidity();
        (uint160 sqrtPrice,) = _averagePrice(pool);
        if (sqrtPrice == 0 || liq == 0) return (0, current, 0);
        depthUsd = _depthUsd(liq, sqrtPrice, zeroForOne, amountIn, usdValue);
        return (PriceReference.quote(sqrtPrice, amountIn, zeroForOne), zeroForOne ? t1 : t0, depthUsd);
    }

    /// @dev Verifies that the configured factory maps the reported token pair and fee to this pool.
    function _v3Pair(address pool) private view returns (address t0, address t1, bool ok) {
        try IV3PoolTokens(pool).token0() returns (address a) {
            t0 = a;
        } catch {
            return (t0, t1, false);
        }
        try IV3PoolTokens(pool).token1() returns (address b) {
            t1 = b;
        } catch {
            return (t0, t1, false);
        }
        try IV3PoolTokens(pool).fee() returns (uint24 fee) {
            ok = IV3PoolFactory(v3Factory).getPool(t0, t1, fee) == pool;
        } catch {
            return (t0, t1, false);
        }
    }

    /// @dev Equal addresses, or native ETH (zero) and `weth` in either order once v3 is configured.
    function _sameAsset(address a, address b) private view returns (bool) {
        if (a == b) return true;
        return weth != address(0) && ((a == address(0) && b == weth) || (a == weth && b == address(0)));
    }

    /// @dev Prefer qualified routes, choosing the larger quote if both qualify. Among unqualified routes,
    /// a direct pool takes precedence over a route using the native fallback. Try the quote fallback last.
    function _priceDetailed(address quote, uint256 usdValue)
        private
        view
        returns (uint256 amount, Source source, uint128 liquidity, uint256 depthUsd, bool qualified)
    {
        if (usdValue == 0) return (0, Source.None, 0, 0, false);
        uint256 usdAmount = usdValue * usdScale / 1 ether;
        if (quote == usdAsset) return (usdAmount, Source.Stable, type(uint128).max, type(uint256).max, true);

        uint256 requiredDepth = minDepthUsd;
        (uint256 nativeAmount, uint128 nativeLiq, HopAssessment memory usdToNative) = _spot(usdAsset, address(0), usdAmount, usdValue);
        if (nativeAmount == 0) {
            nativeAmount = fallbackQuotePerUsd[address(0)] * usdValue / 1 ether;
            if (nativeAmount != 0) {
                usdToNative = HopAssessment(0, false, true);
            }
        }
        if (quote == address(0)) {
            if (nativeAmount == 0) return (0, Source.None, 0, 0, false);
            bool ok = _qualifies(usdToNative, requiredDepth) && nativeLiq >= minLiquidity;
            return (nativeAmount, usdToNative.usedFallback ? Source.Fallback : Source.Pool, nativeLiq, usdToNative.depthUsd, ok);
        }

        uint256 viaNative;
        uint128 viaNativeLiq;
        HopAssessment memory nativeToQuote;
        if (nativeAmount != 0) {
            (viaNative, viaNativeLiq, nativeToQuote) = _spot(address(0), quote, nativeAmount, usdValue);
        }
        (uint256 viaUsd, uint128 viaUsdLiq, HopAssessment memory usdToQuote) = _spot(usdAsset, quote, usdAmount, usdValue);

        bool nativeQualified = viaNative != 0 && _qualifies(usdToNative, requiredDepth) && _qualifies(nativeToQuote, requiredDepth)
            && nativeLiq >= minLiquidity && viaNativeLiq >= minLiquidity;
        bool usdQualified = viaUsd != 0 && _qualifies(usdToQuote, requiredDepth) && viaUsdLiq >= minLiquidity;

        uint256 nativeRouteDepth = usdToNative.depthUsd < nativeToQuote.depthUsd ? usdToNative.depthUsd : nativeToQuote.depthUsd;
        uint128 nativeRouteLiq = nativeLiq < viaNativeLiq ? nativeLiq : viaNativeLiq;
        Source nativeRouteSource = usdToNative.usedFallback ? Source.Fallback : Source.Pool;

        if (nativeQualified || usdQualified) {
            if (!usdQualified || (nativeQualified && viaNative >= viaUsd)) {
                return (viaNative, Source.Pool, nativeRouteLiq, nativeRouteDepth, true);
            }
            return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, true);
        }
        if (viaNative != 0 || viaUsd != 0) {
            if (viaUsd != 0 && (viaNative == 0 || usdToNative.usedFallback)) {
                return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, false);
            }
            if (viaUsd == 0 || viaNative >= viaUsd) {
                return (viaNative, nativeRouteSource, nativeRouteLiq, nativeRouteDepth, false);
            }
            return (viaUsd, Source.Pool, viaUsdLiq, usdToQuote.depthUsd, false);
        }

        amount = fallbackQuotePerUsd[quote] * usdValue / 1 ether;
        return (amount, amount == 0 ? Source.None : Source.Fallback, 0, 0, false);
    }

    /// @dev Whether a pool priced the leg, without a fallback rate, at a depth of at least `requiredDepthUsd`.
    function _qualifies(HopAssessment memory hop, uint256 requiredDepthUsd) private pure returns (bool) {
        return hop.priceConfirmed && !hop.usedFallback && hop.depthUsd >= requiredDepthUsd;
    }

    /// @dev Compares the highest-liquidity v4 and v3 candidates. Uses the v4 spot price and the v3 mean tick
    /// over `TWAP_SECONDS`, falling back to v3 spot if the observation call fails.
    function _spot(address tokenIn, address tokenOut, uint256 amountIn, uint256 usdValue)
        private
        view
        returns (uint256 out, uint128 liquidity, HopAssessment memory hop)
    {
        if (amountIn == 0 || tokenIn == tokenOut) return (0, 0, hop);

        (bool found4, PoolKey memory key4, uint128 liq4, uint160 sqrtPrice4) = V4PoolDiscovery.best(address(stateView), tokenIn, tokenOut);
        uint256 out4;
        uint256 depth4;
        if (found4 && liq4 != 0 && sqrtPrice4 != 0) {
            bool inIs0 = tokenIn == Currency.unwrap(key4.currency0);
            out4 = PriceReference.quote(sqrtPrice4, amountIn, inIs0);
            depth4 = _depthUsd(liq4, sqrtPrice4, inIs0, amountIn, usdValue);
        }

        address wrappedIn = tokenIn == address(0) ? weth : tokenIn;
        address wrappedOut = tokenOut == address(0) ? weth : tokenOut;
        (address pool3,, uint128 liq3) = V3PoolDiscovery.best(v3Factory, wrappedIn, wrappedOut);
        uint256 out3;
        uint256 depth3;
        bool hasTwap3;
        if (pool3 != address(0) && liq3 != 0) {
            uint160 sqrtPrice3;
            (sqrtPrice3, hasTwap3) = _averagePrice(pool3);
            if (sqrtPrice3 != 0) {
                bool inIs0 = wrappedIn < wrappedOut;
                out3 = PriceReference.quote(sqrtPrice3, amountIn, inIs0);
                depth3 = _depthUsd(liq3, sqrtPrice3, inIs0, amountIn, usdValue);
            }
        }

        bool v3BeatsV4 = out3 != 0 && ((hasTwap3 && depth3 >= minDepthUsd) || uint256(liq3) * V3_PREFERENCE > liq4 || out4 == 0);
        if (v3BeatsV4) {
            return (out3, liq3, HopAssessment(depth3, true, false));
        }
        if (out4 != 0) {
            return (out4, liq4, HopAssessment(depth4, true, false));
        }
    }

    /// @dev Estimate usable depth in 18-decimal USD from the virtual input reserve at the current square root
    /// price.
    function _depthUsd(uint128 liquidity, uint160 sqrtPrice, bool inIs0, uint256 amountIn, uint256 usdValue)
        private
        pure
        returns (uint256)
    {
        if (liquidity == 0 || sqrtPrice == 0 || amountIn == 0 || usdValue == 0) return 0;
        uint256 virtualIn = inIs0 ? FullMath.mulDiv(liquidity, 1 << 96, sqrtPrice) : FullMath.mulDiv(liquidity, sqrtPrice, 1 << 96);
        uint256 denom = amountIn * IMPACT_DIVISOR;
        return FullMath.mulDiv(virtualIn, usdValue, denom);
    }

    /// @dev The v3 pool's square-root price at its arithmetic-mean tick over `TWAP_SECONDS`, rounded toward
    /// negative infinity as Uniswap's oracle library does. When `observe` reverts (the pool's history is too
    /// short), returns the spot price and `isTwap` false.
    function _averagePrice(address pool) private view returns (uint160 sqrtPrice, bool isTwap) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = TWAP_SECONDS;
        try IV3PoolState(pool).observe(secondsAgos) returns (int56[] memory ticks, uint160[] memory) {
            int56 delta = ticks[1] - ticks[0];
            int56 average = delta / int56(int32(TWAP_SECONDS));
            if (delta < 0 && delta % int56(int32(TWAP_SECONDS)) != 0) --average;
            return (TickMath.getSqrtPriceAtTick(int24(average)), true);
        } catch {
            return (V3PoolDiscovery.sqrtPrice(pool), false);
        }
    }
}
