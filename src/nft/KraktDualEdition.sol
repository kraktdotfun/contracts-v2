// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC165} from "@openzeppelin/contracts/interfaces/IERC165.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ListingNonce} from "./ListingNonce.sol";

/// @title IDualArt
/// @custom:project Krakt
/// @notice Resolves the metadata URI for an artwork shared by both Dual editions.
interface IDualArt {
    /// @notice The metadata link of an artwork.
    /// @param art The artwork number, starting at one.
    /// @return Metadata URI for the numbered artwork.
    function artworkURI(uint256 art) external view returns (string memory);
}

/// @title KraktDualEdition
/// @custom:project Krakt
/// @notice ERC-721 edition with a fixed redemption policy and collection-wide royalty terms.
/// @dev The controller assigns fresh token IDs across both editions. Artwork numbers can be reused after redemption.
contract KraktDualEdition is ListingNonce, IERC2981 {
    /// @notice The Dual tool that created this collection. Only it can mint and burn.
    address public controller;
    /// @notice True for the permanent collection, false for the backed one.
    bool public permanent;
    uint16 private _royaltyBps;
    address private _royaltyReceiver;
    /// @notice The number of NFTs that exist now.
    uint256 public totalSupply;
    /// @notice The artwork number of an NFT, or zero when it does not exist.
    mapping(uint256 id => uint32) public artOf;

    /// @notice A caller other than the controller calls a controller-only function.
    error OnlyController();
    /// @notice A permanent NFT cannot be retired.
    error PermanentEdition();

    /// @notice Locks the implementation. Each launch uses its own clones.
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes this edition once and assigns control to the caller.
    /// @dev The Dual controller validates a common royalty policy and initializes both clones in the same transaction.
    /// @param name_ Collection name before the edition suffix.
    /// @param symbol_ Collection symbol before the edition suffix.
    /// @param permanent_ True for the permanent edition, whose NFTs cannot be retired.
    /// @param royaltyBps_ Royalty rate in basis points of the sale price.
    /// @param royaltyReceiver_ Recipient of the royalty, or zero when disabled.
    function initialize(string calldata name_, string calldata symbol_, bool permanent_, uint16 royaltyBps_, address royaltyReceiver_)
        external
        initializer
    {
        controller = msg.sender;
        permanent = permanent_;
        _royaltyBps = royaltyBps_;
        _royaltyReceiver = royaltyReceiver_;
        __ERC721_init(string.concat(name_, permanent_ ? " - Permanent" : " - Backed"), string.concat(symbol_, permanent_ ? "-P" : "-B"));
    }

    /// @notice Quotes the ERC-2981 royalty without checking token existence or transferring funds.
    /// @dev The first argument is ignored because the policy applies to every token.
    /// @param salePrice Gross sale price in the settlement currency's base units.
    /// @return receiver Royalty recipient, or zero if royalties are disabled.
    /// @return amount Royalty in the same units as the sale price, rounded down.
    function royaltyInfo(uint256, uint256 salePrice) external view override returns (address receiver, uint256 amount) {
        return (_royaltyReceiver, Math.mulDiv(salePrice, _royaltyBps, 10_000));
    }

    /// @notice Whether the collection supports an interface, including ERC-2981 royalties.
    /// @param id The interface ID.
    /// @return True when supported.
    function supportsInterface(bytes4 id) public view override(ListingNonce, IERC165) returns (bool) {
        return id == type(IERC2981).interfaceId || super.supportsInterface(id);
    }

    /// @notice Mints an activated or upgraded NFT. Only the Dual controller can issue tokens.
    /// @dev Uses `_mint` without an ERC-721 receiver callback.
    /// @param owner Account that activated the preview or upgraded the backed token.
    /// @param id Fresh token ID allocated by the controller.
    /// @param art One-based artwork number.
    function issue(address owner, uint256 id, uint32 art) external {
        if (msg.sender != controller) revert OnlyController();
        artOf[id] = art;
        ++totalSupply;
        _mint(owner, id);
    }

    /// @notice Retires a backed NFT on redemption or upgrade. Only the controller can call this function.
    /// @param id Backed token ID to destroy.
    function retire(uint256 id) external {
        if (msg.sender != controller) revert OnlyController();
        if (permanent) revert PermanentEdition();
        _burn(id);
        delete artOf[id];
        --totalSupply;
    }

    /// @notice The metadata link of an NFT. Reverts when it does not exist.
    /// @param id The token ID.
    /// @return Metadata URI resolved from the serial's assigned artwork.
    function tokenURI(uint256 id) public view override returns (string memory) {
        _requireOwned(id);
        return IDualArt(controller).artworkURI(artOf[id]);
    }
}
