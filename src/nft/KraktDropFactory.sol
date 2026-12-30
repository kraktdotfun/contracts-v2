// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IHookFee} from "../core/KraktMarket.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {IEntropy} from "../project/EntropyUser.sol";
import {KraktCollection} from "./KraktCollection.sol";
import {IDropFees, KraktDrop} from "./KraktDrop.sol";

/// @title KraktDropFactory
/// @custom:project Krakt
/// @notice Deploys a collection and a dedicated primary sale for each standalone NFT launch.
/// @dev Pause and pack settings apply to new launches. Existing sales read the hook rate on delivery
///      and the current treasury address when proceeds are withdrawn.
contract KraktDropFactory is Ownable2Step, IDropFees {
    /// @notice Source of the platform fee rate for primary sales.
    IHookFee public immutable hook;
    /// @dev Implementation of the collections.
    address private immutable _collection;
    /// @dev Implementation of the sales.
    address private immutable _drop;
    /// @inheritdoc IDropFees
    KraktFeeVault public immutable feeVault;
    /// @inheritdoc IDropFees
    address public treasury;
    /// @notice Whether new launches are paused.
    bool public paused = true;
    /// @notice Whether a sale may offer packs of several random NFTs. Off until the owner turns it on.
    bool public packsAllowed;
    /// @notice Whether an address is a sale this factory launched.
    mapping(address drop => bool) public isDrop;

    /// @notice A collection and its sale were launched.
    /// @param creator The account that launched it.
    /// @param drop The sale.
    /// @param collection ERC-721 contract issued for this drop.
    event DropLaunched(address indexed creator, address indexed drop, address indexed collection);
    /// @notice The owner changed the settings for future launches.
    /// @param paused Whether new launches are paused.
    /// @param packsAllowed Whether packs are allowed.
    event SettingsChanged(bool paused, bool packsAllowed);
    /// @notice Krakt's part goes to another address from now on.
    /// @param treasury The new address.
    event TreasuryChanged(address indexed treasury);

    /// @notice A setting is out of range.
    error InvalidValue();
    /// @notice New launches are paused.
    error LaunchesPaused();
    /// @notice Packs are not allowed.
    error PacksNotAllowed();

    /// @notice Deploys the shared implementations.
    /// @param owner_ The owner.
    /// @param feeVault_ The fee vault, which receives and divides Krakt's part.
    /// @param hook_ The hook, which holds the rate of Krakt's fee.
    /// @param entropy_ The Pyth Entropy v2 contract, or zero.
    constructor(address owner_, KraktFeeVault feeVault_, IHookFee hook_, IEntropy entropy_) Ownable(owner_) {
        if (address(feeVault_).code.length == 0 || address(hook_) == address(0)) revert InvalidValue();
        feeVault = feeVault_;
        treasury = address(feeVault_);
        hook = hook_;
        _collection = address(new KraktCollection());
        _drop = address(new KraktDrop(this, entropy_));
    }

    /// @notice Launches a collection and its sale.
    /// @param settings The collection.
    /// @param sale The rules of the sale.
    /// @return drop The sale.
    /// @return collection The collection.
    function launch(KraktCollection.Settings calldata settings, KraktDrop.Sale calldata sale)
        external
        returns (KraktDrop drop, KraktCollection collection)
    {
        if (paused) revert LaunchesPaused();
        if (sale.packSize > 1 && !packsAllowed) revert PacksNotAllowed();
        drop = KraktDrop(Clones.clone(_drop));
        collection = KraktCollection(Clones.clone(_collection));
        isDrop[address(drop)] = true;
        drop.initialize(collection, settings, sale);
        emit DropLaunched(msg.sender, address(drop), address(collection));
    }

    /// @notice Changes the settings for future launches. The owner only.
    /// @param paused_ Whether new launches are paused.
    /// @param packsAllowed_ Whether packs are allowed.
    function setSettings(bool paused_, bool packsAllowed_) external onlyOwner {
        (paused, packsAllowed) = (paused_, packsAllowed_);
        emit SettingsChanged(paused_, packsAllowed_);
    }

    /// @inheritdoc IDropFees
    function platformFeeBps() external view returns (uint16) {
        return hook.platformFeeBps();
    }

    /// @notice Sets the platform fee destination for future withdrawals from all drops. Only the owner may call.
    /// @dev A destination other than the fee vault receives the entire platform fee directly.
    /// @param treasury_ Nonzero recipient address. Set to `feeVault` to resume vault distribution.
    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert InvalidValue();
        treasury = treasury_;
        emit TreasuryChanged(treasury_);
    }
}
