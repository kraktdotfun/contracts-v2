// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title FeeImplementation
/// @custom:project Krakt
/// @notice Defines the initialization and binding checks shared by converter and burner implementations.
/// @dev Read the binding on the implementation itself. A replacement must preserve the proxy's storage layout.
abstract contract FeeImplementation {
    address private immutable _self = address(this);
    bytes32 private immutable _binding;

    /// @notice The binding was read through a proxy or the initializer ran outside construction.
    error InvalidFeeContext();

    /// @notice Records the implementation's role and immutable dependencies.
    /// @param binding Hash of the versioned storage family and dependency addresses.
    constructor(bytes32 binding) {
        _binding = binding;
    }

    /// @notice Identifies this logic's role, storage family and immutable dependencies.
    /// @return Binding expected by the corresponding fee proxy.
    function feeBinding() external view returns (bytes32) {
        if (address(this) != _self) revert InvalidFeeContext();
        return _binding;
    }

    /// @notice Restricts delegate initialization to a contract with no deployed runtime code.
    modifier constructingProxy() {
        if (address(this).code.length != 0) revert InvalidFeeContext();
        _;
    }

    /// @notice Initializes proxy storage during construction. Upgrades leave storage in place.
    /// @param first Initial conversion operator for the converter. Unused by the burner.
    /// @param second Reserved address, currently unused by both implementations.
    function initializeFeeProxy(address first, address second) external virtual;
}
