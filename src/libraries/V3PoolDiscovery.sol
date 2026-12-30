// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IV3PoolFactory
/// @custom:project Krakt
/// @notice Pool lookup on the Uniswap v3 factory.
interface IV3PoolFactory {
    /// @notice Pool for a token pair and fee tier.
    /// @param tokenA One token of the pair.
    /// @param tokenB The other token of the pair.
    /// @param fee Fee tier in hundredths of a basis point.
    /// @return pool Pool address, or zero when none exists.
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @title IV3PoolState
/// @custom:project Krakt
/// @notice Reads the liquidity and price of a Uniswap v3 pool.
interface IV3PoolState {
    /// @notice In-range liquidity.
    /// @return Current active liquidity.
    function liquidity() external view returns (uint128);

    /// @notice Current price state.
    /// @return sqrtPriceX96 Square root of the price as a Q64.96 number.
    /// @return tick Current tick.
    /// @return observationIndex Index of the last oracle observation written.
    /// @return observationCardinality Number of oracle observations the pool stores.
    /// @return observationCardinalityNext Number of oracle observations the pool will store once its history grows.
    /// @return feeProtocol Protocol fee setting of the pool.
    /// @return unlocked True when the pool is available for a new call.
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );

    /// @notice Cumulative ticks at each of `secondsAgos`. Reverts when the pool's history does not reach that far
    /// back.
    /// @param secondsAgos How many seconds before the current block to read each value at.
    /// @return tickCumulatives The running sum of the pool's tick multiplied by the seconds it held, at each
    /// requested time.
    /// @return secondsPerLiquidityCumulativeX128s Seconds per unit of active liquidity in Q128 format.
    /// Krakt uses the tick observations for pricing and ignores this second series.
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @title IV3Router02Swap
/// @custom:project Krakt
/// @notice Uniswap SwapRouter02 interface for a single exact-input leg of a Krakt route.
interface IV3Router02Swap {
    /// @notice Parameters of a single-pool exact-input swap.
    struct SingleParams {
        /// @notice Token paid in.
        address tokenIn;
        /// @notice Token received.
        address tokenOut;
        /// @notice Fee tier of the pool, in hundredths of a basis point.
        uint24 fee;
        /// @notice Receiver of the output.
        address recipient;
        /// @notice Exact input, in `tokenIn` base units.
        uint256 amountIn;
        /// @notice Least output accepted, in `tokenOut` base units. The swap reverts below it.
        uint256 amountOutMinimum;
        /// @notice Price limit of the swap, as a Q64.96 square root price. Zero for no limit.
        uint160 sqrtPriceLimitX96;
    }

    /// @notice Swaps an exact input amount through a single pool.
    /// @param params Route, amounts and recipient of the swap.
    /// @return amountOut Amount of the output token received, in its base units.
    function exactInputSingle(SingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @title IWeth9
/// @custom:project Krakt
/// @notice WETH9 wrapping interface for routes between native ETH and ERC-20 pools.
interface IWeth9 {
    /// @notice Wraps the attached native ETH 1:1.
    function deposit() external payable;

    /// @notice Unwraps wrapped native ETH 1:1 and sends native ETH to the caller.
    /// @param amount Amount to unwrap, in base units.
    function withdraw(uint256 amount) external;
}

/// @title V3PoolDiscovery
/// @custom:project Krakt
/// @notice Selects a Uniswap v3 pool by active liquidity across the supported fee tiers.
/// @dev Selection uses a spot liquidity reading. Callers must separately validate execution prices.
library V3PoolDiscovery {
    /// @notice Deepest pool of the pair by in-range liquidity across the 0.01%, 0.05%, 0.3% and 1% fee tiers.
    /// @dev Returns a zero pool when the factory is unset, the pair is invalid or no tier has in-range liquidity.
    /// Equal liquidity favors the lower fee tier. A revert from the factory or a candidate pool propagates.
    /// @param factory The v3 factory. Zero disables discovery.
    /// @param tokenA One token of the pair.
    /// @param tokenB The other token of the pair.
    /// @return pool The pool, or zero.
    /// @return fee Its fee tier, in hundredths of a basis point.
    /// @return liquidity Its in-range liquidity.
    function best(address factory, address tokenA, address tokenB) internal view returns (address pool, uint24 fee, uint128 liquidity) {
        if (factory == address(0) || tokenA == tokenB || tokenA == address(0) || tokenB == address(0)) return (address(0), 0, 0);
        uint24[4] memory tiers = [uint24(100), 500, 3000, 10_000];
        for (uint256 i; i < 4; ++i) {
            address candidate = IV3PoolFactory(factory).getPool(tokenA, tokenB, tiers[i]);
            if (candidate == address(0) || candidate.code.length == 0) continue;
            uint128 liq = IV3PoolState(candidate).liquidity();
            if (liq > liquidity) {
                pool = candidate;
                fee = tiers[i];
                liquidity = liq;
            }
        }
    }

    /// @notice Reads the current square root price from `slot0`.
    /// @param pool A v3 pool.
    /// @return sqrtPriceX96 Square root of token1 per token0, in base units, scaled by 2^96.
    function sqrtPrice(address pool) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,,,,) = IV3PoolState(pool).slot0();
    }
}
