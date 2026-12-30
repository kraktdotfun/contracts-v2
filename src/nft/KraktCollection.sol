// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC165} from "@openzeppelin/contracts/interfaces/IERC165.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {IERC4906} from "@openzeppelin/contracts/interfaces/IERC4906.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {ListingNonce} from "./ListingNonce.sol";

/// @title KraktCollection
/// @custom:project Krakt
/// @notice ERC-721 collection for standalone drops and coin-backed launches, with fixed tiers and royalty terms.
/// @dev The minter draws IDs from a pool spanning 1 through `maxSupply`. Retired IDs can reenter that pool.
/// A hidden collection commits to the revealed base URI and salt at launch. Anyone with the preimage may reveal
/// once the deadline is reached. Immutable URIs do not guarantee immutable content on mutable storage.
contract KraktCollection is ListingNonce, IERC2981, IERC4906 {
    using Strings for uint256;

    /// @notice Largest number of NFTs in a collection.
    uint256 public constant MAX_SUPPLY = 100_000;
    /// @notice Most rarity levels.
    uint256 public constant MAX_TIERS = 8;
    /// @notice Highest weight of a rarity level.
    uint256 public constant MAX_WEIGHT = 1_000;
    /// @notice Highest royalty, in basis points of a resale.
    uint256 public constant MAX_ROYALTY_BPS = 1_000;

    /// @notice Collection parameters fixed during clone initialization.
    struct Settings {
        /// @notice Name of the collection.
        string name;
        /// @notice Short name of the collection.
        string symbol;
        /// @notice Address of the folder holding one metadata file per id, ending in a slash. The file of id 7 is `7.json`.
        string baseURI;
        /// @notice Address of the metadata of the collection itself (ERC-7572).
        string contractURI;
        /// @notice Number of NFTs.
        uint32 supply;
        /// @notice Royalty on resales, in basis points. Marketplaces decide whether they pay it.
        uint16 royaltyBps;
        /// @notice Who receives the royalty.
        address royaltyReceiver;
        /// @notice Last id of each rarity level, rising, the last one equal to `supply`. Empty for no levels.
        uint32[] tierEnds;
        /// @notice Weight of each level when rewards are shared, from 1 to `MAX_WEIGHT`.
        uint16[] tierWeights;
        /// @notice Commitment from `artHashOf`, or zero for visible artwork. Hidden art uses a cover URI and no tiers.
        bytes32 artHash;
        /// @notice When hidden art can be opened, in Unix seconds. Zero when the art is shown from the start.
        uint64 revealAt;
    }

    /// @notice The contract that hands NFTs out and may take them back.
    address public minter;
    /// @notice Number of NFTs in the collection.
    uint32 public maxSupply;
    /// @notice Number of NFTs in the pool, which can be drawn.
    uint32 public available;
    /// @dev Royalty, in basis points.
    uint16 private _royaltyBps;
    /// @dev Receiver of the royalty.
    address private _royaltyReceiver;
    /// @notice When hidden art can be opened. Zero when the art was shown from the start.
    uint64 public revealAt;
    /// @notice Fingerprint of the hidden art. Zero when the art is shown, from the start or since it was opened.
    bytes32 public artHash;
    /// @notice Address of the metadata of the collection itself (ERC-7572).
    string public contractURI;
    /// @dev Folder of the metadata files.
    string private _base;
    /// @dev Last id of each rarity level.
    uint32[] private _tierEnds;
    /// @dev Weight of each rarity level.
    uint16[] private _tierWeights;
    /// @dev The id at each pool position. Zero means the position still has its first id, position plus one.
    mapping(uint256 position => uint256 id) private _pool;
    /// @dev NFTs taken back that are not in the pool yet.
    uint256[] private _waiting;

    /// @notice The hidden art was opened.
    /// @param baseURI Folder of the real metadata files.
    event ArtRevealed(string baseURI);

    /// @notice The settings are not valid.
    error InvalidCollection();
    /// @notice A caller other than the minter calls a minter-only function.
    error NotMinter();
    /// @notice The draw pool is empty. Returned IDs may still be waiting for release.
    error NoneLeft();
    /// @notice The art is not hidden, or its date has not come.
    error NotRevealable();
    /// @notice This is not the art the collection was launched with.
    error WrongArt();

    /// @notice Restricts this operation to the collection's designated minter.
    modifier onlyMinter() {
        if (msg.sender != minter) revert NotMinter();
        _;
    }

    /// @notice Locks the implementation.
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the collection once and permanently assigns the caller as minter.
    /// @param s Metadata, supply, rarity, royalty and reveal configuration.
    function initialize(Settings calldata s) external initializer {
        uint256 tiers = s.tierEnds.length;
        if (
            s.supply == 0 || s.supply > MAX_SUPPLY || s.royaltyBps > MAX_ROYALTY_BPS || (s.royaltyBps != 0 && s.royaltyReceiver == address(0))
                || bytes(s.name).length == 0 || bytes(s.symbol).length == 0 || bytes(s.baseURI).length == 0 || tiers > MAX_TIERS
                || tiers != s.tierWeights.length || (tiers != 0 && s.tierEnds[tiers - 1] != s.supply)
                || (s.artHash == 0 ? s.revealAt != 0 : s.revealAt <= block.timestamp || tiers != 0)
        ) revert InvalidCollection();
        uint256 last;
        for (uint256 i; i < tiers; ++i) {
            if (s.tierEnds[i] <= last || s.tierWeights[i] == 0 || s.tierWeights[i] > MAX_WEIGHT) revert InvalidCollection();
            last = s.tierEnds[i];
        }
        __ERC721_init(s.name, s.symbol);
        (minter, maxSupply, available) = (msg.sender, s.supply, s.supply);
        (_royaltyBps, _royaltyReceiver) = (s.royaltyBps, s.royaltyReceiver);
        (contractURI, _base) = (s.contractURI, s.baseURI);
        (_tierEnds, _tierWeights) = (s.tierEnds, s.tierWeights);
        (artHash, revealAt) = (s.artHash, s.revealAt);
    }

    /// @notice Replaces the cover URI once, at or after `revealAt`. Anyone with the committed values may call.
    /// @param baseURI Committed metadata directory, including the trailing slash.
    /// @param salt Salt used to calculate the original artwork commitment.
    function reveal(string calldata baseURI, bytes32 salt) external {
        bytes32 hash = artHash;
        if (hash == 0 || block.timestamp < revealAt) revert NotRevealable();
        if (artHashOf(baseURI, salt) != hash) revert WrongArt();
        artHash = 0;
        _base = baseURI;
        emit ArtRevealed(baseURI);
        emit BatchMetadataUpdate(1, maxSupply);
    }

    /// @notice Computes the launch commitment for a future metadata reveal.
    /// @param baseURI Metadata directory to reveal, including the trailing slash.
    /// @param salt Secret value supplied at reveal time.
    /// @return Keccak-256 hash of the ABI-encoded base URI and salt.
    function artHashOf(string calldata baseURI, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(baseURI, salt));
    }

    /// @notice Gives `to` the NFT at pool position `pick % available`. The minter only.
    /// @dev The receiving account is not called, so a delivery cannot fail on its code.
    /// @param to Account receiving the newly drawn token.
    /// @param pick A random number, or zero for a fixed order.
    /// @return id The NFT.
    function draw(address to, uint256 pick) external onlyMinter returns (uint256 id) {
        uint256 left = available;
        if (left == 0) revert NoneLeft();
        uint256 position = pick % left;
        id = _at(position);
        if (position != left - 1) _pool[position] = _at(left - 1);
        available = uint32(left - 1);
        _mint(to, id);
    }

    /// @notice Burns an NFT and returns its ID to the draw pool or the pending release list.
    /// @dev The minter is responsible for checking redemption authority.
    /// @param id Token ID to retire.
    /// @param wait True to defer reuse until `release` so outstanding orders retain their original draw pool.
    function takeBack(uint256 id, bool wait) external onlyMinter {
        _burn(id);
        if (wait) _waiting.push(id);
        else _pool[available++] = id;
    }

    /// @notice Puts NFTs that were taken back into the pool. The minter only.
    /// @param most Most NFTs to put back in this call.
    function release(uint256 most) external onlyMinter {
        uint256 count = _waiting.length;
        if (count == 0) return;
        if (count > most) count = most;
        uint256 left = available;
        for (uint256 i; i < count; ++i) {
            _pool[left + i] = _waiting[_waiting.length - 1];
            _waiting.pop();
        }
        available = uint32(left + count);
    }

    /// @notice The rarity level of an NFT, from 0. Always 0 without levels.
    /// @param id Token ID whose tier is requested.
    /// @return The level.
    function tierOf(uint256 id) public view returns (uint256) {
        uint256 tiers = _tierEnds.length;
        for (uint256 i; i < tiers; ++i) {
            if (id <= _tierEnds[i]) return i;
        }
        return 0;
    }

    /// @notice The weight of an NFT when rewards are shared. Always 1 without levels.
    /// @param id Token ID whose reward weight is requested.
    /// @return The weight.
    function weightOf(uint256 id) external view returns (uint256) {
        return _tierEnds.length == 0 ? 1 : _tierWeights[tierOf(id)];
    }

    /// @notice The rarity levels.
    /// @return ends Last id of each level.
    /// @return weights Weight of each level.
    function tiersOf() external view returns (uint32[] memory ends, uint16[] memory weights) {
        return (_tierEnds, _tierWeights);
    }

    /// @notice Counts outstanding tokens, excluding all returned IDs.
    /// @return Number of currently minted NFTs.
    function totalSupply() external view returns (uint256) {
        return maxSupply - available - _waiting.length;
    }

    /// @notice Resolves an in-range token ID even if it has yet to be drawn.
    /// @param id Token ID between 1 and `maxSupply`.
    /// @return Metadata URI using the cover directory until reveal.
    function tokenURI(uint256 id) public view override returns (string memory) {
        if (id == 0 || id > maxSupply) revert ERC721NonexistentToken(id);
        return string.concat(_base, id.toString(), ".json");
    }

    /// @inheritdoc IERC2981
    function royaltyInfo(uint256, uint256 salePrice) external view returns (address receiver, uint256 amount) {
        return (_royaltyReceiver, salePrice * _royaltyBps / 10_000);
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 id) public view override(ListingNonce, IERC165) returns (bool) {
        // 0x49064906 is ERC-4906, which tells marketplaces to read the metadata again.
        return id == type(IERC2981).interfaceId || id == 0x49064906 || super.supportsInterface(id);
    }

    /// @dev The id at a pool position.
    function _at(uint256 position) private view returns (uint256 id) {
        id = _pool[position];
        if (id == 0) id = position + 1;
    }
}
