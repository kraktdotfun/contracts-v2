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
}
