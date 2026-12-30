// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title Types
/// @custom:project Krakt
/// @notice Shared limits and market records for Krakt launches on Ink.
/// @dev Fees use basis points. Quote amounts use the quote asset's base units. USD values use 18 decimals.
library Types {
    /// @notice Release identifier shared by the contracts, read-only lenses and clients.
    uint8 internal constant PROTOCOL_RELEASE = 5;
    /// @notice Denominator for basis-point calculations. A value of 10,000 represents 100%.
    uint16 internal constant BPS = 10_000;
    /// @notice Maximum platform fee in basis points of quote volume (1%).
    uint16 internal constant MAX_PLATFORM_FEE_BPS = 100;

    /// @notice Maximum creator fee in basis points of quote volume (3%).
    uint16 internal constant MAX_PROJECT_FEE_BPS = 300;
    /// @notice Total supply of every market token, in token base units (1 billion tokens with 18 decimals). The
    /// whole supply is the market's launch liquidity.
    uint256 internal constant TOTAL_SUPPLY = 1_000_000_000 ether;
    /// @notice Base automatic fee threshold of 65 basis points of the launch cap, before the payout minimum and
    /// batch ceiling.
    uint16 internal constant JOB_THRESHOLD_BPS = 65;
    /// @notice Ceiling on a market's job threshold, as a share of the start cap, in basis points (2.50%).
    uint16 internal constant JOB_MAX_BATCH_BPS = 250;
    /// @notice Default minimum automatic payout of $5 in 18-decimal USD. Each launch fixes its equivalent in quote
    /// units.
    uint256 internal constant PAYOUT_MINIMUM_USD = 5 ether;

    /// @notice Market registration and fee data returned by `KraktMarket`.
    /// @dev The fields used by tradeInfo occupy the first three storage slots so the router can read them together.
    struct Market {
        /// @notice The market token.
        address token;
        /// @notice Launch time, in seconds since the Unix epoch.
        uint64 launchTimestamp;
        /// @notice Platform rate in basis points. The registration stores the launch rate. Market reads substitute
        /// the current rate from the adapter's Hook.
        uint16 protocolFeeBps;
        /// @notice The quote. Zero means native ETH.
        address quote;
        /// @notice Current project fee in basis points of quote volume, subject to the cap fixed at launch.
        uint16 projectFeeBps;
        /// @notice Block number of the launch.
        uint64 launchBlock;
        /// @notice The adapter that holds the market's liquidity in its Uniswap v4 pool.
        address adapter;
        /// @notice Declared launch cap in 18-decimal USD. The quote cap determines the opening price.
        uint96 startingMarketCapUsd;
        /// @notice The account that launched the market.
        address creator;
        /// @notice The market's fee module. Zero when it has none.
        address module;
        /// @notice The market's Uniswap v4 pool id.
        bytes32 marketId;
        /// @notice The market's launch type, as registered in `KraktRegistry` (see `TypeIds`).
        bytes32 typeId;
        /// @notice Quote-denominated target value of the full supply in base units, before tick rounding.
        uint256 startCap;
    }
}
