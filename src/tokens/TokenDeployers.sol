// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {TokenFeatures} from "./RewardBase.sol";
import {KraktToken} from "./KraktToken.sol";

/// @title ITokenDeployer
/// @custom:project Krakt
/// @notice Common deployment interface for token types registered with the launch factory.
interface ITokenDeployer {
    /// @notice Creates a token and mints `supply` to `recipient`.
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param recipient Receives the minted supply.
    /// @param supply Tokens to mint, in base units (18 decimals).
    /// @param data Deployer-specific options, such as the token's features, its metadata pointer or a salt.
    /// @return token The new token.
    function deployToken(string calldata name, string calldata symbol, address recipient, uint256 supply, bytes calldata data)
        external
        returns (address token);
}

/// @title DeployerSalt
/// @custom:project Krakt
/// @notice Scopes a CREATE2 deployment salt to the account calling the token deployer.
/// @dev Distinct callers can choose the same input salt without competing for the same clone address.
library DeployerSalt {
    /// @notice The salt the clone is created with.
    /// @param caller The account calling `deployToken` (the launch factory for markets).
    /// @param salt The salt the caller chose.
    /// @return The CREATE2 salt.
    function forCaller(address caller, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(caller, salt));
    }
}

/// @title KraktTokenDeployer
/// @custom:project Krakt
/// @notice Creates immutable Krakt token clones, optionally at deterministic CREATE2 addresses.
/// @dev The salt is scoped to the caller. The encoded metadata and feature mask also affect the predicted address.
contract KraktTokenDeployer is ITokenDeployer {
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 public constant MAX_CONTRACT_URI_BYTES = TokenFeatures.MAX_CONTRACT_URI_BYTES;
    /// @notice The implementation every clone runs. It cannot be initialized or used as a token itself.
    address public immutable implementation;

    /// @notice The metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`.
    error ContractURITooLong();

    /// @notice Deploys the token implementation with the protocol addresses every clone shares.
    /// @dev No address is checked.
    /// @param factory_ The launch factory, the only address that may set a token's module.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    constructor(
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_
    ) {
        implementation = address(new KraktToken(factory_, adapter_, poolManager_, hook_, feeLedger_, router_));
    }

    /// @notice Predicts the deterministic token address for the supplied launch parameters.
    /// @dev Changing the feature mask, name, symbol or contract URI changes the clone's initialization code and
    /// therefore its address.
    /// @param caller The account that will call `deployToken`.
    /// @param salt The non-zero salt it will pass.
    /// @param features The token's feature set (see `TokenFeatures`).
    /// @param name The token name.
    /// @param symbol The token symbol.
    /// @param contractURI The token's metadata pointer.
    /// @return The predicted address.
    function predict(
        address caller,
        bytes32 salt,
        uint8 features,
        string calldata name,
        string calldata symbol,
        string calldata contractURI
    ) external view returns (address) {
        return Clones.predictDeterministicAddressWithImmutableArgs(
            implementation, abi.encode(features, name, symbol, contractURI), DeployerSalt.forCaller(caller, salt)
        );
    }

    /// @inheritdoc ITokenDeployer
    /// @dev Decodes `data` as `(uint8 features, string contractURI, bytes32 salt)`. A zero salt selects
    ///      ordinary clone creation. A nonzero salt selects CREATE2. The initial mint is atomic with deployment.
    function deployToken(string calldata name, string calldata symbol, address recipient, uint256 supply, bytes calldata data)
        external
        returns (address token)
    {
        (uint8 features, string memory contractURI, bytes32 salt) = abi.decode(data, (uint8, string, bytes32));
        if (bytes(contractURI).length > MAX_CONTRACT_URI_BYTES) revert ContractURITooLong();
        bytes memory args = abi.encode(features, name, symbol, contractURI);
        token = salt == bytes32(0)
            ? Clones.cloneWithImmutableArgs(implementation, args)
            : Clones.cloneDeterministicWithImmutableArgs(implementation, args, DeployerSalt.forCaller(msg.sender, salt));
        KraktToken(token).initialize(recipient, supply);
    }
}
