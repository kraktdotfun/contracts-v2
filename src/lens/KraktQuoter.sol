// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktRouter} from "../market/KraktRouter.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";

/// @title KraktQuoter
/// @custom:project Krakt
/// @notice Estimates exact-input and exact-output trades against the current Uniswap v4 pool state.
/// @dev The simulation walks a bounded number of ticks and accounts for Krakt fees in the quote asset. Check
/// complete before using a result. Pool state may change before execution.
contract KraktQuoter {
    using StateLibrary for IPoolManager;

    /// @notice Most swap steps one quote replays. Each step ends at the next initialized tick or at the end of a
    /// tick bitmap word. A quote that needs more steps ends early with `complete` false.
    uint256 public constant MAX_STEPS = 256;

    /// @notice The result of one quote.
    struct Quote {
        /// @notice Output after fees in token units for buys or quote units for sells, both in base units.
        uint256 amountOut;
        /// @notice Input in base units, including quote fees on buys. For exact input this is the amount requested.
        /// For incomplete exact output it reflects only the simulated fill.
        uint256 amountInUsed;
        /// @notice Platform charge in raw quote units.
        uint256 platformFee;
        /// @notice Creator charge in raw quote units.
        uint256 projectFee;
        /// @notice The pool's square-root price before the trade, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceBefore;
        /// @notice The pool's square-root price after the trade, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceAfter;
        /// @notice How far the price moves, in basis points of the lower of the two prices, rounded down.
        uint256 priceMoveBps;
        /// @notice True if the simulation filled the specified amount. A price boundary or the simulation step
        /// limit can produce an incomplete quote. Only a complete result represents the requested trade.
        bool complete;
    }

    /// @notice Intermediate state while simulating a swap across initialized ticks.
    struct Walk {
        /// @notice Current square root price in Q64.96 format.
        uint160 sqrtPrice;
        /// @notice Tick at the current step, accounting for the direction of the last crossing.
        int24 tick;
        /// @notice Active liquidity at this tick.
        uint128 liquidity;
        /// @notice Unfilled input or output in base units of the specified currency.
        uint256 remaining;
        /// @notice Accumulated pool output for exact input, or pool input including swap fees for exact output.
        uint256 other;
        /// @notice Combined pool fee for this direction, in millionths. Excludes Krakt fees.
        uint24 swapFee;
        /// @notice Square root price at which simulation stops, in Q64.96 format.
        uint160 limit;
        /// @notice Number of ticks between usable liquidity boundaries.
        int24 spacing;
        /// @notice True when remaining counts the requested output.
        bool exactOutput;
    }

    /// @notice The Krakt router, whose trades the quotes mirror.
    KraktRouter public immutable router;
    /// @notice The market registry.
    KraktMarket public immutable marketCore;

    /// @notice The arrays passed to `quoteMany` differ in length.
    error LengthMismatch();
    /// @notice A quoted amount is above 2^255 - 1, the largest amount a Uniswap v4 swap can specify.
    error AmountTooLarge();

    /// @notice Creates the quoter for one router.
    /// @param router_ The Krakt router. The market registry is read from it.
    constructor(KraktRouter router_) {
        router = router_;
        marketCore = router_.marketCore();
    }

    /// @notice Estimates the tokens received for a fixed quote input.
    /// @dev The fee rounds up and is deducted before the pool swap.
    /// @param token The market token.
    /// @param amountIn Quote to spend, fees included, in quote base units.
    /// @return result Estimated token output, fee split, price movement and completion status.
    function quoteBuy(address token, uint256 amountIn) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        KraktLiquidity adapter = KraktLiquidity(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 fee = _feeWithin(amountIn, bps);
        result.amountInUsed = amountIn;
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        (, result.amountOut, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, _quoteIsCurrency0(adapter, token, market_.quote), amountIn - fee, false);
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Estimates net quote proceeds for a fixed token input.
    /// @dev The fee rounds up and is deducted from gross pool output.
    /// @param token The market token.
    /// @param amountIn Market tokens to sell, in token base units.
    /// @return result Estimated net proceeds, fee split, price movement and completion status.
    function quoteSell(address token, uint256 amountIn) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        KraktLiquidity adapter = KraktLiquidity(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 gross;
        result.amountInUsed = amountIn;
        (, gross, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, !_quoteIsCurrency0(adapter, token, market_.quote), amountIn, false);
        uint256 fee = _feeWithin(gross, bps);
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.amountOut = gross - fee;
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Estimates the total quote required to buy a fixed token amount.
    /// @dev The input includes fees rounded up on top of the pool input. Treat an incomplete simulation as a
    /// partial result.
    /// @param token The market token.
    /// @param tokensOut Market tokens to buy, in token base units.
    /// @return result The quote. `amountInUsed` is the quote to pay, fees included, in quote base units.
    function quoteBuyExactOutput(address token, uint256 tokensOut) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        KraktLiquidity adapter = KraktLiquidity(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        uint256 poolIn;
        (result.amountOut, poolIn, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, _quoteIsCurrency0(adapter, token, market_.quote), tokensOut, true);
        uint256 fee = _feeOnTop(poolIn, bps);
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.amountInUsed = poolIn + fee;
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Estimates the tokens required to receive a fixed net quote amount.
    /// @dev The pool must deliver enough quote to cover both the requested amount and the rounded fee. Check
    /// complete before using the input estimate.
    /// @param token The market token.
    /// @param quoteOut Quote to receive after fees, in quote base units.
    /// @return result The quote. `amountInUsed` is the market tokens to sell, in token base units.
    function quoteSellExactOutput(address token, uint256 quoteOut) public view returns (Quote memory result) {
        Types.Market memory market_ = marketCore.market(token);
        KraktLiquidity adapter = KraktLiquidity(payable(market_.adapter));
        uint256 bps = uint256(market_.protocolFeeBps) + market_.projectFeeBps;
        if (quoteOut > uint256(type(int256).max)) revert AmountTooLarge();
        uint256 fee = _feeOnTop(quoteOut, bps);
        uint256 paid;
        (paid, result.amountInUsed, result.sqrtPriceBefore, result.sqrtPriceAfter, result.complete) =
            _walk(adapter, market_.marketId, !_quoteIsCurrency0(adapter, token, market_.quote), quoteOut + fee, true);
        if (result.complete) {
            result.amountOut = quoteOut;
        } else {
            fee = _feeWithin(paid, bps);
            result.amountOut = paid - fee;
        }
        (result.platformFee, result.projectFee) = _splitFee(fee, market_.protocolFeeBps, bps);
        result.priceMoveBps = _moveBps(result.sqrtPriceBefore, result.sqrtPriceAfter);
    }

    /// @notice Checks whether the market has a recorded launch timestamp.
    /// @dev Registration alone does not guarantee sufficient liquidity for a particular trade.
    /// @param token The market token.
    /// @return True if the token has a registered launch timestamp.
    function exactOutputAllowed(address token) external view returns (bool) {
        Types.Market memory market_ = marketCore.market(token);
        return market_.launchTimestamp != 0;
    }

    /// @notice Quotes several exact-input buys and sells, each against the current pool state, independently of the
    /// others.
    /// @dev Reverts with `LengthMismatch` when the three arrays differ in length, and when any token is not a
    /// registered market.
    /// @param tokens The market token of each trade.
    /// @param amountsIn Input per trade in raw quote units for buys or token base units for sells.
    /// @param isBuys For each trade, true for a buy and false for a sell.
    /// @return results One quote per trade, in the order given.
    function quoteMany(address[] calldata tokens, uint256[] calldata amountsIn, bool[] calldata isBuys)
        external
        view
        returns (Quote[] memory results)
    {
        uint256 len = tokens.length;
        if (len != amountsIn.length || len != isBuys.length) revert LengthMismatch();
        results = new Quote[](len);
        for (uint256 i; i < len; ++i) {
            results[i] = isBuys[i] ? quoteBuy(tokens[i], amountsIn[i]) : quoteSell(tokens[i], amountsIn[i]);
        }
    }

    /// @dev Whether the market's quote is currency0 of its pool, which is the swap direction (`zeroForOne`) of a
    /// buy.
    function _quoteIsCurrency0(KraktLiquidity adapter, address token, address quote) private view returns (bool) {
        return Currency.unwrap(adapter.poolKey(token).currency0) == quote;
    }

    /// @dev Simulate up to MAX_STEPS using the pool's directional fee. Report the filled amount and terminal price
    /// even if the walk reaches its price or step limit.
    function _walk(KraktLiquidity adapter, bytes32 marketId, bool zeroForOne, uint256 amount, bool exactOutput)
        private
        view
        returns (uint256 swapped, uint256 other, uint160 before, uint160 afterSwap, bool complete)
    {
        if (amount > uint256(type(int256).max)) revert AmountTooLarge();
        IPoolManager pm = adapter.poolManager();
        PoolId id = PoolId.wrap(marketId);
        (uint160 sqrtPrice, int24 tick, uint24 protocolFee, uint24 lpFee) = pm.getSlot0(id);
        before = sqrtPrice;
        uint16 oneWayFee = zeroForOne ? ProtocolFeeLibrary.getZeroForOneFee(protocolFee) : ProtocolFeeLibrary.getOneForZeroFee(protocolFee);
        Walk memory walk = Walk(
            sqrtPrice,
            tick,
            pm.getLiquidity(id),
            amount,
            0,
            oneWayFee == 0 ? lpFee : ProtocolFeeLibrary.calculateSwapFee(oneWayFee, lpFee),
            zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
            adapter.tickSpacing(),
            exactOutput
        );
        for (uint256 i; i < MAX_STEPS && walk.remaining != 0 && walk.sqrtPrice != walk.limit; ++i) {
            _step(pm, id, walk, zeroForOne);
        }
        return (amount - walk.remaining, walk.other, before, walk.sqrtPrice, walk.remaining == 0);
    }

    /// @dev One swap step to the next initialized tick (or the end of the bitmap word), as `Pool.swap` in v4-core
    /// does it, crossing the tick's liquidity when it is reached. An exact-input step uses up input (pool fee
    /// included) and collects output. An exact-output step uses up output and adds up the input it costs (pool fee
    /// included).
    function _step(IPoolManager pm, PoolId id, Walk memory walk, bool zeroForOne) private view {
        (int24 next, bool initialized) = _nextTick(pm, id, walk.tick, walk.spacing, zeroForOne);
        if (next < TickMath.MIN_TICK) next = TickMath.MIN_TICK;
        if (next > TickMath.MAX_TICK) next = TickMath.MAX_TICK;
        uint160 sqrtNext = TickMath.getSqrtPriceAtTick(next);
        uint160 start = walk.sqrtPrice;
        (uint160 reached, uint256 stepIn, uint256 stepOut, uint256 stepFee) = SwapMath.computeSwapStep(
            start,
            SwapMath.getSqrtPriceTarget(zeroForOne, sqrtNext, walk.limit),
            walk.liquidity,
            walk.exactOutput ? int256(walk.remaining) : -int256(walk.remaining),
            walk.swapFee
        );
        walk.sqrtPrice = reached;
        if (walk.exactOutput) {
            walk.remaining -= stepOut;
            walk.other += stepIn + stepFee;
        } else {
            walk.remaining -= stepIn + stepFee;
            walk.other += stepOut;
        }
        if (reached == sqrtNext) {
            if (initialized) {
                (, int128 net) = pm.getTickLiquidity(id, next);
                walk.liquidity = LiquidityMath.addDelta(walk.liquidity, zeroForOne ? -net : net);
            }
            walk.tick = zeroForOne ? next - 1 : next;
        } else if (reached != start) {
            walk.tick = TickMath.getTickAtSqrtPrice(reached);
        }
    }

    /// @dev `TickBitmap.nextInitializedTickWithinOneWord` from v4-core, reading the bitmap through `StateLibrary`.
    function _nextTick(IPoolManager pm, PoolId id, int24 tick, int24 spacing, bool lte)
        private
        view
        returns (int24 next, bool initialized)
    {
        unchecked {
            int24 compressed = tick / spacing;
            // Solidity truncates toward zero. Bitmap lookup needs floor division for negative ticks.
            if (tick < 0 && tick % spacing != 0) --compressed;
            if (lte) {
                int16 word = int16(compressed >> 8);
                uint8 bit = uint8(uint24(compressed) & 0xff);
                uint256 masked = pm.getTickBitmap(id, word) & (type(uint256).max >> (uint256(type(uint8).max) - bit));
                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bit - BitMath.mostSignificantBit(masked)))) * spacing
                    : (compressed - int24(uint24(bit))) * spacing;
            } else {
                int24 above = compressed + 1;
                int16 word = int16(above >> 8);
                uint8 bit = uint8(uint24(above) & 0xff);
                uint256 masked = pm.getTickBitmap(id, word) & ~((uint256(1) << bit) - 1);
                initialized = masked != 0;
                next = initialized
                    ? (above + int24(uint24(BitMath.leastSignificantBit(masked) - bit))) * spacing
                    : (above + int24(uint24(type(uint8).max - bit))) * spacing;
            }
        }
    }

    /// @dev Compute the absolute price change relative to the lower price by squaring the ratio of square root
    /// prices.
    function _moveBps(uint160 before, uint160 afterSwap) private pure returns (uint256) {
        if (before == 0) return 0;
        uint160 high = afterSwap > before ? afterSwap : before;
        uint160 low = afterSwap > before ? before : afterSwap;
        uint256 ratio = FullMath.mulDiv(FullMath.mulDiv(high, Types.BPS, low), high, low);
        return ratio - Types.BPS;
    }

    /// @dev Round the fee on a gross quote amount up to the next base unit.
    function _feeWithin(uint256 gross, uint256 bps) private pure returns (uint256) {
        return (gross * bps + Types.BPS - 1) / Types.BPS;
    }

    /// @dev The fee to add to a net quote amount so that the fee is `bps` of the total, rounded up, as `KraktHook`
    /// computes it. `bps` is always below 10,000.
    function _feeOnTop(uint256 net, uint256 bps) private pure returns (uint256) {
        uint256 rest = Types.BPS - bps;
        return (net * Types.BPS + rest - 1) / rest - net;
    }

    /// @dev Match the hook by rounding the platform allocation down and assigning the remainder to the creator.
    function _splitFee(uint256 totalFee, uint256 protocolBps, uint256 bps) private pure returns (uint256 platformFee, uint256 projectFee) {
        if (totalFee == 0) return (0, 0);
        platformFee = totalFee * protocolBps / bps;
        projectFee = totalFee - platformFee;
    }
}
