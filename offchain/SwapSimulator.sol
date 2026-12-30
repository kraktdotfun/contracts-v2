// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title IWrappedNative
/// @custom:project Krakt
/// @notice Wraps the native balance supplied by an offchain state override.
interface IWrappedNative {
    /// @notice Wraps the attached native coin 1:1.
    function deposit() external payable;
}

/// @title IUniswapV2PairLike
/// @custom:project Krakt
/// @notice Pair methods used to estimate constant-product output and simulate direct v2 swaps.
interface IUniswapV2PairLike {
    /// @notice The pair's token0.
    /// @return The token address.
    function token0() external view returns (address);
    /// @notice Returns the last recorded pair reserves and update time.
    /// @return Reserve of token0 in token0 base units.
    /// @return Reserve of token1 in token1 base units.
    /// @return Last reserve update time in Unix seconds modulo 2^32.
    function getReserves() external view returns (uint112, uint112, uint32);
    /// @notice Requests output from a v2 pair after the simulator transfers its input.
    /// @param amount0Out Requested token0 output in base units.
    /// @param amount1Out Requested token1 output in base units.
    /// @param to Output recipient.
    /// @param data Callback data, empty for simulated direct swaps.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title IUniswapV2RouterLike
/// @custom:project Krakt
/// @notice Native-asset routes for v2 routers that support fee-on-transfer tokens.
interface IUniswapV2RouterLike {
    /// @notice Buys tokens with the attached native currency.
    /// @param amountOutMin Minimum output in token base units.
    /// @param path Route from wrapped native to the target token.
    /// @param to Token recipient.
    /// @param deadline Latest execution time in Unix seconds.
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external
        payable;
    /// @notice Sells tokens drawn from the caller via `transferFrom` for native currency.
    /// @param amountIn Input amount in token base units.
    /// @param amountOutMin Minimum native output in wei.
    /// @param path Route from the target token to wrapped native.
    /// @param to Native currency recipient.
    /// @param deadline Latest execution time in Unix seconds.
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

/// @title IUniswapV3PoolLike
/// @custom:project Krakt
/// @notice Pool methods for v3 swaps settled through a callback.
interface IUniswapV3PoolLike {
    /// @notice The pool's token0.
    /// @return The token address.
    function token0() external view returns (address);
    /// @notice Executes a v3 swap and calls the caller back to collect the input.
    /// @param recipient Output recipient.
    /// @param zeroForOne True to sell token0 for token1.
    /// @param amountSpecified Positive for exact input, negative for exact output, in asset base units.
    /// @param sqrtPriceLimitX96 Q64.96 square root price bound.
    /// @param data Callback payload.
    /// @return amount0 Signed token0 delta in base units, positive for payment to the pool.
    /// @return amount1 Signed token1 delta in base units, positive for payment to the pool.
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

/// @title SwapSimulator
/// @custom:project Krakt
/// @notice Measures a buy, a test transfer and a sale through a single v2, v3 or v4 pool.
/// @dev Never deploy this contract. Use `eth_call` with runtime code and balances overridden at a disposable
///      address. The v3 callbacks trust caller-supplied pool and token addresses and cannot protect funds.
///      Fund native and wrapped-native routes in wei. For other quotes, supply the ERC-20 balance directly.
///      Use an address with no target tokens because the sale spends the entire remaining token balance.
///      Results describe one simulated transaction at the selected state. A successful sale does not establish
///      future sellability. Route fees, token behavior and balance changes can all affect measured differences.
contract SwapSimulator is IUnlockCallback {
    /// @notice Pool interface used for both directions of the simulated trade.
    enum Kind {
        // A Uniswap v2-style pair.
        V2,
        // A Uniswap v3-style pool.
        V3,
        // A Uniswap v4 pool, traded through its pool manager.
        V4
    }

    /// @notice Caller-supplied route and buy budget.
    /// @dev The caller must match the assets to the pair, pool or pool key and supply the correct router and manager.
    struct Target {
        /// @notice Swap protocol used for the round trip.
        Kind kind;
        /// @notice Pair address for v2 or pool address for v3. Unused on v4.
        address pool;
        /// @notice Target ERC-20 purchased, probed and sold.
        address token;
        /// @notice Quote token, or zero for native v4 settlement. Routed v2 swaps require wrapped native.
        address quote;
        /// @notice Chain's wrapped native token address. Supply a nonzero address even for a native v4 pool.
        address wrappedNative;
        /// @notice Router for a wrapped-native v2 pair. Zero selects a direct pair swap.
        address v2Router;
        /// @notice Buy budget in quote base units, expressed in wei for native and wrapped-native routes.
        uint256 amountIn;
        /// @notice Pool manager handling the v4 unlock and settlement. Unused on v2 and v3.
        IPoolManager poolManager;
        /// @notice Complete v4 pool key including currency ordering and hooks. Unused on v2 and v3.
        PoolKey key;
    }

    /// @notice Observations from the three steps of one simulated transaction.
    /// @dev Amounts use the respective asset's base units. Native amounts use wei. Expected amounts are v2 reserve
    ///      estimates or v3 and v4 swap deltas. Inspect success flags before interpreting zero amounts or empty errors.
    struct Result {
        /// @notice True when the buy returned nonzero expected and observed target token amounts.
        bool buyOk;
        /// @notice True when the sale returned successfully, even with zero proceeds.
        bool sellOk;
        /// @notice True when the probe returned successfully. False for both skipped and failed probes.
        bool transferOk;
        /// @notice Estimated or pool-reported buy output in target token base units.
        uint256 tokensExpected;
        /// @notice Observed increase in the target token balance after buying, in base units.
        uint256 tokensReceived;
        /// @notice Estimated or pool-reported sale output in quote base units.
        uint256 quoteExpected;
        /// @notice Observed sale proceeds in quote base units, including wei for native settlement.
        uint256 quoteReceived;
        /// @notice Amount requested by a successful probe, equal to the received token amount divided by 100 and rounded down.
        uint256 transferSent;
        /// @notice Increase in the probe recipient's target token balance in base units.
        uint256 transferArrived;
        /// @notice Gas consumed through the successful buy self-call and result handling. Zero on failure.
        uint256 buyGas;
        /// @notice Gas consumed through the sale self-call and result handling, including caught failures. Zero if skipped.
        uint256 sellGas;
        /// @notice Raw revert data from a caught buy failure, possibly empty.
        bytes buyError;
        /// @notice Raw revert data from a caught sale failure, possibly empty.
        bytes sellError;
        /// @notice Decrease in the sender's target token balance in base units, potentially above `transferSent`.
        uint256 transferTaken;
    }

    /// @notice A step was called externally or the callback sender did not match the supplied pool or active manager.
    error OnlySelf();
    /// @notice The ERC-20 transfer returned false.
    error UnknownStep();
    /// @notice Either the expected buy output or the observed token balance increase was zero.
    error NoOutput();

    /// @dev Fixed burn address used as the transfer recipient. Some tokens treat it differently from other addresses.
    address internal constant TRANSFER_PROBE = 0x000000000000000000000000000000000000dEaD;
    /// @dev Manager permitted to handle the current v4 unlock, cleared when the unlock returns.
    IPoolManager internal activeManager;

    /// @notice Restricts isolated simulation steps to external calls from this contract.
    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    /// @notice Accepts native coin from sells and from the v4 pool manager.
    receive() external payable {}

    /// @notice Simulates a buy, an optional transfer of 1% of the tokens received and a sale of the remaining balance.
    /// @dev Use only with `eth_call` state overrides. A caught buy failure ends the simulation. A failed transfer
    ///      leaves its fields unset and the sale proceeds with the balance then held. The probe is skipped if its
    ///      amount rounds to zero. The balance read before the sale is outside the self-call handlers and may revert.
    ///      Gas exhaustion or oversized return data can also abort the entire simulation.
    /// @param t Pool, quote asset and buy budget for this simulation.
    /// @return r Outputs, gas observations and any captured buy or sell revert data.
    function simulate(Target calldata t) external returns (Result memory r) {
        uint256 gasStart = gasleft();
        try this.buy(t) returns (uint256 expected, uint256 received) {
            r.buyOk = true;
            r.tokensExpected = expected;
            r.tokensReceived = received;
        } catch (bytes memory reason) {
            r.buyError = reason;
            return r;
        }
        r.buyGas = gasStart - gasleft();
        if (r.tokensReceived == 0) return r;

        // Probe a separate transfer before selling the balance that remains.
        uint256 probe = r.tokensReceived / 100;
        if (probe > 0) {
            try this.transferProbe(t.token, probe) returns (uint256 arrived, uint256 taken) {
                r.transferOk = true;
                r.transferSent = probe;
                r.transferArrived = arrived;
                r.transferTaken = taken;
            } catch {}
        }

        uint256 toSell = IERC20(t.token).balanceOf(address(this));
        gasStart = gasleft();
        try this.sell(t, toSell) returns (uint256 expected, uint256 received) {
            r.sellOk = true;
            r.quoteExpected = expected;
            r.quoteReceived = received;
        } catch (bytes memory reason) {
            r.sellError = reason;
        }
        r.sellGas = gasStart - gasleft();
    }

    /// @notice Buys the target token with the supplied quote budget. Only callable by this simulator.
    /// @dev The v2 router receives native currency. Other wrapped-native routes wrap the budget first.
    ///      Reverts with `NoOutput` if either the estimated output or the token balance increase is zero.
    /// @param t Route and input amount in quote base units.
    /// @return expected Reserve estimate or reported swap output in target token base units.
    /// @return received Net increase in the simulator's target token balance in base units.
    function buy(Target calldata t) external onlySelf returns (uint256 expected, uint256 received) {
        uint256 before = IERC20(t.token).balanceOf(address(this));
        if (t.kind == Kind.V2 && t.v2Router != address(0)) {
            expected = _v2Out(t.pool, t.wrappedNative, t.amountIn);
            IUniswapV2RouterLike(t.v2Router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: t.amountIn}(
                0, _path(t.wrappedNative, t.token), address(this), block.timestamp
            );
        } else if (t.kind == Kind.V2) {
            _fund(t);
            expected = _v2Swap(t.pool, t.quote, t.token, t.amountIn);
        } else if (t.kind == Kind.V3) {
            _fund(t);
            expected = _v3Swap(t.pool, t.quote, t.amountIn);
        } else {
            _fund(t);
            expected = _v4Swap(t, true, t.amountIn);
        }
        received = IERC20(t.token).balanceOf(address(this)) - before;
        if (expected == 0 || received == 0) revert NoOutput();
    }

    /// @notice Attempts to sell the specified target token amount. Only callable by this simulator.
    /// @dev A successful return permits zero proceeds. Native v4 and routed v2 sales pay in wei.
    ///      Other sales pay in the quote token's own base units.
    /// @param t Route used for the preceding purchase.
    /// @param amount Target token input in base units.
    /// @return expected Reserve estimate or reported swap output in quote base units.
    /// @return received Observed increase in the simulator's quote balance in the same units.
    function sell(Target calldata t, uint256 amount) external onlySelf returns (uint256 expected, uint256 received) {
        if (t.kind == Kind.V2 && t.v2Router != address(0)) {
            // Estimate output before the router draws the input via transferFrom.
            expected = _v2Out(t.pool, t.token, amount);
            _approve(t.token, t.v2Router, amount);
            uint256 before = address(this).balance;
            IUniswapV2RouterLike(t.v2Router)
                .swapExactTokensForETHSupportingFeeOnTransferTokens(
                    amount, 0, _path(t.token, t.wrappedNative), address(this), block.timestamp
                );
            received = address(this).balance - before;
        } else if (t.kind == Kind.V2) {
            // Use the nominal amount for the estimate and the observed pair input for settlement.
            expected = _v2Out(t.pool, t.token, amount);
            uint256 before = IERC20(t.quote).balanceOf(address(this));
            _v2SwapIn(t.pool, t.token, t.quote, amount);
            received = IERC20(t.quote).balanceOf(address(this)) - before;
        } else if (t.kind == Kind.V3) {
            uint256 before = IERC20(t.quote).balanceOf(address(this));
            expected = _v3Swap(t.pool, t.token, amount);
            received = IERC20(t.quote).balanceOf(address(this)) - before;
        } else {
            bool native = t.quote == address(0);
            uint256 before = native ? address(this).balance : IERC20(t.quote).balanceOf(address(this));
            expected = _v4Swap(t, false, amount);
            received = (native ? address(this).balance : IERC20(t.quote).balanceOf(address(this))) - before;
        }
    }

    /// @notice Measures both sides of a transfer to `TRANSFER_PROBE`. Only callable by this simulator.
    /// @dev A smaller recipient increase or a larger sender decrease can indicate a transfer charge.
    ///      The recipient is a burn address, so the result can differ from a wallet-to-wallet transfer.
    /// @param token Target token contract.
    /// @param amount Requested transfer in token base units.
    /// @return arrived Increase in the probe address balance in base units.
    /// @return taken Decrease in the simulator balance in base units, floored at zero.
    function transferProbe(address token, uint256 amount) external onlySelf returns (uint256 arrived, uint256 taken) {
        uint256 receiverBefore = IERC20(token).balanceOf(TRANSFER_PROBE);
        uint256 senderBefore = IERC20(token).balanceOf(address(this));
        _transfer(token, TRANSFER_PROBE, amount);
        arrived = IERC20(token).balanceOf(TRANSFER_PROBE) - receiverBefore;
        uint256 senderAfter = IERC20(token).balanceOf(address(this));
        taken = senderBefore > senderAfter ? senderBefore - senderAfter : 0;
    }

    /// @dev Estimates output from stored reserves assuming a 0.30% input fee. Other fees or pricing rules
    ///      can change the observed output or cause a direct swap to revert.
    function _v2Out(address pair, address tokenIn, uint256 amountIn) internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = IUniswapV2PairLike(pair).getReserves();
        bool inIs0 = IUniswapV2PairLike(pair).token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 withFee = amountIn * 997;
        return (withFee * rOut) / (rIn * 1000 + withFee);
    }

    /// @dev Computes the buy output before paying the full input. A taxed quote transfer can underfund the pair.
    function _v2Swap(address pair, address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256 expected) {
        expected = _v2Out(pair, tokenIn, amountIn);
        _transfer(tokenIn, pair, amountIn);
        _v2Take(pair, tokenOut, expected);
    }

    /// @dev Calculates sale output from the pair balance above its reserves after transfer. Reading reserves
    ///      after payment accounts for tokens that execute their own swaps during a transfer.
    function _v2SwapIn(address pair, address tokenIn, address tokenOut, uint256 amount) internal {
        bool inIs0 = IUniswapV2PairLike(pair).token0() == tokenIn;
        _transfer(tokenIn, pair, amount);
        (uint112 r0, uint112 r1,) = IUniswapV2PairLike(pair).getReserves();
        uint256 arrived = IERC20(tokenIn).balanceOf(pair) - (inIs0 ? uint256(r0) : uint256(r1));
        _v2Take(pair, tokenOut, _v2Out(pair, tokenIn, arrived));
    }

    /// @dev Asks the pair to send `amountOut` of `tokenOut` to this contract, for input already transferred to the pair.
    function _v2Take(address pair, address tokenOut, uint256 amountOut) internal {
        bool outIs0 = IUniswapV2PairLike(pair).token0() == tokenOut;
        IUniswapV2PairLike(pair).swap(outIs0 ? amountOut : 0, outIs0 ? 0 : amountOut, address(this), "");
    }

    /// @dev Requests exact input using the outer tick price bound. The negative output delta gives the pool's
    ///      reported output before any tax on the transfer to the simulator.
    function _v3Swap(address pool, address tokenIn, uint256 amountIn) internal returns (uint256 expected) {
        bool zeroForOne = IUniswapV3PoolLike(pool).token0() == tokenIn;
        (int256 a0, int256 a1) = IUniswapV3PoolLike(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                abi.encode(pool, tokenIn)
            );
        int256 out = zeroForOne ? a1 : a0;
        expected = out < 0 ? uint256(-out) : 0;
    }

    /// @notice Pays the v3 input amount requested by the callback.
    /// @dev The pool address comes from caller-controlled data. This check provides no deployment protection.
    /// @param amount0Delta Signed token0 delta in base units, positive when owed to the pool.
    /// @param amount1Delta Signed token1 delta in base units, positive when owed to the pool.
    /// @param data ABI-encoded pool address and input token address.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        (address pool, address tokenIn) = abi.decode(data, (address, address));
        if (msg.sender != pool) revert OnlySelf();
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        _transfer(tokenIn, pool, owed);
    }

    /// @notice Pays the v3 input amount under the PancakeSwap callback selector.
    /// @dev The pool address comes from caller-controlled data. Use only in an offchain simulation.
    /// @param amount0Delta Signed token0 delta in base units, positive when owed to the pool.
    /// @param amount1Delta Signed token1 delta in base units, positive when owed to the pool.
    /// @param data ABI-encoded pool address and input token address.
    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        (address pool, address tokenIn) = abi.decode(data, (address, address));
        if (msg.sender != pool) revert OnlySelf();
        _transfer(tokenIn, pool, uint256(amount0Delta > 0 ? amount0Delta : amount1Delta));
    }

    /// @dev Registers the target manager for one unlock and decodes the gross output returned by the callback.
    function _v4Swap(Target calldata t, bool isBuy, uint256 amountIn) internal returns (uint256 expected) {
        activeManager = t.poolManager;
        expected = abi.decode(t.poolManager.unlock(abi.encode(t, isBuy, amountIn)), (uint256));
        activeManager = IPoolManager(address(0));
    }

    /// @notice Executes and settles one v4 swap for the active pool manager.
    /// @dev Requests exact input with the outer tick price bound and empty hook data. Settles the negative input
    ///      delta in native currency or ERC-20 tokens, then takes any positive output delta.
    /// @param data ABI-encoded target, buy direction flag and input amount in base units.
    /// @return Gross output in asset base units, ABI-encoded as a `uint256`.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(activeManager)) revert OnlySelf();
        (Target memory t, bool isBuy, uint256 amountIn) = abi.decode(data, (Target, bool, uint256));
        Currency input = isBuy ? Currency.wrap(t.quote) : Currency.wrap(t.token);
        Currency output = isBuy ? Currency.wrap(t.token) : Currency.wrap(t.quote);
        bool zeroForOne = Currency.unwrap(t.key.currency0) == Currency.unwrap(input);
        BalanceDelta delta = t.poolManager
            .swap(
                t.key,
                SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
                bytes("")
            );
        int128 inDelta = zeroForOne ? delta.amount0() : delta.amount1();
        int128 outDelta = zeroForOne ? delta.amount1() : delta.amount0();
        uint256 owed = inDelta < 0 ? uint256(uint128(-inDelta)) : 0;
        uint256 paid = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        t.poolManager.sync(input);
        if (input.isAddressZero()) {
            t.poolManager.settle{value: owed}();
        } else {
            _transfer(Currency.unwrap(input), address(t.poolManager), owed);
            t.poolManager.settle();
        }
        if (paid > 0) t.poolManager.take(output, address(this), paid);
        return abi.encode(paid);
    }

    /// @dev Wraps native currency for a wrapped-native quote. Native v4 inputs settle directly, while other
    ///      ERC-20 quotes require a balance supplied through a state override.
    function _fund(Target calldata t) internal {
        if (t.quote == t.wrappedNative) IWrappedNative(t.wrappedNative).deposit{value: t.amountIn}();
    }

    /// @dev The two-token swap path from `a` to `b` for a v2 router.
    function _path(address a, address b) internal pure returns (address[] memory path) {
        path = new address[](2);
        path[0] = a;
        path[1] = b;
    }

    /// @dev Bubbles up a reverted approval. Return data, including a false result, is ignored. The router
    ///      attempts the transfer using the allowance in effect after the call.
    function _approve(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    /// @dev Accepts empty return data or an encoded true. Propagates a reverted transfer and raises
    ///      `UnknownStep` on an encoded false. Malformed nonempty return data may fail decoding.
    function _transfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        if (ret.length > 0 && !abi.decode(ret, (bool))) revert UnknownStep();
    }
}
