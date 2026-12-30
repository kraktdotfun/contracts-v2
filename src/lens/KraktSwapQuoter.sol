// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IV3Pool} from "../market/IV3Pool.sol";
import {Types} from "../libraries/Types.sol";
import {IPairPool, KraktSwap} from "../market/KraktSwap.sol";

/// @title KraktSwapQuoter
/// @custom:project Krakt
/// @notice Estimates outputs for KraktSwap routes without requiring trader balances or approvals.
/// @dev Use eth_call. The quoter simulates v3 and v4 hops by reverting swaps and reads pair prices
/// or reserves directly. Repeated visits to a pool start from the same state. Public quotes exclude
/// transfer taxes. A reserve quote for a registered taxed pair uses the maximum allowed tax.
contract KraktSwapQuoter is IUnlockCallback {
    using SafeCast for uint256;

    /// @notice Router supplying venue configuration, conversion restrictions and fee rates.
    KraktSwap public immutable router;

    /// @notice Returns the simulated output through revert data to undo the pool swap.
    /// @param amountOut Output of the simulated hop in base units.
    error Quoted(uint256 amountOut);

    /// @notice Binds the quoter to one router.
    /// @param router_ KraktSwap instance whose routes will be quoted.
    constructor(KraktSwap router_) {
        router = router_;
    }

    /// @notice Estimates net output and the separate router fee across all paths.
    /// @param from The asset sold, zero for ETH.
    /// @param to The asset bought, zero for ETH.
    /// @param amountIn Exact input in base units.
    /// @param feeOnInput True to deduct the router fee from input, false to deduct it from output.
    /// @param paths Input allocation and ordered hops for each route.
    /// @return out Estimated net output in base units.
    /// @return fee Router fee in the selected fee asset. Pool and hook fees are reflected in the output.
    function quote(address from, address to, uint256 amountIn, bool feeOnInput, KraktSwap.Path[] calldata paths)
        external
        returns (uint256 out, uint256 fee)
    {
        if (from == to || paths.length == 0) revert KraktSwap.InvalidRoute();
        uint256 bps = router.feeBps();
        uint256 left = amountIn;
        for (uint256 i; i < paths.length; ++i) {
            uint256 part = i + 1 == paths.length ? left : amountIn * paths[i].share / Types.BPS;
            left -= part;
            uint256 rate = bps == 0 || router.paysByItself(paths[i].hops) ? 0 : bps;
            uint256 taken;
            if (feeOnInput) {
                taken = part * rate / Types.BPS;
                out += _follow(from, to, paths[i].hops, part - taken);
            } else {
                uint256 bought = _follow(from, to, paths[i].hops, part);
                taken = bought * rate / Types.BPS;
                out += bought - taken;
            }
            fee += taken;
        }
    }

    /// @notice Quotes a reserve sale with the same path restrictions as the router and no additional platform fee.
    /// @dev For a pinned taxed pair, price the minimum allowed net input. The router trades all actual credit
    /// and checks the exact gross debit and proceeds.
    /// @param asset The asset sold.
    /// @param quoteAsset Must be zero for native ETH.
    /// @param amount Total amount sold, including both paths when split.
    /// @param paths One or two approved paths. Only a verified market exit may use a platform hook.
    /// @return out Quote proceeds at the approved maximum tax, or the normal full-input quote when disabled.
    function quoteFees(address asset, address quoteAsset, uint256 amount, KraktSwap.Path[] calldata paths) external returns (uint256 out) {
        uint256 first = router.validateFeePaths(asset, quoteAsset, amount, paths);
        out = _follow(asset, quoteAsset, paths[0].hops, first);
        if (paths.length == 2) out += _follow(asset, quoteAsset, paths[1].hops, amount - first);
    }

    /// @notice Compares paths independently using the entire input for each and excluding the router fee.
    /// @param from The asset sold, zero for ETH.
    /// @param to The asset bought, zero for ETH.
    /// @param amountIn The amount sold.
    /// @param paths The paths to compare.
    /// @return outs Estimated output per path, or zero for each failed quote.
    function compare(address from, address to, uint256 amountIn, KraktSwap.Hop[][] calldata paths)
        external
        returns (uint256[] memory outs)
    {
        outs = new uint256[](paths.length);
        for (uint256 i; i < paths.length; ++i) {
            try this.follow(from, to, paths[i], amountIn) returns (uint256 out) {
                outs[i] = out;
            } catch {}
        }
    }

    /// @notice Quotes one path including pool and hook fees and excluding the router fee.
    /// @param from The asset sold, zero for ETH.
    /// @param to The asset bought, zero for ETH.
    /// @param hops The path.
    /// @param amountIn The amount sold.
    /// @return Estimated output in base units.
    function follow(address from, address to, KraktSwap.Hop[] calldata hops, uint256 amountIn) external returns (uint256) {
        return _follow(from, to, hops, amountIn);
    }

    /// @dev Prices a path hop by hop.
    function _follow(address from, address to, KraktSwap.Hop[] calldata hops, uint256 amount) private returns (uint256) {
        if (hops.length == 0) revert KraktSwap.InvalidRoute();
        for (uint256 i; i < hops.length; ++i) {
            _sameAsset(from, hops[i].from);
            amount = _trade(hops[i], amount);
            if (amount == 0) revert KraktSwap.PartialFill();
            from = hops[i].to;
        }
        _sameAsset(from, to);
        return amount;
    }

    /// @dev Treat ETH and its wrapped form as equivalent at hop boundaries.
    function _sameAsset(address have, address want) private view {
        address wrapped = router.wrappedNative();
        if (have != want && !(have == address(0) && want == wrapped) && !(want == address(0) && have == wrapped)) {
            revert KraktSwap.InvalidRoute();
        }
    }

    /// @dev Read pair pricing directly or simulate one exact-input swap for concentrated liquidity pools.
    function _trade(KraktSwap.Hop calldata hop, uint256 amount) private returns (uint256) {
        (KraktSwap.Kind kind, uint24 pairFee) = router.venues(hop.venue);
        if (kind == KraktSwap.Kind.V4) {
            try IPoolManager(hop.venue).unlock(abi.encode(hop, amount)) {
                revert KraktSwap.PartialFill();
            } catch (bytes memory reason) {
                return _read(reason);
            }
        }
        address pool = router.poolOf(hop);
        bool zeroForOne = hop.from < hop.to;
        if (kind == KraktSwap.Kind.V3ByFee || kind == KraktSwap.Kind.V3ByTickSpacing) {
            try IV3Pool(pool).swap(address(this), zeroForOne, amount.toInt256(), _limit(zeroForOne), abi.encode(amount)) {
                revert KraktSwap.PartialFill();
            } catch (bytes memory reason) {
                return _read(reason);
            }
        }
        if (kind == KraktSwap.Kind.PricedPair || kind == KraktSwap.Kind.PricedPairOneSort) {
            return IPairPool(pool).getAmountOut(amount, hop.from);
        }
        (uint256 reserveIn, uint256 reserveOut,) = IPairPool(pool).getReserves();
        if (reserveIn == 0 || reserveOut == 0) revert KraktSwap.PartialFill();
        if (!zeroForOne) (reserveIn, reserveOut) = (reserveOut, reserveIn);
        uint256 counted = amount * (1e6 - pairFee);
        return counted * reserveOut / (reserveIn * 1e6 + counted);
    }

    /// @notice Simulates a v4 swap inside the pool manager's unlock callback.
    /// @dev A full fill reverts with Quoted and the output. A partial fill reverts with PartialFill.
    /// @param data ABI-encoded hop and exact input in base units.
    /// @return No normal return. Reverting discards the simulated pool changes.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (KraktSwap.Hop memory hop, uint256 amount) = abi.decode(data, (KraktSwap.Hop, uint256));
        bool zeroForOne = hop.from < hop.to;
        (address currency0, address currency1) = zeroForOne ? (hop.from, hop.to) : (hop.to, hop.from);
        BalanceDelta delta = IPoolManager(msg.sender)
            .swap(
                PoolKey(Currency.wrap(currency0), Currency.wrap(currency1), hop.fee, hop.tickSpacing, IHooks(hop.hooks)),
                SwapParams(zeroForOne, -amount.toInt256(), _limit(zeroForOne)),
                ""
            );
        (int256 paid, int256 bought) = zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        if (paid != -amount.toInt256() || bought <= 0) revert KraktSwap.PartialFill();
        revert Quoted(uint256(bought));
    }

    /// @notice Reports a simulated v3 swap through revert data for any venue-specific callback selector.
    /// @dev Check the signed token deltas against the requested input before returning a quote.
    fallback() external {
        (int256 amount0, int256 amount1, bytes memory data) = abi.decode(msg.data[4:], (int256, int256, bytes));
        (int256 paid, int256 bought) = amount0 > 0 ? (amount0, amount1) : (amount1, amount0);
        if (paid != abi.decode(data, (uint256)).toInt256() || bought >= 0) revert KraktSwap.PartialFill();
        revert Quoted(uint256(-bought));
    }

    /// @dev Decode Quoted and propagate any other revert data unchanged.
    function _read(bytes memory reason) private pure returns (uint256 amountOut) {
        if (reason.length != 36 || bytes4(reason) != Quoted.selector) {
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
        assembly ("memory-safe") {
            amountOut := mload(add(reason, 36))
        }
    }

    /// @dev The price a pool may move to: as far as it goes.
    function _limit(bool zeroForOne) private pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }
}
