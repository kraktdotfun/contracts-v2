// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IV3Pool
/// @custom:project Krakt
/// @notice Swap interface used by the router and its quoter for Uniswap v3 and compatible pools.
interface IV3Pool {
    /// @notice Executes a pool swap and collects payment through the caller's Uniswap V3 swap callback.
    /// @param recipient Account receiving the output token.
    /// @param zeroForOne True to sell token0 for token1.
    /// @param amountSpecified Positive for exact input, negative for exact output. Amounts use token base units.
    /// @param sqrtPriceLimitX96 The price at which the swap stops, as a Q64.96 square root price.
    /// @param data Passed on to the callback.
    /// @return amount0 Signed change in the pool's token0 balance. A positive value is owed to the pool.
    /// @return amount1 Signed change in the pool's token1 balance. A positive value is owed to the pool.
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}
