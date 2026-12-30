// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {LaunchMath} from "../launch/LaunchMath.sol";
import {Types} from "../libraries/Types.sol";

/// @title IPoolRegistrar
/// @custom:project Krakt
/// @notice The hook call that records a market's official pool.
interface IPoolRegistrar {
    /// @notice Records `key` as the official pool for `token`.
    /// @param token The market's token.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param key The pool key.
    /// @return marketId The market id, which is the pool id.
    function registerOfficialPool(address token, address quote, PoolKey calldata key) external returns (bytes32 marketId);
}

/// @title KraktLiquidity
/// @custom:project Krakt
/// @notice Initializes Krakt pools and deposits the launch supply in a permanent Uniswap v4 position.
/// @dev The adapter owns the launch position and exposes no withdrawal path or administrative controls.
/// Other liquidity providers can maintain separate positions in the same pool.
contract KraktLiquidity is IUnlockCallback {
    using SafeERC20 for IERC20;

    /// @notice Tick range and liquidity of the launch position identified by positionSalt.
    struct Position {
        /// @notice Lower tick of the range.
        int24 lower;
        /// @notice Upper tick of the range.
        int24 upper;
        /// @notice Liquidity the position holds, in the pool's liquidity units.
        uint128 liquidity;
    }

    /// @notice A market's pool and launch position.
    struct MarketLiquidity {
        /// @notice Quote token, or address zero for native ETH.
        address quote;
        /// @notice Whether the market token is the pool's currency0.
        bool tokenIsCurrency0;
        /// @notice The pool id. Zero for an unknown token.
        bytes32 marketId;
        /// @notice Token-only range holding the whole supply, from the launch price to the end of the usable tick
        /// range.
        Position launch;
    }

    /// @notice The Uniswap v4 pool manager.
    IPoolManager public immutable poolManager;
    /// @notice The hook every pool created here uses.
    address public immutable hook;
    /// @notice Tick spacing of every pool created here.
    int24 public immutable tickSpacing;
    /// @notice The market registry, which names the launch factories allowed to create markets.
    KraktMarket public immutable marketCore;
    /// @dev Each market's pool and launch position, by market token. Read through `marketLiquidity`.
    mapping(address token => MarketLiquidity market) private _markets;

    /// @notice A market's pool was created and its launch position added.
    /// @param token The market's token.
    /// @param marketId The pool id.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param startCap Quote value of the full supply in base units before tick rounding.
    /// @param launchLiquidity Liquidity of the launch position, in the pool's liquidity units.
    /// @param initialSqrtPriceX96 Starting price, as a Q64.96 square root price.
    /// @param tickLower Lower tick of the launch position.
    /// @param tickUpper Upper tick of the launch position.
    event LaunchMarketCreated(
        address indexed token,
        bytes32 indexed marketId,
        address indexed quote,
        uint256 startCap,
        uint128 launchLiquidity,
        uint160 initialSqrtPriceX96,
        int24 tickLower,
        int24 tickUpper
    );

    /// @notice The caller is not allowed to make this call.
    error Unauthorized();
    /// @notice A constructor argument is not valid.
    error InvalidConfig();
    /// @notice The market already exists or its arguments are invalid.
    error InvalidMarket();
    /// @notice The launch position would get no liquidity.
    error BadLiquidity();
    /// @notice PoolManager credit or the adapter's balance change differed from the expected payment.
    error ShortSettlement();

    /// @notice Creates the adapter for one pool manager, hook and tick spacing.
    /// @dev Reverts with `InvalidConfig` for a zero pool manager or hook, or a tick spacing that is not positive.
    /// @param marketCore_ The market registry.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The hook every pool uses.
    /// @param tickSpacing_ Tick spacing of every pool.
    constructor(KraktMarket marketCore_, IPoolManager poolManager_, address hook_, int24 tickSpacing_) {
        if (address(marketCore_) == address(0) || address(poolManager_) == address(0) || hook_ == address(0) || tickSpacing_ <= 0) {
            revert InvalidConfig();
        }
        marketCore = marketCore_;
        poolManager = poolManager_;
        hook = hook_;
        tickSpacing = tickSpacing_;
    }

    /// @notice Initializes a registered pool and deposits the launch supply as one-sided liquidity.
    /// @dev Only a launch factory that `KraktMarket` allows may call, after funding the adapter. A later factory can
    /// therefore share these pools, this hook and this router without a second set of contracts. Currency order determines the opening boundary.
    /// Pool initialization and position settlement are atomic.
    /// @param token The market's token.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param startCap Quote value of the full supply in base units before tick rounding.
    /// @return marketId The pool id.
    /// @return initialSqrtPriceX96 Starting price, as a Q64.96 square root price.
    function createMarket(address token, address quote, uint256 startCap) external returns (bytes32 marketId, uint160 initialSqrtPriceX96) {
        if (!marketCore.isRegistrar(msg.sender)) revert Unauthorized();
        MarketLiquidity storage market_ = _markets[token];
        if (token == quote || market_.marketId != bytes32(0) || startCap == 0) revert InvalidMarket();

        bool tokenIs0 = token < quote;
        int24 lower;
        int24 upper;
        (lower, upper, initialSqrtPriceX96) = LaunchMath.startRange(tokenIs0, Types.TOTAL_SUPPLY, startCap, tickSpacing);
        uint128 liquidity = _liquidityForTokenSide(tokenIs0, lower, upper, Types.TOTAL_SUPPLY);

        PoolKey memory key = _key(token, quote, tokenIs0);
        marketId = IPoolRegistrar(hook).registerOfficialPool(token, quote, key);
        if (marketId == bytes32(0)) revert InvalidMarket();

        market_.quote = quote;
        market_.tokenIsCurrency0 = tokenIs0;
        market_.marketId = marketId;
        market_.launch = Position(lower, upper, liquidity);

        poolManager.initialize(key, initialSqrtPriceX96);
        poolManager.unlock(abi.encode(key, lower, upper, liquidity, positionSalt(token)));

        emit LaunchMarketCreated(token, marketId, quote, startCap, liquidity, initialSqrtPriceX96, lower, upper);
    }

    /// @notice Returns the active portion of the adapter's launch liquidity at a square root price.
    /// @dev The range includes the opening boundary and excludes the far boundary. Other providers' positions are
    /// excluded.
    /// @param token The market's token.
    /// @param sqrtPrice The price to check, as a Q64.96 square root price.
    /// @return The launch position's liquidity, or zero outside its range, for an unknown market or a zero price.
    function lockedLiquidityAt(address token, uint160 sqrtPrice) external view returns (uint128) {
        MarketLiquidity storage market_ = _markets[token];
        if (market_.marketId == bytes32(0) || sqrtPrice == 0) return 0;
        Position memory position = market_.launch;
        uint160 low = TickMath.getSqrtPriceAtTick(position.lower);
        uint160 high = TickMath.getSqrtPriceAtTick(position.upper);
        bool inside = market_.tokenIsCurrency0 ? (sqrtPrice >= low && sqrtPrice < high) : (sqrtPrice > low && sqrtPrice <= high);
        return inside ? position.liquidity : 0;
    }

    /// @notice The adapter's full record of a market's pool and launch position.
    /// @param token The market's token.
    /// @return The record. A zero `marketId` means the market is unknown.
    function marketLiquidity(address token) external view returns (MarketLiquidity memory) {
        return _markets[token];
    }

    /// @notice The Uniswap v4 pool key of a market.
    /// @param token The market's token.
    /// @return The pool key, or an all-zero key for an unknown market.
    function poolKey(address token) public view returns (PoolKey memory) {
        MarketLiquidity storage market_ = _markets[token];
        if (market_.marketId == bytes32(0)) return PoolKey(Currency.wrap(address(0)), Currency.wrap(address(0)), 0, 0, IHooks(address(0)));
        return _key(token, market_.quote, market_.tokenIsCurrency0);
    }

    /// @notice The salt of the adapter's launch position in a market's pool. With the adapter's address and the
    /// position's ticks it identifies the position in the pool manager.
    /// @dev Derived from the token alone, so it is the same whether or not the market exists.
    /// @param token The market's token.
    /// @return Salt of the `launch` position.
    function positionSalt(address token) public pure returns (bytes32) {
        return keccak256(abi.encode("LAUNCH", token));
    }

    /// @notice Adds a market's launch position while the pool manager is unlocked by `createMarket`. Pool manager
    /// only.
    /// @dev The pool manager calls back only the account that unlocked it, and the adapter unlocks it only from
    /// `createMarket`, so `data` is always the adapter's own. Reverts with `Unauthorized` for any other caller, and
    /// with `ShortSettlement` when the token does not reach the pool manager in full.
    /// @param data The ABI-encoded pool key, lower tick, upper tick, liquidity and salt of the launch position.
    /// @return Empty bytes.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        (PoolKey memory key, int24 lower, int24 upper, uint128 liquidity, bytes32 salt) =
            abi.decode(data, (PoolKey, int24, int24, uint128, bytes32));
        (BalanceDelta delta,) = poolManager.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), "");
        _pay(key.currency0, delta.amount0());
        _pay(key.currency1, delta.amount1());
        return "";
    }

    /// @dev Pays one currency's debt to the pool manager with sync, transfer and settle. The launch position holds
    /// the market token only, so a currency with no debt is skipped. The adapter's own balance must fall by exactly
    /// what it paid, so a token that charges the sender more than it delivers is refused too.
    function _pay(Currency currency, int128 delta) private {
        if (delta >= 0) return;
        uint256 paid = uint256(uint128(-delta));
        poolManager.sync(currency);
        IERC20 asset = IERC20(Currency.unwrap(currency));
        uint256 before = asset.balanceOf(address(this));
        asset.safeTransfer(address(poolManager), paid);
        if (poolManager.settle() != paid || before - asset.balanceOf(address(this)) != paid) revert ShortSettlement();
    }

    /// @dev Build a sorted zero-LP-fee pool key using the adapter's tick spacing and hook.
    function _key(address token, address quote, bool tokenIs0) private view returns (PoolKey memory) {
        (address currency0, address currency1) = tokenIs0 ? (token, quote) : (quote, token);
        return PoolKey(Currency.wrap(currency0), Currency.wrap(currency1), 0, tickSpacing, IHooks(hook));
    }

    /// @dev Liquidity that `amount` market tokens fund in a range holding only the market token, rounded down.
    /// Reverts with `BadLiquidity` when it is zero.
    function _liquidityForTokenSide(bool tokenIs0, int24 lower, int24 upper, uint256 amount) private pure returns (uint128) {
        uint160 a = TickMath.getSqrtPriceAtTick(lower);
        uint160 b = TickMath.getSqrtPriceAtTick(upper);
        uint128 liquidity =
            tokenIs0 ? LiquidityAmounts.getLiquidityForAmount0(a, b, amount) : LiquidityAmounts.getLiquidityForAmount1(a, b, amount);
        if (liquidity == 0) revert BadLiquidity();
        return liquidity;
    }
}
