// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EntropyUser, IEntropy} from "../project/EntropyUser.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {RewardBase} from "../tokens/RewardBase.sol";
import {KraktCollection} from "./KraktCollection.sol";
import {OrderQueue} from "./OrderQueue.sol";

/// @title KraktDrop
/// @custom:project Krakt
/// @notice Sells standalone NFTs at a fixed price or for free, with optional early access and packs.
/// @dev A deterministic sale earns its purchase price immediately. A randomized sale reserves supply and earns
///      the price on delivery. The hook rate at that point fixes the fee amount. The factory sets its destination
///      at withdrawal. The payout account can close the sale or transfer its payout rights.
contract KraktDrop is OrderQueue, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice The rules of a sale.
    struct Sale {
        /// @notice What buyers pay with. Zero means native ETH.
        address currency;
        /// @notice Price of one pack, in currency base units. Zero for a free one.
        uint128 price;
        /// @notice Price of one pack for accounts on the early access list, in currency base units.
        uint128 earlyPrice;
        /// @notice Unix time, in seconds, at which everyone can buy.
        uint64 opensAt;
        /// @notice Unix time, in seconds, at which the early access list can buy. Ignored without a list.
        uint64 earlyOpensAt;
        /// @notice Most packs one account can buy in the open sale. Zero for no limit.
        uint32 walletLimit;
        /// @notice NFTs in one pack, from 1 to `MAX_PER_ORDER`. More than 1 needs a random sale.
        uint8 packSize;
        /// @notice Whether the NFTs are drawn at random. Needed for a collection with rarity levels, where a known order
        /// would show everyone when a rare one is next.
        bool random;
        /// @notice Merkle root of the early access list, or zero without one. See `earlyLeaf`.
        bytes32 earlyRoot;
        /// @notice Who receives the money.
        address payout;
    }

    /// @notice Factory that supplies the current fee rate, vault and withdrawal destination.
    IDropFees public immutable factory;
    /// @notice The collection.
    KraktCollection public collection;
    /// @notice The rules.
    Sale public sale;
    /// @notice Whether the creator ended the sale.
    bool public closed;
    /// @notice Money earned and not withdrawn yet, in currency base units, with Krakt's part.
    uint256 public earned;
    /// @notice Krakt's part of `earned`, in currency base units.
    uint256 public platformFees;
    /// @notice Packs bought by an account in the open sale.
    mapping(address account => uint256) public bought;
    /// @notice Packs bought by an account through the early access list.
    mapping(address account => uint256) public boughtEarly;
    /// @notice Money of orders that someone else called off, waiting for its buyer (see `claimRefund`).
    mapping(address account => uint256) public refunds;

    /// @notice NFTs were paid for.
    /// @param buyer Account that purchased the packs.
    /// @param packs Number of packs.
    /// @param paid Currency paid.
    /// @param request The random order, or zero when the NFTs were handed over at once.
    event Sold(address indexed buyer, uint256 packs, uint256 paid, bytes32 indexed request);
    /// @notice The creator ended the sale.
    event Closed();
    /// @notice The creator's money goes to another address from now on.
    /// @param payout The new address.
    event PayoutChanged(address indexed payout);
    /// @notice Earned money was paid out.
    /// @param payout The creator's address.
    /// @param amount The creator's part.
    /// @param fee Krakt's part.
    event Withdrawn(address indexed payout, uint256 amount, uint256 fee);

    /// @notice The sale's rules are not valid.
    error InvalidSale();
    /// @notice The sale is set up a second time, or on the implementation.
    error AlreadyInitialized();
    /// @notice The sale is not open for this account now.
    error NotOpen();
    /// @notice The account is not on the early access list with this limit.
    error NotOnList();
    /// @notice The currency did not arrive in full.
    error WrongPayment();
    /// @notice Nothing waits for the caller.
    error NoRefund();
    /// @notice A caller other than the payout address calls a creator-only function.
    error NotCreator();
    /// @notice Nothing is earned yet.
    error NothingEarned();
    /// @notice Sending native ETH failed.
    error TransferFailed();

    /// @notice Fixes the factory and locks the implementation.
    /// @param factory_ The factory.
    /// @param entropy_ The Pyth Entropy v2 contract, or zero.
    constructor(IDropFees factory_, IEntropy entropy_) EntropyUser(entropy_) {
        factory = factory_;
        closed = true;
        collection = KraktCollection(address(1));
    }

    /// @notice Sets a new sale up. The factory only, once.
    /// @param collection_ The collection's fresh clone.
    /// @param settings The collection's settings.
    /// @param s The rules.
    function initialize(KraktCollection collection_, KraktCollection.Settings calldata settings, Sale calldata s) external {
        if (address(collection) != address(0) || msg.sender != address(factory)) revert AlreadyInitialized();
        if (
            s.payout == address(0) || s.packSize == 0 || s.packSize > MAX_PER_ORDER || (!s.random && (s.packSize != 1 || settings.tierEnds.length > 1))
                || (s.currency != address(0) && s.currency.code.length == 0)
        ) revert InvalidSale();
        if (s.random && address(entropy) == address(0)) revert NoEntropy();
        (collection, sale) = (collection_, s);
        collection_.initialize(settings);
        // A Krakt coin with holder rewards would pay some to the money kept here, where nobody could claim them. Any other
        // currency does not know the call, and that is fine.
        if (s.currency != address(0)) {
            (bool left,) = s.currency.call(abi.encodeCall(RewardBase.leaveRewards, ()));
            left;
        }
    }

    /// @notice The ETH to send along with an order for the random number, in wei, on top of an ETH price.
    /// @param packs Number of packs.
    /// @return The price of the random number. Zero for a sale in fixed order.
    function orderFee(uint256 packs) external view returns (uint256) {
        return sale.random ? _randomnessPrice(_orderGas(packs * sale.packSize)) : 0;
    }

    /// @notice Reads the hook rate applied when a purchase is earned.
    /// @return Platform fee in basis points.
    function platformFeeBps() external view returns (uint16) {
        return factory.platformFeeBps();
    }

    /// @notice The leaf of an account on the early access list.
    /// @param account Wallet whose early purchase limit is encoded in the leaf.
    /// @param limit Most packs it can buy.
    /// @return Double-hashed Merkle leaf for the wallet and purchase limit.
    function earlyLeaf(address account, uint256 limit) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, limit))));
    }

    /// @notice Buys in the open sale.
    /// @param packs Number of packs.
    /// @return request The random order, or zero when the NFTs are already there.
    function buy(uint256 packs) external payable nonReentrant returns (bytes32 request) {
        Sale memory s = sale;
        if (closed || block.timestamp < s.opensAt) revert NotOpen();
        uint256 total = bought[msg.sender] += packs;
        if (s.walletLimit != 0 && total > s.walletLimit) revert InvalidCount();
        return _sell(s, packs, s.price, false);
    }

    /// @notice Buys through the early access list. It stays usable after the open sale starts.
    /// @param packs Number of packs.
    /// @param limit The account's limit on the list.
    /// @param proof Merkle proof of `earlyLeaf(caller, limit)`.
    /// @return request The random order, or zero when the NFTs are already there.
    function buyEarly(uint256 packs, uint256 limit, bytes32[] calldata proof) external payable nonReentrant returns (bytes32 request) {
        Sale memory s = sale;
        if (closed || s.earlyRoot == bytes32(0) || block.timestamp < s.earlyOpensAt) revert NotOpen();
        if (!MerkleProof.verifyCalldata(proof, s.earlyRoot, earlyLeaf(msg.sender, limit))) revert NotOnList();
        if ((boughtEarly[msg.sender] += packs) > limit) revert InvalidCount();
        return _sell(s, packs, s.earlyPrice, true);
    }

    /// @notice Pays an order back when its random number did not arrive within a day, and gives the purchase allowance
    /// back too. Anyone may call, so it cannot hold up the orders behind it.
    /// @dev Only the buyer's own call sends the money at once. After anyone else's it waits for `claimRefund`, so a buyer
    /// that cannot be paid does not stop the others.
    /// @param request Identifier of the queued draw request.
    function callOff(bytes32 request) external nonReentrant {
        Order memory o = _dequeue(request);
        uint256 packs = o.count / sale.packSize;
        if (o.early) boughtEarly[o.buyer] -= packs;
        else bought[o.buyer] -= packs;
        if (msg.sender == o.buyer) _send(o.buyer, o.paid);
        else refunds[o.buyer] += o.paid;
    }

    /// @notice Pays the caller for orders of theirs that someone else called off.
    function claimRefund() external nonReentrant {
        uint256 amount = refunds[msg.sender];
        if (amount == 0) revert NoRefund();
        delete refunds[msg.sender];
        _send(msg.sender, amount);
    }

    /// @notice Ends the sale for good. Open orders are still delivered. The payout address only.
    function close() external {
        if (msg.sender != sale.payout) revert NotCreator();
        closed = true;
        emit Closed();
    }

    /// @notice Moves the creator's payouts to another address. The payout address only.
    /// @param payout The new address.
    function setPayout(address payout) external {
        if (msg.sender != sale.payout) revert NotCreator();
        if (payout == address(0)) revert InvalidSale();
        sale.payout = payout;
        emit PayoutChanged(payout);
    }

    /// @notice Pays accrued proceeds to the payout account and platform fees to the factory's current treasury.
    /// @dev Anyone may trigger this payout. Only fees sent to the fee vault use its distribution rules.
    function withdraw() external nonReentrant {
        uint256 amount = earned;
        if (amount == 0) revert NothingEarned();
        uint256 fee = platformFees;
        (earned, platformFees) = (0, 0);
        address payout = sale.payout;
        emit Withdrawn(payout, amount - fee, fee);
        _payKrakt(fee);
        _send(payout, amount - fee);
    }

    /// @dev Deposits the fee with the vault or transfers the full amount to the configured alternate treasury.
    function _payKrakt(uint256 fee) private {
        if (fee == 0) return;
        address to = factory.treasury();
        KraktFeeVault vault = factory.feeVault();
        if (to != address(vault)) return _send(to, fee);
        address currency = sale.currency;
        if (currency == address(0)) {
            vault.depositFee{value: fee}(currency, fee);
        } else {
            IERC20(currency).forceApprove(to, fee);
            vault.depositFee(currency, fee);
        }
    }

    /// @dev Takes the payment and hands the NFTs over, or orders their random number.
    function _sell(Sale memory s, uint256 packs, uint256 price, bool early) private returns (bytes32 request) {
        uint256 count = packs * s.packSize;
        if (count == 0 || count > MAX_PER_ORDER || promised + count > collection.available()) revert InvalidCount();
        uint256 cost = packs * price;
        uint256 nativeCost = s.currency == address(0) ? cost : 0;
        if (s.random) {
            request = _askRandomness(_orderGas(count), nativeCost);
            _enqueue(request, count, cost, early);
        } else {
            if (msg.value != nativeCost) revert WrongValue(nativeCost);
            _earn(cost);
            for (uint256 i; i < count; ++i) {
                collection.draw(msg.sender, 0);
            }
        }
        emit Sold(msg.sender, packs, cost, request);
        if (s.currency != address(0) && cost != 0) {
            uint256 before = IERC20(s.currency).balanceOf(address(this));
            IERC20(s.currency).safeTransferFrom(msg.sender, address(this), cost);
            if (IERC20(s.currency).balanceOf(address(this)) - before != cost) revert WrongPayment();
        }
    }

    /// @inheritdoc OrderQueue
    function _handOver(bytes32 request, Order memory o) internal override {
        _earn(o.paid);
        for (uint256 i; i < o.count; ++i) {
            emit Drawn(request, o.buyer, collection.draw(o.buyer, _pick(o, i)));
        }
    }

    /// @dev Records gross proceeds and the current platform fee, rounded down per purchase.
    function _earn(uint256 amount) private {
        if (amount == 0) return;
        earned += amount;
        uint256 fee = amount * factory.platformFeeBps() / 10_000;
        if (fee != 0) platformFees += fee;
    }

    /// @dev Sends currency.
    function _send(address to, uint256 amount) private {
        if (amount == 0) return;
        address currency = sale.currency;
        if (currency == address(0)) {
            (bool sent,) = to.call{value: amount}("");
            if (!sent) revert TransferFailed();
        } else {
            IERC20(currency).safeTransfer(to, amount);
        }
    }
}

/// @title IDropFees
/// @custom:project Krakt
/// @notice Fee settings shared by standalone NFT sales created by the same factory.
interface IDropFees {
    /// @notice Platform fee applied to newly earned sale proceeds.
    /// @return Current fee in basis points.
    function platformFeeBps() external view returns (uint16);

    /// @notice The receiver of Krakt's part. The fee vault, unless the owner chose another address.
    /// @return The receiver.
    function treasury() external view returns (address);

    /// @notice The vault that divides Krakt's fees.
    /// @return The fee vault.
    function feeVault() external view returns (KraktFeeVault);
}
