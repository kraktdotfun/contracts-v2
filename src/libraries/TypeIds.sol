// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TypeIds
/// @custom:project Krakt
/// @notice Stable keys for the launch definitions in `KraktRegistry`.
/// @dev Fee bands below describe the initial registry configuration. Read `tokenTypes` for current policy.
library TypeIds {
    /// @notice Unified token with reward features selected at launch.
    bytes32 internal constant UNIFIED = keccak256("KRAKT_TYPE_UNIFIED");
    /// @notice Community token with a project fee of up to 1%.
    bytes32 internal constant MEMECOIN = keccak256("KRAKT_TYPE_MEMECOIN");
    /// @notice Project token with a project fee of up to 3%.
    bytes32 internal constant PROJECT = keccak256("KRAKT_TYPE_PROJECT");
    /// @notice Dual launch with backed and permanent editions and a fixed allocation to NFT rewards.
    bytes32 internal constant DUAL_NFT = keccak256("KRAKT_TYPE_DUAL_NFT");
    /// @notice Token with an associated NFT collection and a project fee of up to 3%.
    bytes32 internal constant COIN_NFT = keccak256("KRAKT_TYPE_COIN_NFT");
    /// @notice Krakt 404 token with balance-linked cards and a project fee of up to 3%.
    bytes32 internal constant KRAKT_404 = keccak256("KRAKT_TYPE_404");
}
