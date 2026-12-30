// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {EntropyUser, IEntropy} from "../project/EntropyUser.sol";
import {RewardStream} from "../project/RewardStream.sol";
import {KraktCollection} from "./KraktCollection.sol";
import {OrderQueue} from "./OrderQueue.sol";

/// @title KraktCoinNft
/// @custom:project Krakt
/// @notice Exchanges project tokens for randomly drawn NFTs and distributes quote asset rewards by rarity weight.
/// @dev The launch selects either a redeemable reserve or a burn on delivery. Each NFT accrues from its own entry
/// checkpoint. Unclaimed rewards transfer with the NFT and are paid to its current owner on claim.
contract KraktCoinNft is RewardStream, OrderQueue, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Highest fee on an undo, in basis points of the coins.
    uint256 public constant MAX_UNDO_FEE_BPS = 1_000;
    /// @dev Gas for taking new money in during a delivery, so that a quote that fails or burns gas cannot stop it.
    uint256 private constant SYNC_GAS = 130_000;
    /// @dev Most NFTs put back into the pool in one call.
    uint256 private constant RELEASE = 10;

    /// @notice The rules of a collection tied to a coin.
    struct Rules {
        /// @notice Coins for one NFT, in token base units.
        uint128 coinsPerNft;
        /// @notice Burn the backing on delivery. Exactly one of `burnCoins` and `undoAllowed` must be true.
        bool burnCoins;
        /// @notice Whether an NFT can be turned back into its coins.
        bool undoAllowed;
        /// @notice Fraction of the backing burned on redemption, in basis points. Zero for permanent NFTs.
        uint16 undoFeeBps;
    }

    /// @dev Implementation of the collections.
    address private immutable _collectionImplementation;
    /// @notice The collection.
    KraktCollection public collection;
    /// @notice The rules.
    Rules public rules;
    /// @notice Total weight of the NFTs held by someone.
    uint256 public totalWeight;
    /// @dev Money per unit of weight at each NFT's last payment, plus one. Zero for an NFT nobody holds.
    mapping(uint256 id => uint256) private _entry;

    /// @notice Coins were handed in for NFTs.
    /// @param request Identifier of the queued draw request.
    /// @param buyer Account that committed the coins for this draw.
    /// @param count Number of NFTs.
    event Ordered(bytes32 indexed request, address indexed buyer, uint256 count);
    /// @notice An NFT was turned back into coins.
    /// @param owner The former holder.
    /// @param id Token ID retired on redemption.
    /// @param coins Coins given back.
    event Undone(address indexed owner, uint256 indexed id, uint256 coins);
    /// @notice The fees collected in an NFT were paid.
    /// @param id Token ID whose rewards were withdrawn.
    /// @param to Its holder, or the receiver the holder chose when undoing it.
    /// @param amount Quote paid, in quote base units.
    event Claimed(uint256 indexed id, address indexed to, uint256 amount);

    /// @notice The rules are not valid.
    error InvalidRules();
    /// @notice This collection's NFTs cannot be turned back.
    error UndoNotAllowed();
    /// @notice The caller does not hold the NFT.
    error NotHolder();

    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param marketCore_ The market registry.
    /// @param entropy_ The Pyth Entropy v2 contract, or zero.
    constructor(KraktMarket marketCore_, IEntropy entropy_) RewardStream(marketCore_) EntropyUser(entropy_) {
        _collectionImplementation = address(new KraktCollection());
    }

    /// @notice Creates the collection. The market's fee module only, once.
    /// @param data The encoded `KraktCollection.Settings` and `Rules`.
    function initialize(bytes calldata data) public virtual onlyModule {
        if (_initialized) revert AlreadyInitialized();
        if (address(entropy) == address(0)) revert NoEntropy();
        _initialized = true;
        (KraktCollection.Settings memory settings, Rules memory r) = abi.decode(data, (KraktCollection.Settings, Rules));
        if (
            r.coinsPerNft == 0 || uint256(r.coinsPerNft) * settings.supply > Types.TOTAL_SUPPLY || r.burnCoins == r.undoAllowed
                || r.undoFeeBps > MAX_UNDO_FEE_BPS || (!r.undoAllowed && r.undoFeeBps != 0)
        ) revert InvalidRules();
        rules = r;
        _leaveRewards(marketCore, token());
        _leaveRewards(marketCore, quote());
        collection = KraktCollection(Clones.clone(_collectionImplementation));
        collection.initialize(settings);
    }

    /// @notice The ETH to send along with an order, in wei.
    /// @param count Number of NFTs.
    /// @return The price of the random number.
    function orderFee(uint256 count) external view returns (uint256) {
        return _randomnessPrice(_orderGas(count));
    }

    /// @notice Reserves backing tokens for a queued random draw.
    /// @dev Approve `count * coinsPerNft` token units and send exactly `orderFee(count)` wei.
    /// @param count Number of NFTs to draw, from one to `MAX_PER_ORDER`.
    /// @return request Entropy request key used to track or cancel the order.
    function order(uint256 count) external payable nonReentrant returns (bytes32 request) {
        return _order(count);
    }

    /// @dev Places an order of the caller and takes the coins.
    function _order(uint256 count) internal returns (bytes32 request) {
        if (_queueEmpty()) collection.release(RELEASE);
        if (count == 0 || count > MAX_PER_ORDER || promised + count > collection.available()) revert InvalidCount();
        request = _askRandomness(_orderGas(count), 0);
        _enqueue(request, count, 0, false);
        IERC20(token()).safeTransferFrom(msg.sender, address(this), count * rules.coinsPerNft);
        emit Ordered(request, msg.sender, count);
    }

    /// @notice Refunds the buyer's backing tokens for an unanswered order after `CALL_OFF_AFTER`.
    /// @dev Anyone may call. The Entropy fee remains spent.
    /// @param request Request key returned by `order`.
    function callOff(bytes32 request) external nonReentrant {
        Order memory o = _dequeue(request);
        IERC20(token()).safeTransfer(o.buyer, o.count * uint256(rules.coinsPerNft));
    }

    /// @notice Redeems the caller's NFT and pays accrued rewards when redemption is enabled.
    /// @param id Token ID to redeem.
    /// @param to Recipient of both the backing and accrued quote rewards.
    /// @return coins Project token units returned after the burn fee.
    function undo(uint256 id, address to) external nonReentrant returns (uint256 coins) {
        _sync(totalWeight);
        uint256 amount = _collect(id);
        coins = _undo(id, to);
        if (amount != 0) {
            _payOut(to, amount);
            emit Claimed(id, to, amount);
        }
    }

    /// @notice Redeems the caller's NFT while forfeiting its accrued quote asset rewards.
    /// @dev Skips quote asset transfers so redemption can proceed if the quote token is frozen. Forfeited rewards
    /// become available to a future payout period. Use `undo` to receive accrued rewards.
    /// @param id Token ID to redeem.
    /// @param to Recipient of the underlying project tokens.
    /// @return coins Project token units returned after the burn fee.
    function undoWithoutFees(uint256 id, address to) external nonReentrant returns (uint256 coins) {
        _advance(totalWeight);
        _giveUp(_collect(id));
        return _undo(id, to);
    }

    /// @dev Takes the caller's NFT back and pays its coins. The caller has brought the stream up to date.
    function _undo(uint256 id, address to) private returns (uint256 coins) {
        Rules memory r = rules;
        if (!r.undoAllowed) revert UndoNotAllowed();
        if (collection.ownerOf(id) != msg.sender) revert NotHolder();
        delete _entry[id];
        totalWeight -= collection.weightOf(id);
        // While orders are open the pool must stay as it was when they were placed.
        bool open = !_queueEmpty();
        collection.takeBack(id, open);
        if (!open) collection.release(RELEASE);
        uint256 fee = uint256(r.coinsPerNft) * r.undoFeeBps / Types.BPS;
        coins = r.coinsPerNft - fee;
        if (fee != 0) ERC20Burnable(token()).burn(fee);
        IERC20(token()).safeTransfer(to, coins);
        emit Undone(msg.sender, id, coins);
    }

    /// @notice Pays the fees collected in the given NFTs to their holders, whoever calls. Skips NFTs with nothing to pay.
    /// @param ids The NFTs.
    function claim(uint256[] calldata ids) external nonReentrant {
        _sync(totalWeight);
        for (uint256 i; i < ids.length; ++i) {
            uint256 amount = _collect(ids[i]);
            if (amount == 0) continue;
            address owner = collection.ownerOf(ids[i]);
            _payOut(owner, amount);
            emit Claimed(ids[i], owner, amount);
        }
    }

    /// @notice The fees collected in an NFT and not paid yet.
    /// @param id The NFT. Zero is returned for one nobody holds.
    /// @return The amount, in quote base units.
    function claimable(uint256 id) external view returns (uint256) {
        return _entry[id] == 0 ? 0 : _earned(collection.weightOf(id), _entry[id] - 1, _perShareNow(totalWeight));
    }

    /// @inheritdoc RewardStream
    function _shares() internal view override returns (uint256) {
        return totalWeight;
    }

    /// @inheritdoc OrderQueue
    function _handOver(bytes32 request, Order memory o) internal override {
        uint256 weight = totalWeight;
        // Accrue at the old total weight without querying the quote asset.
        _advance(weight);
        for (uint256 i; i < o.count; ++i) {
            uint256 id = collection.draw(o.buyer, _pick(o, i));
            _entry[id] = _perShare + 1;
            weight += collection.weightOf(id);
            emit Drawn(request, o.buyer, id);
        }
        totalWeight = weight;
        if (rules.burnCoins) ERC20Burnable(token()).burn(o.count * uint256(rules.coinsPerNft));
        // Start any pending stream after minting. A failed quote read can be retried through sync.
        try this.sync{gas: SYNC_GAS}() {} catch {}
    }

    /// @dev Takes what an NFT collected. The caller has called `_sync` and pays it.
    function _collect(uint256 id) private returns (uint256 amount) {
        uint256 entry = _entry[id];
        // An id nobody holds has collected nothing, and one that was given back starts over when it is drawn again.
        if (entry == 0) return 0;
        amount = _earned(collection.weightOf(id), entry - 1, _perShare);
        if (amount != 0) _entry[id] = _perShare + 1;
    }
}
