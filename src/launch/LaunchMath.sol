// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @title LaunchMath
/// @custom:project Krakt
/// @notice Computes a one-sided Uniswap v4 range for the initial token supply.
/// @dev Currency ordering determines which end of the range sets the opening price.
library LaunchMath {
    /// @notice 2^192, the scale of a squared Q64.96 price.
    uint256 internal constant Q192 = 2 ** 192;
    /// @notice 2^128, the scale used for a price ratio too large for `Q192`.
    uint256 internal constant Q128 = 2 ** 128;

    /// @notice Zero amount, invalid tick spacing, unsupported price or empty opening range.
    error InvalidLaunchMath();

    /// @notice Computes the opening tick range and price for a token-only position.
    /// @dev Convert the cap per token to currency1 per currency0, then snap the floor tick to the nearest
    /// usable spacing. The position extends to the opposite tick limit on the token-only side.
    /// @param tokenIsCurrency0 Whether the market token is the pool's currency0.
    /// @param supply Tokens the launch position holds, in token base units.
    /// @param startCap Value of `supply` at the launch price, in quote base units.
    /// @param tickSpacing The pool's tick spacing.
    /// @return tickLower The position's lower tick.
    /// @return tickUpper The position's upper tick.
    /// @return sqrtPriceX96 Opening Q64.96 square root price at tickLower for currency0 or tickUpper for currency1.
    function startRange(bool tokenIsCurrency0, uint256 supply, uint256 startCap, int24 tickSpacing)
        internal
        pure
        returns (int24 tickLower, int24 tickUpper, uint160 sqrtPriceX96)
    {
        if (tickSpacing <= 0) revert InvalidLaunchMath();
        uint160 exact = tokenIsCurrency0 ? sqrtPriceFromRatio(startCap, supply) : sqrtPriceFromRatio(supply, startCap);
        if (exact < TickMath.MIN_SQRT_PRICE || exact >= TickMath.MAX_SQRT_PRICE) revert InvalidLaunchMath();

        int24 startTick = _nearestOnGrid(TickMath.getTickAtSqrtPrice(exact), tickSpacing);
        int24 lowest = TickMath.minUsableTick(tickSpacing);
        int24 highest = TickMath.maxUsableTick(tickSpacing);
        if (tokenIsCurrency0) {
            if (startTick < lowest || startTick >= highest) revert InvalidLaunchMath();
            tickLower = startTick;
            tickUpper = highest;
        } else {
            if (startTick <= lowest || startTick > highest) revert InvalidLaunchMath();
            tickLower = lowest;
            tickUpper = startTick;
        }
        sqrtPriceX96 = TickMath.getSqrtPriceAtTick(startTick);
    }

    /// @notice Converts a positive currency1-to-currency0 ratio into a Q64.96 square root price.
    /// @dev Ratios below 2^64 use Q192 scaling. Larger ratios below 2^128 use Q128 scaling and a 32-bit
    /// left shift after rounding the root down. A zero root or a ratio of at least 2^128 reverts.
    /// @param amount1 The currency1 amount.
    /// @param amount0 The currency0 amount.
    /// @return The square-root price, as Q64.96.
    function sqrtPriceFromRatio(uint256 amount1, uint256 amount0) internal pure returns (uint160) {
        if (amount0 == 0 || amount1 == 0) revert InvalidLaunchMath();
        uint256 root;
        if ((amount1 >> 64) < amount0) {
            root = Math.sqrt(FullMath.mulDiv(amount1, Q192, amount0));
        } else if ((amount1 >> 128) < amount0) {
            root = Math.sqrt(FullMath.mulDiv(amount1, Q128, amount0)) << 32;
        } else {
            revert InvalidLaunchMath();
        }
        if (root == 0) revert InvalidLaunchMath();
        return uint160(root);
    }

    /// @dev Rounds to the nearest tick multiple, breaking ties toward positive infinity. The caller checks
    /// that the result lies within the usable range.
    /// @param tick The tick, within the Uniswap v4 tick limits.
    /// @param spacing The tick spacing, greater than zero.
    /// @return The nearest multiple of `spacing`.
    function _nearestOnGrid(int24 tick, int24 spacing) private pure returns (int24) {
        int256 wide = tick;
        int256 step = spacing;

        int256 floor = (wide / step) * step;
        // Correct signed division toward negative infinity before rounding to the nearest tick.
        if (wide < 0 && floor != wide) floor -= step;
        if ((wide - floor) * 2 >= step) floor += step;

        return int24(floor);
    }
}
