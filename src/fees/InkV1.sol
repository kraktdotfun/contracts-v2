// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IV1Ledger
/// @custom:project Krakt
/// @notice Exposes V1 fee configuration, credit balances and withdrawals of the caller's own credits.
interface IV1Ledger {
    /// @notice The wallet that V1 pays its platform fees to.
    /// @return Current V1 treasury address.
    function treasury() external view returns (address);
    /// @notice The part of V1's platform fee that V1 itself pays to inviters, in basis points.
    /// @return Direct referrer share in basis points of the V1 platform fee.
    function referralShareBps() external view returns (uint16);
    /// @notice What V1 owes one beneficiary in one asset.
    /// @param quote The asset, or zero for ETH.
    /// @param beneficiary The account owed.
    /// @return The amount in the asset's base units.
    function quoteOwed(address quote, address beneficiary) external view returns (uint256);
    /// @notice Withdraws everything V1 owes the caller in one asset.
    /// @param quote The asset, or zero for ETH.
    /// @param to Address receiving the V1 ledger withdrawal.
    /// @return The amount V1 paid.
    function claimQuote(address quote, address to) external returns (uint256);
}

/// @title InkV1
/// @custom:project Krakt
/// @notice Pins the original Ink fee source and market contracts used for V1 fee collection.
library InkV1 {
    uint256 internal constant CHAIN = 57073;
    IV1Ledger internal constant LEDGER = IV1Ledger(0x95f8227c06157cC136B573f3827e6b340EE1dD77);
    address internal constant HOOK = 0xDBB6Eae350374ab9C6b5fc65F00B8f3532CD60cC;
    address internal constant MARKET = 0xE2bcDE55174C5029B88A226743B396CA7CF92F4d;
    address internal constant ADAPTER = 0xCa5D923BEaa5396e8802a37E9607b3fa6dE54B0a;
    address internal constant MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
}
