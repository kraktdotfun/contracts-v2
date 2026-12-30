// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {FeeImplementation} from "./FeeImplementation.sol";
import {KraktFeeConverter} from "./KraktFeeConverter.sol";
import {KraktFeeVault} from "./KraktFeeVault.sol";

/// @notice Computes the lowest acceptable pool square root price for an ETH-to-KRAKT buy.
/// @dev ETH per KRAKT grows as the inverse square of the pool's sqrt price. Round the divisor down
/// and the limit up so (start / limit)^2 never exceeds (10_000 + impactBps) / 10_000.
/// @param start Current Q64.96 square root price, with ETH as currency0.
/// @param impactBps Maximum increase in ETH per KRAKT, in basis points.
/// @return Rounded-up Q64.96 limit for the swap.
function buybackPriceLimit(uint160 start, uint16 impactBps) pure returns (uint160) {
    uint256 scale = 1e36;
    uint256 divisor = Math.sqrt((uint256(Types.BPS) + impactBps) * scale * scale / Types.BPS);
    return uint160(Math.mulDiv(start, scale, divisor, Math.Rounding.Ceil));
}

/// @title KraktBurner
/// @custom:project Krakt
/// @notice Spends funded ETH on exact-input purchases and burns the entire KRAKT output in the same transaction.
/// @dev The conversion operator submits purchases. The vault owner selects the route, configures limits and may
/// return funded ETH to the vault treasury. The factory owner controls proxy upgrades.
contract KraktBurner is ReentrancyGuardTransient, IUnlockCallback, FeeImplementation {
    using StateLibrary for IPoolManager;

    /// @notice The fee vault that funds the buyback.
    KraktFeeVault public immutable vault;
    /// @notice The KRAKT coin that is bought and burned, or zero when this deployment is inert.
    address public immutable krakt;
    /// @notice The V1 market registry that lists KRAKT.
    address public immutable v1Market;
    /// @notice The V1 liquidity contract that holds KRAKT's permanent liquidity.
    address public immutable adapter;
    /// @notice The Uniswap v4 PoolManager of KRAKT's pool.
    IPoolManager public immutable poolManager;
    PoolKey private _key;

    /// @notice Maximum wei per purchase. Zero disables purchases.
    uint128 public maxIn = uint128(type(int128).max);
    /// @notice The usual size of one buy, in whole US dollars.
    uint32 public baseUsd = 20;
    /// @notice Fraction of funded ETH targeted per purchase, in basis points, when above the USD baseline.
    uint16 public backlogBps = 1_000;
    /// @notice The shortest wait until the next buy, in seconds. Equal to `maxInterval` for a steady pace.
    uint32 public interval = 30;
    /// @notice The longest wait until the next buy, in seconds.
    uint32 public maxInterval = 30;
    /// @notice The most one buy may raise the price of KRAKT, in basis points. See `setMaxImpact`.
    uint16 public maxImpactBps = 200;
    /// @notice Unix timestamp of initialization or the latest completed purchase.
    uint48 public steppedAt;
    /// @notice Earliest Unix timestamp at which another purchase may execute.
    uint48 public nextBuyAt;
    /// @notice True while the owner has stopped the buyback.
    bool public paused;

    /// @notice Buyback market registry, or zero for a hookless fixed-fee pool.
    address public buybackMarket;
    /// @notice Source of the buyback pool key and permanent liquidity. V1 fee sales keep the original adapter.
    address public buybackAdapter;
    /// @notice The vault owner selected a new buyback route.
    /// @param market Market registry, or zero for a hookless pool.
    /// @param source Adapter reporting the pool key and permanent in-range liquidity.
    /// @param poolId Identifier of the selected pool on the original PoolManager.
    event BuybackRouteSet(address indexed market, address indexed source, bytes32 indexed poolId);
    /// @notice The vault owner returned funded ETH to the treasury.
    /// @param treasury Treasury address at withdrawal time.
    /// @param amount Amount sent in wei.
    event BuybackEthWithdrawn(address indexed treasury, uint256 amount);

    bytes32 private constant CALLBACK_SLOT = keccak256("krakt.burner.callback");

    /// @notice The ETH cap and the shortest wait were set.
    /// @param maxIn The most ETH one buy may spend, in wei.
    /// @param interval The shortest wait, in seconds.
    event PaceSet(uint128 maxIn, uint32 interval);
    /// @notice The size and timing of the buyback were set.
    /// @param maxIn The most ETH one buy may spend, in wei. Zero stops purchases.
    /// @param baseUsd The usual size of one buy, in whole US dollars.
    /// @param backlogBps The part of the held ETH one buy may spend, in basis points.
    /// @param minDelay The shortest wait, in seconds.
    /// @param maxDelay The longest wait, in seconds.
    event BuybackPolicySet(uint128 maxIn, uint32 baseUsd, uint16 backlogBps, uint32 minDelay, uint32 maxDelay);
    /// @notice The time of the next buy was set.
    /// @param nextBuyAt The earliest time of the next buy.
    event BuyScheduled(uint48 nextBuyAt);
    /// @notice The most one buy may raise the price was set.
    /// @param maxImpactBps The new limit, in basis points.
    event MaxImpactSet(uint16 maxImpactBps);
    /// @notice The owner stopped or resumed the buyback.
    /// @param paused True when stopped.
    event PausedSet(bool paused);
    /// @notice KRAKT was bought and destroyed.
    /// @param quoteSpent The ETH spent, in wei.
    /// @param burned The KRAKT destroyed, in base units.
    event BoughtAndBurned(uint256 quoteSpent, uint256 burned);

    /// @notice An argument, address or setting is outside its allowed range.
    error InvalidValue();
    /// @notice The caller is not the owner, the operator or the PoolManager that the function requires.
    error Unauthorized();
    /// @notice The buyback or the converter is paused, or this deployment has no KRAKT.
    error Disabled();
    /// @notice The wait since the last buy is not over.
    error TooSoon();
    /// @notice The buy is larger than the permanent liquidity allows.
    error InsufficientLiquidity();
    /// @notice The ETH spent, the KRAKT received or the KRAKT burned is not exactly what the buy requires.
    error BadSettlement();

    /// @notice Binds the vault and initial KRAKT market and schedules the first purchase.
    /// @dev Only deployments outside Ink may omit both KRAKT and the registry. This leaves purchases disabled.
    /// @param vault_ Fee vault supplying the owner, treasury and converter.
    /// @param krakt_ Token purchased and burned.
    /// @param v1Market_ Original registry used to discover the pool manager and initial route.
    constructor(KraktFeeVault vault_, address krakt_, address v1Market_)
        FeeImplementation(keccak256(abi.encode("krakt.burner.v1", vault_, krakt_, v1Market_)))
    {
        if (address(vault_).code.length == 0) revert InvalidValue();
        vault = vault_;
        krakt = krakt_;
        v1Market = v1Market_;
        bool ink = block.chainid == 57073;
        if (ink && (krakt_ != 0xeBAdB0eC09651afc67dB9038393fC7d3FCbA9668 || v1Market_ != 0xE2bcDE55174C5029B88A226743B396CA7CF92F4d)) {
            revert InvalidValue();
        }
        if (krakt_ == address(0) && v1Market_ == address(0)) {
            adapter = address(0);
            poolManager = IPoolManager(address(0));
        } else {
            if (krakt_.code.length == 0 || v1Market_.code.length == 0) revert InvalidValue();
            (address quote, address venue,,, uint64 launchedAt) = KraktMarket(v1Market_).tradeInfo(krakt_);
            if (quote != address(0) || launchedAt == 0 || venue.code.length == 0) revert InvalidValue();
            adapter = venue;
            IPoolManager manager = KraktLiquidity(venue).poolManager();
            PoolKey memory key = KraktLiquidity(venue).poolKey(krakt_);
            if (
                address(manager).code.length == 0 || !key.currency0.isAddressZero() || Currency.unwrap(key.currency1) != krakt_
                    || key.fee != 0 || key.tickSpacing <= 0 || address(key.hooks).code.length == 0
                    || address(key.hooks) != KraktLiquidity(venue).hook()
            ) revert InvalidValue();
            if (
                ink
                    && (venue != 0xCa5D923BEaa5396e8802a37E9607b3fa6dE54B0a
                        || address(key.hooks) != 0xDBB6Eae350374ab9C6b5fc65F00B8f3532CD60cC
                        || address(manager) != 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32)
            ) revert InvalidValue();
            poolManager = manager;
            _key = key;
            buybackMarket = v1Market_;
            buybackAdapter = venue;
            (uint160 initial,,,) = manager.getSlot0(PoolIdLibrary.toId(key));
            if (initial == 0) revert InvalidValue();
        }
        _schedule();
    }

    /// @notice Initializes the burner's default policy, route and first purchase time during proxy construction.
    /// @dev Both initializer arguments are unused.
    function initializeFeeProxy(address, address) external override constructingProxy {
        maxIn = uint128(type(int128).max);
        baseUsd = 20;
        backlogBps = 1_000;
        interval = 30;
        maxInterval = 30;
        maxImpactBps = 200;
        if (krakt != address(0)) {
            _key = KraktLiquidity(adapter).poolKey(krakt);
            buybackMarket = v1Market;
            buybackAdapter = adapter;
        }
        _schedule();
    }

    /// @notice Accepts ETH for future purchases or withdrawal to the treasury.
    receive() external payable {}

    /// @notice The owner of the fee vault, who also controls this contract.
    /// @return Current vault owner.
    function owner() public view returns (address) {
        return vault.owner();
    }

    /// @dev Restricts policy changes, route selection and ETH withdrawals to the vault owner.
    modifier onlyOwner() {
        if (msg.sender != owner()) revert Unauthorized();
        _;
    }

    /// @notice Returns ETH held by the burner to the vault's current treasury.
    /// @dev Vault owner only. Available while paused. This leaves accrued vault credits untouched.
    /// @param amount Positive wei amount up to the burner's ETH balance.
    function withdrawBuybackEth(uint256 amount) external onlyOwner nonReentrant {
        address to = vault.treasury();
        if (to == address(0) || to == address(this) || amount == 0 || amount > address(this).balance) revert InvalidValue();
        emit BuybackEthWithdrawn(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert BadSettlement();
    }

    /// @notice Identifies the pool used for the next purchase.
    /// @return Active ETH/KRAKT pool key, or an empty key if purchases were never configured.
    function buybackPool() external view returns (PoolKey memory) {
        return _key;
    }

    /// @notice Lets the vault owner select an initialized ETH/KRAKT pool on the original v4 manager.
    /// @param market Krakt-compatible market registry, or zero for a hookless fixed-fee pool.
    /// @param source Reviewed adapter reporting the pool key and its permanent in-range liquidity.
    /// @dev The adapter receives no payments or approvals. Its report of permanent liquidity must be trusted.
    /// Use the original registry and adapter to restore the V1 route. Changing routes preserves the buy schedule.
    function setBuybackRoute(address market, address source) external onlyOwner nonReentrant {
        if (krakt == address(0) || source.code.length == 0) revert InvalidValue();
        KraktLiquidity liquidity = KraktLiquidity(source);
        PoolKey memory key = liquidity.poolKey(krakt);
        if (
            liquidity.poolManager() != poolManager || !key.currency0.isAddressZero() || Currency.unwrap(key.currency1) != krakt
                || key.tickSpacing <= 0 || key.tickSpacing > TickMath.MAX_TICK_SPACING
        ) revert InvalidValue();
        if (market == address(0)) {
            if (address(key.hooks) != address(0) || key.fee >= 1_000_000) revert InvalidValue();
        } else {
            (address quote, address venue, uint16 platform, uint16 project, uint64 launched) = KraktMarket(market).tradeInfo(krakt);
            if (
                quote != address(0) || venue != source || launched == 0 || uint256(platform) + project >= Types.BPS
                    || key.fee != 0 || address(key.hooks).code.length == 0 || address(key.hooks) != liquidity.hook()
            ) revert InvalidValue();
        }
        _key = key;
        buybackMarket = market;
        buybackAdapter = source;
        uint160 price = _price();
        if (price == 0 || _locked(price) == 0) revert InsufficientLiquidity();
        emit BuybackRouteSet(market, source, PoolId.unwrap(PoolIdLibrary.toId(key)));
    }

    /// @notice Stops or resumes the buyback. Claims on the vault remain available.
    /// @param value True to stop.
    function setPaused(bool value) external onlyOwner {
        paused = value;
        emit PausedSet(value);
    }

    /// @notice Lets the vault owner update the purchase cap and minimum interval.
    /// @param maxIn_ Per-purchase cap in wei. Zero disables purchases.
    /// @param interval_ Minimum wait in seconds, between one and the existing maximum interval.
    function setPace(uint128 maxIn_, uint32 interval_) external {
        setBuybackPolicy(maxIn_, baseUsd, backlogBps, interval_, maxInterval);
    }

    /// @notice Configures future purchase sizes and intervals. The current scheduled time is preserved.
    /// @param maxIn_ The most ETH one buy may spend, in wei. Zero stops purchases.
    /// @param baseUsd_ The usual size of one buy, in whole US dollars.
    /// @param backlogBps_ The part of the held ETH one buy may spend when that is more, in basis points.
    /// @param minDelay_ The shortest wait, in seconds, at least 1.
    /// @param maxDelay_ The longest wait, in seconds, at most 30 days. Equal to `minDelay_` for a steady pace.
    function setBuybackPolicy(uint128 maxIn_, uint32 baseUsd_, uint16 backlogBps_, uint32 minDelay_, uint32 maxDelay_) public onlyOwner {
        if (
            maxIn_ > uint128(type(int128).max) || baseUsd_ == 0 || backlogBps_ == 0 || backlogBps_ > Types.BPS
                || minDelay_ == 0 || maxDelay_ < minDelay_ || maxDelay_ > 30 days
        ) revert InvalidValue();
        (maxIn, baseUsd, backlogBps, interval, maxInterval) = (maxIn_, baseUsd_, backlogBps_, minDelay_, maxDelay_);
        emit PaceSet(maxIn_, minDelay_);
        emit BuybackPolicySet(maxIn_, baseUsd_, backlogBps_, minDelay_, maxDelay_);
    }

    /// @dev Equal bounds give a fixed interval. Otherwise block data introduces timing variation that block producers
    /// can influence. Only initialization and successful purchases start a new interval.
    function _schedule() private {
        bytes32 last = block.number == 0 ? bytes32(0) : blockhash(block.number - 1);
        uint256 draw = uint256(keccak256(abi.encode(address(this), block.prevrandao, last, block.timestamp)));
        uint256 delay = interval + draw % (uint256(maxInterval) - interval + 1);
        steppedAt = uint48(block.timestamp);
        nextBuyAt = uint48(block.timestamp + delay);
        emit BuyScheduled(nextBuyAt);
    }

    /// @notice Caps the spot price increase allowed for a single purchase.
    /// @dev The burner checks the pool price again after the swap and burn.
    /// @param value The limit in basis points, 1 to 2,000.
    function setMaxImpact(uint16 value) external onlyOwner {
        if (value == 0 || value > 2_000) revert InvalidValue();
        maxImpactBps = value;
        emit MaxImpactSet(value);
    }

    /// @notice Computes the funded purchase ceiling before applying liquidity limits.
    /// @dev The baseline and balance fraction compete for the larger target. The ETH balance and per-buy cap bound it.
    /// @param weiPerUsd ETH value of one USD in wei. Zero omits the dollar baseline.
    /// @return Maximum funded amount in wei.
    function fundedBudget(uint256 weiPerUsd) public view returns (uint256) {
        if (maxIn == 0) return 0;
        uint256 held = address(this).balance;
        uint256 available = Math.min(held, maxIn);
        if (weiPerUsd > available / baseUsd) return available;
        uint256 fraction = Math.mulDiv(held, backlogBps, Types.BPS, Math.Rounding.Ceil);
        return Math.min(available, Math.max(weiPerUsd * baseUsd, fraction));
    }

    /// @notice Quotes the funded size allowed by current liquidity. Check `nextBuyAt` separately.
    /// @return amount Purchase ceiling in wei, or zero when unavailable or paused.
    function suggestedBuy() external view returns (uint256 amount) {
        KraktFeeConverter policy = vault.converter();
        if (paused || krakt == address(0) || address(policy) == address(0) || policy.paused()) return 0;
        uint256 cap = policy.maxBuyWei();
        if (cap == 0) return 0;
        (amount,) = _bounds(_price());
        return Math.min(amount, cap);
    }

    /// @notice Quotes the liquidity ceiling independently of the funded budget and timing.
    /// @return amount Maximum gross input in wei under the current price impact limit.
    function largestBuy() external view returns (uint256 amount) {
        if (krakt == address(0)) return 0;
        (amount,) = _bounds(_price());
    }

    /// @dev Reads the selected pool's Q64.96 square root price.
    function _price() private view returns (uint160 price) {
        (price,,,) = poolManager.getSlot0(PoolIdLibrary.toId(_key));
    }

    /// @dev ETH is always currency0. Falling sqrt price means rising ETH per KRAKT.
    /// Use only permanent launch liquidity and constrain the pool itself to the same maximum price movement.
    function _bounds(uint160 price) private view returns (uint256 gross, uint160 target) {
        uint256 fee = _key.fee;
        if (buybackMarket != address(0)) {
            (address quote, address venue, uint16 platform, uint16 project, uint64 launched) =
                KraktMarket(buybackMarket).tradeInfo(krakt);
            if (quote != address(0) || venue != buybackAdapter || launched == 0) return (0, 0);
            fee = (uint256(platform) + project) * 100;
        }
        target = buybackPriceLimit(price, maxImpactBps);
        if (target <= TickMath.MIN_SQRT_PRICE || fee >= 1_000_000) return (0, 0);
        uint128 liquidity = _locked(price);
        uint256 net = SqrtPriceMath.getAmount0Delta(target, price, liquidity, false);
        gross = net * 1_000_000 / (1_000_000 - fee);
    }

    /// @dev Never size a buy above either the adapter's reported locked liquidity or the active pool liquidity.
    function _locked(uint160 price) private view returns (uint128) {
        uint128 locked = KraktLiquidity(buybackAdapter).lockedLiquidityAt(krakt, price);
        uint128 active = poolManager.getLiquidity(PoolIdLibrary.toId(_key));
        return locked < active ? locked : active;
    }

    /// @notice Buys KRAKT using the operator's exact ETH input and burns the entire output.
    /// @dev Only the converter's operator can execute. The impact limit is relative to the current spot price.
    /// The operator must choose a positive minimum output and a short deadline for each purchase.
    /// @param amount The ETH to spend, in wei. At most `suggestedBuy()`.
    /// @param minOut The least KRAKT the operator accepts for it, in base units.
    /// @param deadline The latest time of the buy, at most two minutes ahead.
    /// @return burned The KRAKT destroyed, in base units.
    function buyAndBurn(uint128 amount, uint256 minOut, uint256 deadline) external nonReentrant returns (uint256 burned) {
        KraktFeeConverter policy = vault.converter();
        if (paused || krakt == address(0) || address(policy) == address(0) || policy.paused()) revert Disabled();
        if (msg.sender != policy.operator()) revert Unauthorized();
        if (block.timestamp < nextBuyAt) revert TooSoon();
        policy.syncRate();
        uint256 cap = policy.maxBuyWei();
        if (
            amount == 0 || amount > maxIn || amount > address(this).balance || amount > cap || minOut == 0
                || deadline < block.timestamp || deadline > block.timestamp + 2 minutes
        ) revert InvalidValue();
        (uint256 largest, uint160 limit) = _bounds(_price());
        if (amount > largest) revert InsufficientLiquidity();
        _schedule();
        ERC20Burnable coin = ERC20Burnable(krakt);
        uint256 held = coin.balanceOf(address(this));
        uint256 eth = address(this).balance;
        bytes memory data = abi.encode(amount, limit);
        bytes32 slot = CALLBACK_SLOT;
        bytes32 expected = keccak256(data);
        assembly ("memory-safe") {
            tstore(slot, expected)
        }
        burned = abi.decode(poolManager.unlock(data), (uint256));
        assembly ("memory-safe") {
            expected := tload(slot)
        }
        // A V1 holder payout during the swap can add ETH here. Only the exact transfer at settlement counts as spend.
        if (expected != 0 || burned < minOut || address(this).balance < eth - amount || coin.balanceOf(address(this)) != held + burned) {
            revert BadSettlement();
        }
        uint256 supply = coin.totalSupply();
        coin.burn(burned);
        if (coin.balanceOf(address(this)) != held || coin.totalSupply() != supply - burned) revert BadSettlement();
        // A market hook may perform additional pool work after the constrained swap.
        if (_price() < limit) revert InsufficientLiquidity();
        emit BoughtAndBurned(amount, burned);
    }

    /// @notice Executes the committed purchase and settles both currencies with the PoolManager.
    /// @dev Only the configured PoolManager may consume the pending callback commitment, once per purchase.
    /// @param data ABI-encoded ETH input in wei and Q64.96 square root price limit.
    /// @return ABI-encoded amount of KRAKT received in token base units.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        bytes32 slot = CALLBACK_SLOT;
        bytes32 expected;
        assembly ("memory-safe") {
            expected := tload(slot)
            tstore(slot, 0)
        }
        if (expected == 0 || expected != keccak256(data)) revert Unauthorized();
        (uint128 amount, uint160 limit) = abi.decode(data, (uint128, uint160));
        PoolKey memory key = _key;
        BalanceDelta delta = poolManager.swap(key, SwapParams(true, -int256(uint256(amount)), limit), "");
        if (delta.amount0() != -int256(uint256(amount)) || delta.amount1() <= 0) revert BadSettlement();
        uint256 bought = uint128(delta.amount1());
        uint256 beforePayment = address(this).balance;
        if (poolManager.settle{value: amount}() != amount || address(this).balance != beforePayment - amount) revert BadSettlement();
        poolManager.take(key.currency1, address(this), bought);
        return abi.encode(bought);
    }
}
