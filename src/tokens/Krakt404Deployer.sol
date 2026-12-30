// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLock} from "../market/KraktLock.sol";
import {Krakt404Cards} from "../nft/Krakt404Cards.sol";
import {Krakt404Token} from "./Krakt404Token.sol";
import {TokenFeatures} from "./RewardBase.sol";
import {DeployerSalt, ITokenDeployer} from "./TokenDeployers.sol";

/// @title Krakt404Deployer
/// @custom:project Krakt
/// @notice Creates a Krakt 404 token and a dedicated sealed card clone for each launch.
/// @dev A nonzero salt selects CREATE2 for the token only. The card clone embeds the token address.
contract Krakt404Deployer is ITokenDeployer {
    /// @notice Longest metadata pointer, in bytes.
    uint256 public constant MAX_CONTRACT_URI_BYTES = TokenFeatures.MAX_CONTRACT_URI_BYTES;
    /// @notice The coin every launch clones.
    address public immutable implementation;
    /// @notice The cards every launch clones.
    address public immutable cardsImplementation;

    /// @notice The metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`.
    error ContractURITooLong();

    /// @notice Deploys the two implementations.
    /// @param marketCore_ The market registry.
    /// @param factory_ The launch factory.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    /// @param lock_ The lock of creators' first buys.
    constructor(
        KraktMarket marketCore_,
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_,
        KraktLock lock_
    ) {
        implementation = address(new Krakt404Token(factory_, adapter_, poolManager_, hook_, feeLedger_, router_));
        cardsImplementation = address(new Krakt404Cards(marketCore_, lock_));
    }

    /// @notice Predicts the token address for a deterministic launch.
    /// @dev A zero salt selects ordinary clone creation in `deployToken`, outside this prediction scheme.
    /// @param caller Account calling `deployToken`, normally the launch factory.
    /// @param salt Nonzero launch salt, scoped to the caller.
    /// @param features Token feature mask.
    /// @param name Token name.
    /// @param symbol Token symbol.
    /// @param contractURI Token metadata URI.
    /// @return Predicted address of the token clone.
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
    /// @dev Decodes `data` as `(uint8 features, string contractURI, bytes32 salt)` and initializes both
    ///      the token supply and its card reference in the deployment transaction.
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
        address cards = Clones.cloneWithImmutableArgs(cardsImplementation, abi.encode(token));
        Krakt404Token(token).initialize(recipient, supply, Krakt404Cards(cards));
    }
}
