// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol";

/// @title IListingNonce
/// @custom:project Krakt
/// @notice Tracks the per-token approval history used to validate standing listings.
interface IListingNonce {
    /// @notice Reads the approval nonce retained across transfers, burns and reissues.
    /// @param id ERC-721 token ID.
    /// @return Current nonce, initially zero. Granting an approval again changes the nonce even for the same operator.
    function listingNonce(uint256 id) external view returns (uint256);
}

/// @title ListingNonce
/// @custom:project Krakt
/// @notice Invalidates standing listings when the underlying token approval changes.
/// @dev A transfer or burn advances the nonce if it clears an existing approval. Reissuing an ID preserves the counter.
abstract contract ListingNonce is ERC721Upgradeable, IListingNonce {
    /// @inheritdoc IListingNonce
    mapping(uint256 id => uint256) public override listingNonce;

    /// @inheritdoc ERC721Upgradeable
    function supportsInterface(bytes4 id) public view virtual override returns (bool) {
        return id == type(IListingNonce).interfaceId || super.supportsInterface(id);
    }

    /// @dev Advance the nonce for every nonzero approval and for each revocation of an existing approval.
    function _approve(address to, uint256 id, address auth, bool emitEvent) internal override {
        // No storage write on an ordinary transfer that has no token approval to clear.
        if (to != address(0) || _getApproved(id) != address(0)) ++listingNonce[id];
        super._approve(to, id, auth, emitEvent);
    }
}
