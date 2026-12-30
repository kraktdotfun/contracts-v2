// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC165} from "@openzeppelin/contracts/interfaces/IERC165.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Metadata} from "@openzeppelin/contracts/token/ERC721/extensions/IERC721Metadata.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLock} from "../market/KraktLock.sol";
import {KraktCollection} from "./KraktCollection.sol";

/// @title IKrakt404Coin
/// @custom:project Krakt
/// @notice ERC-20 balance and unit size used to derive a wallet's sealed cards.
interface IKrakt404Coin is IERC20 {
    /// @notice Fixes the coins for one card. The coin's cards only, once.
    /// @param coins Coins for one card, in token base units.
    function setUnit(uint96 coins) external;

    /// @notice Coins for one card, in token base units. Zero until the launch has set it.
    /// @return The coins.
    function unit() external view returns (uint96);
}

/// @title INftTool
/// @custom:project Krakt
/// @notice Identifies tools registered with the token's fee module.
interface INftTool {
    /// @notice Whether an address is one of the market's tools.
    /// @param account The address.
    /// @return True for a tool.
    function isTool(address account) external view returns (bool);
}

/// @title Krakt404Cards
/// @custom:project Krakt
/// @notice Displays one nontransferable card per whole token unit, up to `MAX_SHOWN` per eligible wallet.
/// @dev The ERC-20 balance is authoritative. Transfers emit ERC-721 mint and burn events as whole units change.
/// Accounts with deployed code are excluded except for EIP-7702 delegations. The predicted creator lock box is
/// excluded even before deployment. A smart wallet may receive tokens before its code is installed, so clients
/// should query `balanceOf` rather than infer current card ownership from events alone.
contract Krakt404Cards is IERC721Metadata {
    /// @notice Most cards one wallet shows. More coins count in full for everything else.
    uint256 public constant MAX_SHOWN = 20;
    /// @dev Bits of an id that hold the card's number within its wallet. The rest is the wallet.
    uint256 private constant NUMBER_BITS = 96;
    /// @dev Where burned coins go.
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @dev The lock of creators' first buys.
    address private immutable _lock;
    /// @dev The implementation its boxes clone.
    address private immutable _lockBox;
    /// @notice The collection a card turns into when it is kept. Zero until the launch has set it.
    KraktCollection public collection;

    /// @notice Emitted with the mint event for a nontransferable ERC-5192 card.
    /// @param tokenId Wallet-specific card ID.
    event Locked(uint256 tokenId);

    /// @notice The caller lacks permission or the card collection has already been initialized.
    error NotAllowed();
    /// @notice Cards follow the coins and cannot be moved or approved on their own.
    error CardsFollowTheCoins();
    /// @notice The card number is zero or exceeds the wallet's current displayed balance.
    /// @param id Card ID encoding the wallet and card number.
    error NoSuchCard(uint256 id);

    /// @notice Fixes the market registry and the lock.
    /// @param marketCore_ The market registry.
    /// @param lock_ The lock of creators' first buys.
    constructor(KraktMarket marketCore_, KraktLock lock_) {
        marketCore = marketCore_;
        (_lock, _lockBox) = (address(lock_), lock_.implementation());
    }

    /// @notice The coin these cards belong to.
    /// @return The coin.
    function coin() public view returns (IKrakt404Coin) {
        return IKrakt404Coin(abi.decode(Clones.fetchCloneArgs(address(this)), (address)));
    }

    /// @notice Links the collection and sets the unit size once. Only a registered module tool may call.
    /// @param collection_ ERC-721 collection issued when cards are opened.
    /// @param coins Project token base units per sealed card.
    function open(KraktCollection collection_, uint96 coins) external {
        IKrakt404Coin coin_ = coin();
        address module = marketCore.market(address(coin_)).module;
        if (address(collection) != address(0) || module == address(0) || !INftTool(module).isTool(msg.sender)) revert NotAllowed();
        collection = collection_;
        coin_.setUnit(coins);
    }

    /// @notice Emits card mint and burn events when token transfers cross whole-unit boundaries.
    /// @dev Only the linked coin may call. Each side emits at most `MAX_SHOWN` ERC-721 transfer events.
    /// @param from Token sender.
    /// @param fromHad Sender's whole units before the transfer.
    /// @param fromHas Sender's whole units after the transfer.
    /// @param to Token recipient.
    /// @param toHad Recipient's whole units before the transfer.
    /// @param toHas Recipient's whole units after the transfer.
    function moved(address from, uint256 fromHad, uint256 fromHas, address to, uint256 toHad, uint256 toHas) external {
        if (msg.sender != address(coin())) revert NotAllowed();
        (fromHad, fromHas, toHad, toHas) = (_shown(fromHad), _shown(fromHas), _shown(toHad), _shown(toHas));
        // The newest card goes first, so the numbers a wallet shows are always 1 to its count.
        if (fromHad > fromHas && _isWallet(from)) {
            for (uint256 number = fromHad; number > fromHas; --number) {
                emit Transfer(from, address(0), idOf(from, number));
            }
        }
        if (toHas > toHad && _isWallet(to)) {
            for (uint256 number = toHad + 1; number <= toHas; ++number) {
                uint256 id = idOf(to, number);
                emit Transfer(address(0), to, id);
                emit Locked(id);
            }
        }
    }

    /// @notice Encodes the card ID without checking that the card exists.
    /// @param owner Wallet address occupying the high 160 bits.
    /// @param number One-based card number, expected to fit in the low 96 bits.
    /// @return Encoded card ID.
    function idOf(address owner, uint256 number) public pure returns (uint256) {
        return uint256(uint160(owner)) << NUMBER_BITS | number;
    }

    /// @notice Counts the sealed cards currently displayed for a wallet.
    /// @param owner Address whose underlying token balance is queried.
    /// @return Number of cards capped at `MAX_SHOWN`, or zero for an excluded account.
    function balanceOf(address owner) public view returns (uint256) {
        if (!_isWallet(owner)) return 0;
        IKrakt404Coin coin_ = coin();
        uint256 coins = coin_.unit();
        return coins == 0 ? 0 : _shown(coin_.balanceOf(owner) / coins);
    }

    /// @notice Decodes the wallet and verifies that it currently holds the card.
    /// @param id Encoded card ID.
    /// @return owner The wallet associated with the card.
    function ownerOf(uint256 id) public view returns (address owner) {
        // Both parts together are the whole id, so no two ids name the same card.
        owner = address(uint160(id >> NUMBER_BITS));
        uint256 number = id & (1 << NUMBER_BITS) - 1;
        if (number == 0 || number > balanceOf(owner)) revert NoSuchCard(id);
    }

    /// @notice Whether a card is bound to its wallet (ERC-5192). Every card is.
    /// @param id ERC-721 token ID of the card.
    /// @return Always true.
    function locked(uint256 id) external view returns (bool) {
        ownerOf(id);
        return true;
    }

    /// @inheritdoc IERC721Metadata
    function name() external view returns (string memory) {
        return address(collection) == address(0) ? "Krakt cards" : string.concat(collection.name(), " cards");
    }

    /// @inheritdoc IERC721Metadata
    function symbol() external view returns (string memory) {
        return address(collection) == address(0) ? "CARD" : collection.symbol();
    }

    /// @notice A sealed card shows the cover of its collection.
    /// @param id ERC-721 token ID of the card.
    /// @return The address of the collection's metadata, which has a name and a picture.
    function tokenURI(uint256 id) external view returns (string memory) {
        ownerOf(id);
        return collection.contractURI();
    }

    /// @notice Address of the metadata of the collection the cards belong to (ERC-7572).
    /// @return The address.
    function contractURI() external view returns (string memory) {
        return address(collection) == address(0) ? "" : collection.contractURI();
    }

    /// @notice Nobody can be approved for a card.
    /// @param id ERC-721 token ID of the card.
    /// @return Always zero.
    function getApproved(uint256 id) external view returns (address) {
        ownerOf(id);
        return address(0);
    }

    /// @notice Nobody can be approved for cards.
    /// @return Always false.
    function isApprovedForAll(address, address) external pure returns (bool) {
        return false;
    }

    /// @notice Always reverts. A sealed card cannot be approved independently of the coin.
    function approve(address, uint256) external pure {
        revert CardsFollowTheCoins();
    }

    /// @notice Always reverts. Sealed cards have no operators.
    function setApprovalForAll(address, bool) external pure {
        revert CardsFollowTheCoins();
    }

    /// @notice Always reverts. Sealed cards track the underlying ERC-20 balance.
    function transferFrom(address, address, uint256) external pure {
        revert CardsFollowTheCoins();
    }

    /// @notice Always reverts. A sealed card cannot be transferred as an ERC-721 token.
    function safeTransferFrom(address, address, uint256) external pure {
        revert CardsFollowTheCoins();
    }

    /// @notice Always reverts without invoking a receiver callback.
    function safeTransferFrom(address, address, uint256, bytes calldata) external pure {
        revert CardsFollowTheCoins();
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 id) external pure returns (bool) {
        // 0xb45a3c0e is ERC-5192, NFTs bound to their wallet.
        return id == type(IERC165).interfaceId || id == type(IERC721).interfaceId || id == type(IERC721Metadata).interfaceId
            || id == 0xb45a3c0e;
    }

    /// @dev The number of cards shown for a number of full units.
    function _shown(uint256 units) private pure returns (uint256) {
        return units > MAX_SHOWN ? MAX_SHOWN : units;
    }

    /// @dev Accept code-free addresses and EIP-7702 designators. Exclude zero, the burn address and the predicted lock box.
    function _isWallet(address account) private view returns (bool wallet) {
        if (account == address(0) || account == DEAD) return false;
        uint256 size = account.code.length;
        if (size == 0) return account != Clones.predictDeterministicAddress(_lockBox, bytes32(uint256(uint160(address(coin())))), _lock);
        if (size != 23) return false;
        bytes32 start;
        assembly ("memory-safe") {
            extcodecopy(account, 0, 0, 32)
            start := mload(0)
        }
        return bytes3(start) == 0xef0100;
    }
}
