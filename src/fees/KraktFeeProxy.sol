// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FeeImplementation} from "./FeeImplementation.sol";

/// @title KraktFeeProxy
/// @custom:project Krakt
/// @notice Stable address and storage for the converter or burner. The fee vault is deployed directly.
/// @dev The factory owner can upgrade immediately. A matching binding and runtime hash verify deployment
/// inputs only. Review the implementation and its storage layout independently.
contract KraktFeeProxy is ERC1967Proxy {
    /// @notice Factory whose current owner can upgrade this proxy.
    Ownable public immutable upgradeGovernor;
    /// @notice Immutable role and dependency hash required of each replacement.
    bytes32 public immutable requiredBinding;

    /// @notice The governor has no owner or the caller lacks upgrade authority.
    error UnauthorizedUpgrade();
    /// @notice The implementation is unchanged, invalid, or inconsistent with the expected hash or binding.
    error IncompatibleImplementation();

    /// @notice Installs the initial fee implementation and initializes proxy storage once.
    /// @param implementation_ Converter or burner implementation.
    /// @param governor_ Factory that supplies the upgrade authority.
    /// @param first Conversion operator for the converter, zero for the burner.
    /// @param second Reserved initializer argument, set to zero.
    constructor(address implementation_, address governor_, address first, address second)
        ERC1967Proxy(implementation_, abi.encodeCall(FeeImplementation.initializeFeeProxy, (first, second)))
    {
        upgradeGovernor = Ownable(governor_);
        if (upgradeGovernor.owner() == address(0)) revert UnauthorizedUpgrade();
        requiredBinding = FeeImplementation(implementation_).feeBinding();
        if (requiredBinding == bytes32(0)) revert IncompatibleImplementation();
    }

    /// @notice Identifies the code currently serving this proxy.
    /// @return Active implementation address.
    function feeImplementation() external view returns (address) {
        return _implementation();
    }

    /// @notice Installs new logic immediately under the factory owner's authority.
    /// @dev The call preserves proxy storage and runs no initialization code.
    /// @param next Replacement implementation with the same role and dependencies.
    /// @param expectedCodeHash Keccak-256 hash of the reviewed deployed runtime, including immutable values.
    function upgradeFeeImplementation(address next, bytes32 expectedCodeHash) external {
        if (msg.sender != upgradeGovernor.owner()) revert UnauthorizedUpgrade();
        if (
            next == _implementation() || next == address(this) || next.code.length == 0 || next.codehash != expectedCodeHash
                || FeeImplementation(next).feeBinding() != requiredBinding
        ) revert IncompatibleImplementation();
        ERC1967Utils.upgradeToAndCall(next, "");
    }
}
