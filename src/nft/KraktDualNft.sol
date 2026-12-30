// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {EntropyUser, IEntropy} from "../project/EntropyUser.sol";
import {RewardStream} from "../project/RewardStream.sol";
import {OrderQueue} from "./OrderQueue.sol";
import {KraktDualEdition} from "./KraktDualEdition.sol";

/// @title IDualFunding
/// @custom:project Krakt
/// @notice Project module fields required to verify the NFT fee allocation.
interface IDualFunding {
    /// @notice The part of each trade that always goes to the NFTs, in basis points.
    /// @return The rate.
    function nftFeeBps() external view returns (uint16);
    /// @notice One of the module's fee tools.
    /// @param index The position of the tool. The NFT tool is at 2.
    /// @return The tool's address.
    function tools(uint256 index) external view returns (address);
}

/// @title KraktDualNft
/// @custom:project Krakt
/// @notice Controls preview orders, backed and permanent editions, and their shared reward weights.
/// @dev Only activated tokens earn rewards. Returning a preview or redeeming a backed token frees its artwork.
/// Preview IDs and token IDs advance independently. Neither ID is reused.
contract KraktDualNft is RewardStream, OrderQueue, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice How long the owner of a revealed preview can choose what to do with it.
    uint256 public constant DECISION_TIME = 72 hours;
    /// @notice The part of the coins burned when a preview is returned or a backed NFT is redeemed, in basis points.
    uint256 public constant RETURN_FEE_BPS = 200;
    /// @notice The reward weight of a backed NFT outside rarity mode, in half units.
    uint256 public constant BACKED_WEIGHT = 2;
    /// @notice The reward weight of a permanent NFT in commitment mode, in half units.
    uint256 public constant PERMANENT_WEIGHT = 3;
    /// @notice Reward mode in which every NFT earns the same.
    uint8 public constant EQUAL = 0;
    /// @notice Reward mode in which the artwork's tier decides what an NFT earns.
    uint8 public constant RARITY = 1;
    /// @notice Reward mode in which permanent NFTs earn more than backed ones.
    uint8 public constant COMMITMENT = 2;
    /// @notice The most rarity tiers a launch can have.
    uint8 public constant MAX_TIERS = 8;
    /// @notice The largest weight of a rarity tier, in half units.
    uint8 public constant MAX_WEIGHT = 10;
    /// @dev The high bit records edition independently of reward weight. Both editions can have equal weights.
    uint8 private constant PERMANENT_FLAG = 0x80;
    /// @notice The highest resale royalty, in basis points.
    uint16 public constant MAX_ROYALTY_BPS = 1_000;
    /// @notice The most artworks a launch can have.
    uint256 public constant MAX_SUPPLY = 100_000;
    uint256 private constant SYNC_GAS = 130_000;

    /// @notice ABI-encoded settings supplied by the project module at launch.
    struct Settings {
        /// @notice Collection name before the edition suffix.
        string name;
        /// @notice Collection symbol before the edition suffix.
        string symbol;
        /// @notice IPFS metadata directory with a trailing slash.
        string baseURI;
        /// @notice Number of distinct artworks shared across both editions, up to `MAX_SUPPLY`.
        uint32 supply;
        /// @notice Project token units reserved per preview. Must be a positive multiple of 50 for the exact 2% burn.
        uint128 coinsPerNft;
        /// @notice Fixed NFT reward rate in basis points of trade volume, funded by the project fee.
        uint16 nftFeeBps;
        /// @notice Weighting policy fixed at launch. Choose `EQUAL`, `RARITY` or `COMMITMENT`.
        uint8 rewardMode;
        /// @notice Increasing inclusive artwork boundaries ending at `supply`. Empty outside rarity mode.
        uint32[] tierEnds;
        /// @notice Increasing tier weights in half units, starting at `BACKED_WEIGHT`. Empty outside rarity mode.
        uint16[] tierWeights;
        /// @notice ERC-2981 royalty rate for both editions, in basis points of the sale price.
        uint16 royaltyBps;
        /// @notice Royalty recipient. Must be zero exactly when `royaltyBps` is zero.
        address royaltyReceiver;
    }

    /// @notice Nontransferable right to activate a revealed artwork or return its backing.
    struct Preview {
        /// @notice Buyer entitled to activate the preview or receive the returned tokens.
        address owner;
        /// @notice Unix timestamp in seconds from which anyone may return the preview for the buyer.
        uint48 expiresAt;
        /// @notice One-based artwork number reserved by this preview.
        uint32 art;
    }

    address private immutable _editionImplementation;
    /// @notice The collection whose NFTs can be redeemed for coins.
    KraktDualEdition public backed;
    /// @notice Permanent edition. Activation burns all backing tokens.
    KraktDualEdition public permanent;
    /// @notice The IPFS folder of the metadata. It ends with a slash.
    string public baseURI;
    /// @notice The coins behind one NFT, in base units.
    uint128 public coinsPerNft;
    /// @notice The number of artworks in this launch.
    uint32 public maxSupply;
    /// @notice The artworks free to be drawn, including those already promised to open orders.
    uint32 public available;
    /// @notice The revealed previews that still wait for a choice.
    uint32 public previewCount;
    /// @notice The part of each trade that always goes to the NFTs, in basis points.
    uint16 public nftFeeBps;
    /// @notice Reward policy selected at launch from `EQUAL`, `RARITY` and `COMMITMENT`.
    uint8 public rewardMode;
    /// @notice The resale royalty of both collections, in basis points.
    uint16 public royaltyBps;
    /// @notice The receiver of resale royalties, or zero for none.
    address public royaltyReceiver;
    // Cumulative inclusive artwork boundaries and increasing weights, fixed before the first draw.
    uint32[] private _tierEnds;
    uint16[] private _tierWeights;
    /// @notice The number of the newest preview.
    uint256 public lastPreview;
    /// @notice The newest token ID. Both collections share one count.
    uint256 public lastId;
    /// @notice The reward weight of all active NFTs together, in half units.
    uint256 public totalWeight;
    /// @notice The owner, deadline and artwork of a revealed preview.
    mapping(uint256 previewId => Preview) public previews;
    mapping(uint256 id => uint8) private _editionAndWeight;
    mapping(uint256 id => uint256) private _entry;
    /// @notice Rewards of retired NFTs that wait for their former owner, in quote token base units.
    mapping(address owner => uint256) public credit;

    // Sparse Fisher-Yates pool. An untouched slot at position i represents artwork i + 1.
    mapping(uint256 slot => uint32 art) private _pool;
    uint32[] private _deferred;

    /// @notice The launch settings are incomplete or outside their limits.
    error InvalidSettings();
    /// @notice The reward mode, tiers or weights are not valid.
    error InvalidRewardPolicy();
    /// @notice The royalty is too high, or only one of its rate and receiver is set.
    error InvalidRoyalty();
    /// @notice The market's fee no longer guarantees the NFT part, so no order is accepted.
    error FundingNotFixed();
    /// @notice The caller does not own the preview or the NFT.
    error NotOwner();
    /// @notice The activation deadline has passed. The preview can still be returned.
    error PreviewExpired();
    /// @notice There is no artwork with this number.
    error InvalidArtwork();
    /// @notice The receiver is zero or this contract.
    error InvalidRecipient();

    /// @notice The reward policy was fixed at launch.
    /// @param mode `EQUAL`, `RARITY` or `COMMITMENT`.
    /// @param tierEnds The last artwork number of each tier. Empty outside rarity mode.
    /// @param tierWeights The weight of each tier, in half units.
    event RewardModeSet(uint8 mode, uint32[] tierEnds, uint16[] tierWeights);
    /// @notice The resale royalty was fixed at launch.
    /// @param royaltyBps The royalty in basis points.
    /// @param royaltyReceiver The receiver, or zero for none.
    event RoyaltySet(uint16 royaltyBps, address indexed royaltyReceiver);
    /// @notice Both collections were created.
    /// @param backed The redeemable collection.
    /// @param permanent The permanent collection.
    event EditionsCreated(address indexed backed, address indexed permanent);
    /// @notice A buyer reserved previews pending an Entropy response.
    /// @param request The randomness request.
    /// @param buyer Account that reserved backing coins for the previews.
    /// @param count The number of previews.
    event Ordered(bytes32 indexed request, address indexed buyer, uint256 count);
    /// @notice A preview was revealed.
    /// @param request The randomness request.
    /// @param previewId Identifier assigned to the reserved artwork preview.
    /// @param owner Its owner.
    /// @param art The artwork number.
    /// @param expiresAt The end of the time to choose.
    event PreviewReady(bytes32 indexed request, uint256 indexed previewId, address indexed owner, uint32 art, uint48 expiresAt);
    /// @notice A preview was returned for its coins.
    /// @param previewId Identifier assigned to the reserved artwork preview.
    /// @param owner The owner, who received the coins.
    /// @param coins The coins paid, after the return fee.
    event Returned(uint256 indexed previewId, address indexed owner, uint256 coins);
    /// @notice A preview became an NFT.
    /// @param previewId Identifier assigned to the reserved artwork preview.
    /// @param id The new token ID.
    /// @param owner Its owner.
    /// @param art The artwork number.
    /// @param permanent True when activation burned all backing tokens.
    event Activated(uint256 indexed previewId, uint256 indexed id, address indexed owner, uint32 art, bool permanent);
    /// @notice A backed NFT was exchanged for a permanent one with the same artwork.
    /// @param oldId The destroyed token ID.
    /// @param newId The new token ID.
    /// @param owner Its owner.
    /// @param art The artwork number.
    event Upgraded(uint256 indexed oldId, uint256 indexed newId, address indexed owner, uint32 art);
    /// @notice A backed NFT was destroyed for its coins.
    /// @param id The destroyed token ID.
    /// @param owner Its last owner, who received the coins.
    /// @param coins The coins paid, after the return fee.
    event Redeemed(uint256 indexed id, address indexed owner, uint256 coins);
    /// @notice The open rewards of a retired NFT were set aside for its last owner.
    /// @param id The retired token ID.
    /// @param owner The account credited.
    /// @param amount The credit in quote token base units.
    event RewardCredited(uint256 indexed id, address indexed owner, uint256 amount);
    /// @notice Rewards were paid out.
    /// @param id The token ID, or zero for credit of retired NFTs.
    /// @param owner The account that claimed.
    /// @param to Recipient of the withdrawn quote rewards.
    /// @param amount The amount in quote token base units.
    event RewardPaid(uint256 indexed id, address indexed owner, address indexed to, uint256 amount);

    /// @notice Creates the shared implementation. Each launch uses its own clone.
    /// @param marketCore_ The registry of all Krakt markets.
    /// @param entropy_ The source of randomness, or zero where there is none.
    constructor(KraktMarket marketCore_, IEntropy entropy_) RewardStream(marketCore_) EntropyUser(entropy_) {
        _editionImplementation = address(new KraktDualEdition());
    }

    /// @notice Sets the backing and reward policy and creates both edition clones once.
    /// @dev The project module initializes its controller in the same transaction as deployment.
    /// @param data ABI-encoded `Settings` for both editions.
    function initialize(bytes calldata data) external onlyModule {
        if (_initialized) revert AlreadyInitialized();
        if (address(entropy) == address(0)) revert NoEntropy();
        _initialized = true;
        Settings memory s = abi.decode(data, (Settings));
        bytes memory uri = bytes(s.baseURI);
        // Fixed 2% must be exactly representable in base units. Art is public up front.
        if (
            s.nftFeeBps == 0 || s.supply == 0 || s.supply > MAX_SUPPLY || s.coinsPerNft == 0 || s.coinsPerNft % 50 != 0
                || uint256(s.coinsPerNft) * s.supply > Types.TOTAL_SUPPLY || bytes(s.name).length == 0 || bytes(s.symbol).length == 0
                || uri.length < 9 || bytes7(uri) != bytes7("ipfs://") || uri[uri.length - 1] != bytes1("/") || token() == address(0)
                || token() == quote()
        ) revert InvalidSettings();

        (coinsPerNft, maxSupply, available, baseURI) = (s.coinsPerNft, s.supply, s.supply, s.baseURI);
        if (s.royaltyBps > MAX_ROYALTY_BPS || (s.royaltyBps == 0) != (s.royaltyReceiver == address(0))) {
            revert InvalidRoyalty();
        }
        royaltyBps = s.royaltyBps;
        royaltyReceiver = s.royaltyReceiver;
        emit RoyaltySet(s.royaltyBps, s.royaltyReceiver);
        nftFeeBps = s.nftFeeBps;
        _setRewardPolicy(s);
        _leaveRewards(marketCore, token());
        _leaveRewards(marketCore, quote());
        backed = KraktDualEdition(Clones.clone(_editionImplementation));
        permanent = KraktDualEdition(Clones.clone(_editionImplementation));
        backed.initialize(s.name, s.symbol, false, s.royaltyBps, s.royaltyReceiver);
        permanent.initialize(s.name, s.symbol, true, s.royaltyBps, s.royaltyReceiver);
        emit EditionsCreated(address(backed), address(permanent));
    }

    /// @dev No post-launch setters. Both editions share the same artwork table in rarity mode.
    function _setRewardPolicy(Settings memory s) private {
        uint256 count = s.tierEnds.length;
        if (s.rewardMode > COMMITMENT || count != s.tierWeights.length) revert InvalidRewardPolicy();
        if (s.rewardMode == RARITY) {
            if (count < 2 || count > MAX_TIERS || s.tierEnds[count - 1] != s.supply || s.tierWeights[0] != BACKED_WEIGHT) {
                revert InvalidRewardPolicy();
            }
            uint32 last;
            uint16 previous;
            for (uint256 i; i < count; ++i) {
                uint16 shares = s.tierWeights[i];
                if (s.tierEnds[i] <= last || shares <= previous || shares > MAX_WEIGHT) revert InvalidRewardPolicy();
                last = s.tierEnds[i];
                previous = shares;
            }
            _tierEnds = s.tierEnds;
            _tierWeights = s.tierWeights;
        } else if (count != 0) {
            revert InvalidRewardPolicy();
        }
        rewardMode = s.rewardMode;
        emit RewardModeSet(s.rewardMode, s.tierEnds, s.tierWeights);
    }

    /// @notice Reads the rarity table. Both arrays are empty in the other reward modes.
    /// @return tierEnds Inclusive last artwork number for each tier.
    /// @return tierWeights Corresponding reward weights in half units.
    function tiers() external view returns (uint32[] memory tierEnds, uint16[] memory tierWeights) {
        return (_tierEnds, _tierWeights);
    }

    /// @notice Compares the reward weights of both editions for a given artwork.
    /// @param art One-based artwork number, independent of preview and token IDs.
    /// @return tier One-based rarity tier, or zero outside rarity mode.
    /// @return backedWeight Backed edition reward weight in half units.
    /// @return permanentWeight Permanent edition reward weight in half units.
    function artworkRewards(uint256 art) public view returns (uint8 tier, uint8 backedWeight, uint8 permanentWeight) {
        if (art == 0 || art > maxSupply) revert InvalidArtwork();
        uint8 mode = rewardMode;
        if (mode == RARITY) {
            uint256 count = _tierEnds.length;
            for (uint256 i; i < count; ++i) {
                if (art <= _tierEnds[i]) {
                    uint8 shares = uint8(_tierWeights[i]);
                    return (uint8(i + 1), shares, shares);
                }
            }
            revert InvalidRewardPolicy();
        }
        return (0, uint8(BACKED_WEIGHT), uint8(mode == COMMITMENT ? PERMANENT_WEIGHT : BACKED_WEIGHT));
    }

    /// @notice Reads the active reward weight of a token in either collection.
    /// @param id Controller-assigned token ID.
    /// @return Weight in half units, or zero for an absent or retired token.
    function weight(uint256 id) public view returns (uint8) {
        return _editionAndWeight[id] & ~PERMANENT_FLAG;
    }

    /// @notice Checks whether a token belongs to the permanent edition.
    /// @param id Controller-assigned token ID.
    /// @return True for an active permanent token. Use `weight` to distinguish backed tokens from absent ones.
    function isPermanent(uint256 id) public view returns (bool) {
        return _editionAndWeight[id] & PERMANENT_FLAG != 0;
    }

    /// @notice Verify the fixed rate and destination independently of the creator's other permissions.
    /// @return True when the registered module routes the configured NFT rate to this controller and the project fee covers it.
    function fundingFixed() public view returns (bool) {
        IDualFunding project = IDualFunding(module());
        Types.Market memory m = marketCore.market(token());
        return m.module == address(project) && project.tools(2) == address(this) && project.nftFeeBps() == nftFeeBps && nftFeeBps > 0
            && m.projectFeeBps >= nftFeeBps;
    }

    /// @notice The metadata link of an artwork.
    /// @param art The artwork number, starting at one.
    /// @return Metadata URI for this artwork in the configured collection.
    function artworkURI(uint256 art) external view returns (string memory) {
        if (art == 0 || art > maxSupply) revert InvalidArtwork();
        return string.concat(baseURI, Strings.toString(art), ".json");
    }

    /// @notice The fee for randomness that an order must send, in wei.
    /// @param count The number of previews.
    /// @return The fee.
    function orderFee(uint256 count) external view returns (uint256) {
        if (count == 0 || count > MAX_PER_ORDER) revert InvalidCount();
        return _randomnessPrice(_orderGas(count));
    }

    /// @notice Calculates capacity after the next bounded release of returned artworks.
    /// @return Available artworks net of outstanding orders. A single order is still capped at `MAX_PER_ORDER`.
    function orderCapacity() external view returns (uint256) {
        return available - promised + _releasable();
    }

    /// @notice Reserves project tokens for nontransferable previews and requests a random draw.
    /// @dev Approve `count * coinsPerNft` project token units and send exactly `orderFee(count)` wei.
    /// @param count Number of previews, from one to `MAX_PER_ORDER`, subject to available capacity.
    /// @return request Entropy request key used to track or cancel this order.
    function order(uint256 count) external payable nonReentrant returns (bytes32 request) {
        if (!fundingFixed()) revert FundingNotFixed();
        _release();
        if (count == 0 || count > MAX_PER_ORDER || promised + count > available) revert InvalidCount();
        IERC20(token()).safeTransferFrom(msg.sender, address(this), count * coinsPerNft);
        request = _askRandomness(_orderGas(count), 0);
        _enqueue(request, count, 0, false);
        emit Ordered(request, msg.sender, count);
    }

    /// @notice Refunds all reserved tokens to the buyer after an unanswered request reaches `CALL_OFF_AFTER`.
    /// @dev Anyone can trigger the return. The randomness fee has already been paid to Entropy.
    /// @param request Request key returned by `order`.
    function callOff(bytes32 request) external nonReentrant {
        Order memory o = _dequeue(request);
        IERC20(token()).safeTransfer(o.buyer, uint256(o.count) * coinsPerNft);
    }

    /// @dev Only memory and storage work here. No coin transfer, quote read, mint or buyer callback.
    function _handOver(bytes32 request, Order memory o) internal override {
        uint256 left = available;
        uint256 serial = lastPreview;
        uint48 expiry = uint48(block.timestamp + DECISION_TIME);
        for (uint256 i; i < o.count; ++i) {
            uint256 slot = _pick(o, i) % left;
            uint32 art = _at(slot);
            --left;
            if (slot != left) _pool[slot] = _at(left);
            previews[++serial] = Preview(o.buyer, expiry, art);
            emit PreviewReady(request, serial, o.buyer, art, expiry);
        }
        lastPreview = serial;
        available = uint32(left);
        previewCount += o.count;
    }

    /// @dev Untouched slots encode the one-based artwork ID implicitly. Zero marks an untouched slot.
    function _at(uint256 slot) private view returns (uint32) {
        uint32 art = _pool[slot];
        return art == 0 ? uint32(slot + 1) : art;
    }

    /// @notice Returns the preview backing to its owner after burning the return fee.
    /// @dev Only the owner can return before expiry. At or after expiry anyone may submit the return.
    /// @param previewId ID of an outstanding preview.
    /// @return coins Net project token units transferred to the owner.
    function returnPreview(uint256 previewId) external nonReentrant returns (uint256 coins) {
        Preview memory p = previews[previewId];
        if (p.owner == address(0) || (msg.sender != p.owner && block.timestamp < p.expiresAt)) revert NotOwner();
        delete previews[previewId];
        --previewCount;
        coins = _returnCoins(p.owner, p.art);
        emit Returned(previewId, p.owner, coins);
    }

    /// @notice Turns the caller's preview into an NFT that keeps its coins and can be redeemed later.
    /// @param previewId Identifier assigned to the reserved artwork preview.
    /// @return The new token ID.
    function activateBacked(uint256 previewId) external nonReentrant returns (uint256) {
        return _activate(previewId, false);
    }

    /// @notice Turns the caller's preview into a permanent NFT and burns its coins. This cannot be undone.
    /// @param previewId Identifier assigned to the reserved artwork preview.
    /// @return The new token ID.
    function activatePermanent(uint256 previewId) external nonReentrant returns (uint256) {
        return _activate(previewId, true);
    }

    /// @dev Consume a live preview and checkpoint existing weights before issuing the chosen edition.
    function _activate(uint256 previewId, bool burn) private returns (uint256 id) {
        Preview memory p = previews[previewId];
        if (p.owner != msg.sender) revert NotOwner();
        if (block.timestamp >= p.expiresAt) revert PreviewExpired();
        delete previews[previewId];
        --previewCount;
        _advance(totalWeight);
        id = _issue(p.art, burn);
        _trySync();
        emit Activated(previewId, id, p.owner, p.art, burn);
    }

    /// @notice Exchanges the caller's backed token for a permanent token with the same artwork.
    /// @dev Burns the entire backing. Accrued rewards on the retired token become a separate owner credit.
    /// @param id Token ID in the backed edition.
    /// @return newId Fresh token ID in the permanent edition.
    function upgrade(uint256 id) external nonReentrant returns (uint256 newId) {
        uint32 art = _retire(id);
        newId = _issue(art, true);
        _trySync();
        emit Upgraded(id, newId, msg.sender, art);
    }

    /// @dev Start the token at the current per-share checkpoint so it cannot collect prior accruals.
    function _issue(uint32 art, bool burn) private returns (uint256 id) {
        id = ++lastId;
        (, uint8 backedWeight, uint8 permanentWeight) = artworkRewards(art);
        uint8 shares = burn ? permanentWeight : backedWeight;
        _editionAndWeight[id] = burn ? shares | PERMANENT_FLAG : shares;
        totalWeight += shares;
        _entry[id] = _perShare;
        if (burn) ERC20Burnable(token()).burn(coinsPerNft);
        (burn ? permanent : backed).issue(msg.sender, id, art);
    }

    /// @notice Destroys the caller's backed NFT and pays its coins back, less the burned return fee.
    /// @param id The token ID.
    /// @return coins The coins paid.
    function redeem(uint256 id) external nonReentrant returns (uint256 coins) {
        uint32 art = _retire(id);
        coins = _returnCoins(msg.sender, art);
        _trySync();
        emit Redeemed(id, msg.sender, coins);
    }

    /// @dev Accrue at the old total weight and retain outstanding rewards for the owner before burning the token.
    function _retire(uint256 id) private returns (uint32 art) {
        if (backed.ownerOf(id) != msg.sender) revert NotOwner();
        _advance(totalWeight);
        uint8 shares = weight(id);
        uint256 amount = _earned(shares, _entry[id], _perShare);
        if (amount != 0) {
            credit[msg.sender] += amount;
            emit RewardCredited(id, msg.sender, amount);
        }
        delete _editionAndWeight[id];
        delete _entry[id];
        totalWeight -= shares;
        art = backed.artOf(id);
        backed.retire(id);
    }

    /// @dev Recycle the artwork, burn the return fee and transfer the remaining backing to its owner.
    function _returnCoins(address owner, uint32 art) private returns (uint256 coins) {
        // Never change a pending draw's input set by returning artwork during an open queue.
        if (_queueEmpty()) _pool[available++] = art;
        else _deferred.push(art);
        uint256 fee = uint256(coinsPerNft) * RETURN_FEE_BPS / Types.BPS;
        coins = coinsPerNft - fee;
        ERC20Burnable(token()).burn(fee);
        IERC20(token()).safeTransfer(owner, coins);
    }

    /// @notice The returned artworks that wait until no order is open before they can be drawn again.
    /// @return The number of artworks.
    function deferred() external view returns (uint256) {
        return _deferred.length;
    }

    /// @notice Release up to one batch of returned art. Orders also do this automatically.
    function release() external {
        _release();
    }

    /// @dev Bound each release by the order limit and keep the draw pool unchanged while orders are pending.
    function _releasable() private view returns (uint256) {
        if (!_queueEmpty()) return 0;
        uint256 count = _deferred.length;
        return count > MAX_PER_ORDER ? MAX_PER_ORDER : count;
    }

    /// @dev Restore eligible deferred artwork to the available pool in reverse order of return.
    function _release() private {
        uint256 count = _releasable();
        for (uint256 i; i < count; ++i) {
            _pool[available++] = _deferred[_deferred.length - 1];
            _deferred.pop();
        }
    }

    /// @dev Use the combined weight of active serials in both editions as the reward denominator.
    function _shares() internal view override returns (uint256) {
        return totalWeight;
    }

    /// @dev A failed quote asset read must not block token redemption. Anyone can retry `sync`.
    function _trySync() private {
        try this.sync{gas: SYNC_GAS}() {} catch {}
    }

    /// @notice The rewards an NFT can claim now, in quote token base units.
    /// @param id The token ID.
    /// @return Accrued quote units attributable to this serial at the current checkpoint.
    function claimable(uint256 id) public view returns (uint256) {
        return _earned(weight(id), _entry[id], _perShareNow(totalWeight));
    }

    /// @notice Pays an active NFT's accrued rewards to the nominated recipient.
    /// @dev Unclaimed rewards transfer with the NFT. Only the current owner can claim.
    /// @param id Token ID in either edition.
    /// @param to Nonzero payout address other than this controller.
    /// @return amount Quote asset base units paid.
    function claim(uint256 id, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        KraktDualEdition edition = isPermanent(id) ? permanent : backed;
        if (edition.ownerOf(id) != msg.sender) revert NotOwner();
        _sync(totalWeight);
        amount = _earned(weight(id), _entry[id], _perShare);
        if (amount == 0) revert NothingToClaim();
        _entry[id] = _perShare;
        _payOut(to, amount);
        emit RewardPaid(id, msg.sender, to, amount);
    }

    /// @notice Withdraws all rewards credited to the caller from retired NFTs.
    /// @param to Nonzero payout address other than this controller.
    /// @return amount Quote asset base units withdrawn.
    function withdrawCredit(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        amount = credit[msg.sender];
        if (amount == 0) revert NothingToClaim();
        delete credit[msg.sender];
        _payOut(to, amount);
        emit RewardPaid(0, msg.sender, to, amount);
    }
}
