// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title PriceReference
/// @custom:project Krakt
/// @notice Converts a token amount at a Uniswap square root price.
/// @dev The estimate excludes fees, liquidity limits and price impact.
library PriceReference {
    /// @notice Quotes a spot conversion in either direction using the pool's currency ordering.
    /// @dev The final division rounds down. Above a 128-bit square root price, the squared ratio is first
    /// truncated to 128 fractional bits. For currency1 input this truncated ratio is the denominator.
    /// Reverts on a zero price when the input is currency1, and when the result does not fit in 256 bits.
    /// @param sqrtPriceX96 Square root of the price (currency1 per currency0, in base units) as a Q64.96 number.
    /// @param amountIn Amount of the input currency, in its base units.
    /// @param zeroForOne True when the input is currency0.
    /// @return amountOut Amount of the other currency at that price, in its base units.
    function quote(uint160 sqrtPriceX96, uint256 amountIn, bool zeroForOne) internal pure returns (uint256 amountOut) {
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * sqrtPriceX96;
            amountOut = zeroForOne
                ? FullMath.mulDiv(ratioX192, amountIn, uint256(1) << 192)
                : FullMath.mulDiv(uint256(1) << 192, amountIn, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, uint256(1) << 64);
            amountOut = zeroForOne
                ? FullMath.mulDiv(ratioX128, amountIn, uint256(1) << 128)
                : FullMath.mulDiv(uint256(1) << 128, amountIn, ratioX128);
        }
    }
}
