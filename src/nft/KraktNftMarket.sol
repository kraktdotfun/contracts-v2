// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {IWeth9} from "../libraries/V3PoolDiscovery.sol";
import {IListingNonce} from "./ListingNonce.sol";

/// @title KraktNftEscrow
/// @custom:project Krakt
/// @notice Holds only explicitly escrowed listings, separate from the market's payment and approval operations.
/// @dev No approval, rescue or owner privileges. Unsolicited safe transfers are rejected.
contract KraktNftEscrow {
    /// @notice The only contract that can release an NFT, fixed at creation.
    address public immutable market = msg.sender;

    /// @notice Only the market can deliver a sale or return a cancelled listing.
    error OnlyMarket();

    /// @notice Releases a listing to its buyer or returns it to its original seller.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param to The buyer or original seller.
    /// @param sold True on a sale. An original seller can take its own NFT back even without a receiver callback.
    function release(address collection, uint256 id, address to, bool sold) external {
        if (msg.sender != market) revert OnlyMarket();
        if (sold) IERC721(collection).safeTransferFrom(address(this), to, id);
        else IERC721(collection).transferFrom(address(this), to, id);
    }
}

/// @title KraktNftMarket
/// @custom:project Krakt
/// @notice Matches fixed-price ERC-721 listings and offers, including offers for any token in a collection.
/// @dev A standing listing requires approval history or an explicit escrow deposit. Buyers retain offer funds
///      until acceptance. Accepted WETH offers settle in native ETH. Pausing leaves cancellation and escrow
///      returns available.
contract KraktNftMarket is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice An NFT for sale.
    struct Listing {
        /// @notice Who sells it.
        address seller;
        /// @notice Unix time, in seconds, after which it can't be bought.
        uint64 expiresAt;
        /// @notice Krakt's fee when it was listed, in basis points. A later rise does not touch it.
        uint16 feeBps;
        /// @notice What the buyer pays with. Zero means native ETH.
        address currency;
        /// @notice The price in currency base units, with Krakt's fee and the creator's share in it.
        uint128 price;
    }

    /// @notice What someone offers for an NFT.
    struct Offer {
        /// @notice Unix time, in seconds, after which it can't be accepted. Zero when there is no offer.
        uint64 expiresAt;
        /// @notice Krakt's fee when it was made, in basis points. A later rise does not touch it.
        uint16 feeBps;
        /// @notice The token it pays with.
        address currency;
        /// @notice The price in currency base units, with Krakt's fee and the creator's share in it.
        uint128 price;
    }

    /// @notice One NFT of a `buyMany`, at the price its buyer agreed to.
    struct Order {
        /// @notice The collection.
        address collection;
        /// @notice The NFT.
        uint256 id;
        /// @notice The currency the buyer agreed to, or zero for ETH.
        address currency;
        /// @notice The price the buyer agreed to.
        uint256 price;
    }

    /// @notice The `id` of an offer for any one NFT of a collection.
    uint256 public constant ANY = type(uint256).max;
    /// @notice The highest fee the owner can set, in basis points.
    uint16 public constant MAX_FEE_BPS = 1_000;
    /// @notice The highest creator share the owner can allow, in basis points.
    uint16 public constant MAX_ROYALTY_BPS = 5_000;
    /// @dev Limits gas forwarded to the royalty recipient during native ETH settlement.
    uint256 private constant ROYALTY_GAS = 100_000;

    /// @notice The vault that divides Krakt's fee.
    KraktFeeVault public immutable feeVault;
    /// @notice The chain's WETH, or zero where there is none. An offer made in it pays the seller in ETH.
    address public immutable weth;
    /// @notice Dedicated custody for listings made through `listEscrowed`. Never send NFTs directly.
    KraktNftEscrow public immutable escrow;
    /// @notice Whether new orders and sales are suspended. Cancellations and returns are always available.
    bool public paused;
    /// @notice Krakt's fee on a sale, in basis points.
    uint16 public feeBps = 100;
    /// @notice The most of a price that goes to the creator, whatever the collection asks for, in basis points.
    uint16 public maxRoyaltyBps = 1_000;
    /// @notice The NFTs for sale.
    mapping(address collection => mapping(uint256 id => Listing)) public listings;
    /// @dev A listing with a seller and a zero nonce is held in escrow. Wallet listings always have a nonzero nonce.
    mapping(address collection => mapping(uint256 id => uint256)) private _listedNonce;
    /// @notice What people offer, for one NFT or for `ANY` of a collection.
    mapping(address collection => mapping(uint256 id => mapping(address buyer => Offer))) public offers;

    /// @notice An NFT was put up for sale, or its price changed.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param seller Who sells it.
    /// @param currency What the buyer pays with, or zero for ETH.
    /// @param price The price in currency base units.
    /// @param expiresAt Unix time, in seconds, after which it can't be bought.
    event Listed(address indexed collection, uint256 indexed id, address indexed seller, address currency, uint256 price, uint64 expiresAt);
    /// @notice An NFT is no longer for sale.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param seller Who sold it.
    event Unlisted(address indexed collection, uint256 indexed id, address indexed seller);
    /// @notice An NFT was sold.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param buyer Account receiving the purchased NFT.
    /// @param seller Account entitled to the net sale proceeds.
    /// @param currency What was paid with, or zero for ETH.
    /// @param price Gross sale amount in payment currency base units.
    /// @param fee Platform charge deducted from the gross sale amount.
    /// @param royalty Creator payment deducted from the gross sale amount.
    /// @param creator Who received the creator's part, or zero when nobody did.
    event Bought(
        address indexed collection,
        uint256 indexed id,
        address indexed buyer,
        address seller,
        address currency,
        uint256 price,
        uint256 fee,
        uint256 royalty,
        address creator
    );
    /// @notice A buyer created or updated an offer.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID for a single NFT or `ANY` for a collection-wide offer.
    /// @param buyer Wallet authorizing payment if the offer is filled.
    /// @param currency The token it pays with.
    /// @param price The price in currency base units.
    /// @param expiresAt Unix time, in seconds, after which it can't be accepted.
    event OfferMade(address indexed collection, uint256 indexed id, address indexed buyer, address currency, uint256 price, uint64 expiresAt);
    /// @notice The buyer cancelled an outstanding offer.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID for a single NFT or `ANY` for a collection-wide offer.
    /// @param buyer Wallet that revoked the offer.
    event OfferCancelled(address indexed collection, uint256 indexed id, address indexed buyer);
    /// @notice The seller accepted an offer. The corresponding `Bought` event records settlement.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id The NFT it was for, or `ANY`.
    /// @param buyer Wallet that revoked the offer.
    /// @param sold The NFT the buyer received.
    event OfferAccepted(address indexed collection, uint256 indexed id, address indexed buyer, uint256 sold);
    /// @notice The owner changed the fees.
    /// @param feeBps Krakt's fee for listings and offers from now on. A lower one also counts for those there are.
    /// @param maxRoyaltyBps The most a creator receives.
    event FeesChanged(uint16 feeBps, uint16 maxRoyaltyBps);

    /// @notice The owner paused or resumed orders and sales.
    /// @param paused True when stopped.
    event PausedSet(bool paused);

    /// @notice New listings, offers and sales are temporarily disabled.
    error MarketPaused();
    /// @notice A setting, price or time is out of range.
    error InvalidValue();
    /// @notice The caller does not own the NFT, or did not list it.
    error NotSeller();
    /// @notice The market has no approval for this NFT. See `IERC721.approve`.
    error NotApproved();
    /// @notice This collection cannot use the chosen listing method.
    error UnsupportedListing();
    /// @notice The NFT is not for sale, or not any more.
    error NotListed();
    /// @notice The price or currency is not the one the buyer agreed to.
    error PriceChanged();
    /// @notice There is no such offer, or not any more.
    error NoOffer();
    /// @notice None of the NFTs could be bought.
    error NothingBought();
    /// @notice Sending native ETH failed.
    error TransferFailed();

    /// @notice Sets the owner, the vault and WETH.
    /// @param owner_ The owner.
    /// @param feeVault_ The fee vault.
    /// @param weth_ The chain's WETH, or zero where there is none.
    constructor(address owner_, KraktFeeVault feeVault_, address weth_) Ownable(owner_) {
        if (address(feeVault_).code.length == 0 || (weth_ != address(0) && weth_.code.length == 0)) revert InvalidValue();
        feeVault = feeVault_;
        weth = weth_;
        escrow = new KraktNftEscrow();
    }

    /// @notice Restricts order creation and settlement to periods when trading is enabled.
    modifier whenOpen() {
        if (paused) revert MarketPaused();
        _;
    }

    /// @notice Pauses or resumes order creation and settlement. Only the owner can change this.
    /// @param value True to suspend trading.
    function setPaused(bool value) external onlyOwner {
        paused = value;
        emit PausedSet(value);
    }

    /// @notice Takes the ETH of an accepted WETH offer. Nobody else can send ETH here.
    receive() external payable {
        if (msg.sender != weth) revert InvalidValue();
    }

    /// @notice Puts an NFT up for sale, or changes its price. Its owner only, after `approve` for this one NFT.
    /// @dev A fresh approval requires a fresh listing, even if the market is approved again by the same seller.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param currency What the buyer pays with, or zero for ETH.
    /// @param price The price in currency base units.
    /// @param expiresAt Unix time, in seconds, after which it can't be bought.
    function list(address collection, uint256 id, address currency, uint128 price, uint64 expiresAt) external whenOpen nonReentrant {
        _checkApproval(collection, id);
        if (!IERC721(collection).supportsInterface(type(IListingNonce).interfaceId)) revert UnsupportedListing();
        uint256 nonce = _nonce(collection, id);
        if (nonce == 0) revert UnsupportedListing();
        _list(collection, id, currency, price, expiresAt, nonce);
    }

    /// @notice Deposits an ERC-721 without approval history for sale, or updates its escrowed listing.
    /// @dev Approve this market for the individual NFT first. Escrow lasts until sale or return, including past expiry.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param currency What the buyer pays with, or zero for ETH.
    /// @param price The price in currency base units.
    /// @param expiresAt Unix time, in seconds, after which it can't be bought.
    function listEscrowed(address collection, uint256 id, address currency, uint128 price, uint64 expiresAt) external whenOpen nonReentrant {
        if (isEscrowed(collection, id)) {
            if (listings[collection][id].seller != msg.sender) revert NotSeller();
        } else {
            _checkApproval(collection, id);
            if (
                !IERC721(collection).supportsInterface(type(IERC721).interfaceId)
                    || IERC721(collection).supportsInterface(type(IListingNonce).interfaceId)
            ) revert UnsupportedListing();
            IERC721(collection).transferFrom(msg.sender, address(escrow), id);
        }
        if (IERC721(collection).ownerOf(id) != address(escrow)) revert TransferFailed();
        _list(collection, id, currency, price, expiresAt, 0);
    }

    /// @dev Require ownership and explicit approval for this token ID. Operator approval alone is insufficient.
    function _checkApproval(address collection, uint256 id) private view {
        if (IERC721(collection).ownerOf(id) != msg.sender) revert NotSeller();
        if (IERC721(collection).getApproved(id) != address(this)) revert NotApproved();
    }

    /// @dev Snapshot the fee ceiling and transfer nonce for the listing. A zero nonce denotes escrow.
    function _list(address collection, uint256 id, address currency, uint128 price, uint64 expiresAt, uint256 nonce) private {
        if (price == 0 || expiresAt <= block.timestamp || (currency != address(0) && currency.code.length == 0)) revert InvalidValue();
        _listedNonce[collection][id] = nonce;
        listings[collection][id] = Listing(msg.sender, expiresAt, feeBps, currency, price);
        emit Listed(collection, id, msg.sender, currency, price, expiresAt);
    }

    /// @notice Takes an NFT off sale and returns any escrow to the seller, even while paused. Its seller only.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    function unlist(address collection, uint256 id) external nonReentrant {
        if (listings[collection][id].seller != msg.sender) revert NotSeller();
        _unlist(collection, id, msg.sender);
    }

    /// @notice Anyone can return an expired escrow to its recorded seller, even while paused.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    function reclaimExpired(address collection, uint256 id) external nonReentrant {
        Listing storage item = listings[collection][id];
        if (!isEscrowed(collection, id) || block.timestamp <= item.expiresAt) revert NotListed();
        _unlist(collection, id, item.seller);
    }

    /// @dev Clear the order before returning an escrowed NFT to the seller.
    function _unlist(address collection, uint256 id, address seller) private {
        bool inEscrow = _listedNonce[collection][id] == 0;
        _clearListing(collection, id);
        emit Unlisted(collection, id, seller);
        if (inEscrow) escrow.release(collection, id, seller, false);
    }

    /// @notice Whether the seller deposited this listing in escrow, including when paused or expired.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @return True for a recorded escrow deposit.
    function isEscrowed(address collection, uint256 id) public view returns (bool) {
        return listings[collection][id].seller != address(0) && _listedNonce[collection][id] == 0;
    }

    /// @dev Invalidate both the sale terms and the nonce used to check ownership continuity.
    function _clearListing(address collection, uint256 id) private {
        delete listings[collection][id];
        delete _listedNonce[collection][id];
    }

    /// @dev A missing or malformed history can never authorize a purchase.
    function _nonce(address collection, uint256 id) private view returns (uint256) {
        (bool ok, bytes memory data) = collection.staticcall(abi.encodeCall(IListingNonce.listingNonce, (id)));
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }

    /// @notice Whether the listing is live, with the NFT in escrow or still held and approved by the seller.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @return True when it can.
    function isOpen(address collection, uint256 id) public view returns (bool) {
        Listing memory item = listings[collection][id];
        if (paused || item.seller == address(0) || block.timestamp > item.expiresAt) return false;
        uint256 nonce = _listedNonce[collection][id];
        try IERC721(collection).ownerOf(id) returns (address holder) {
            if (nonce == 0) return holder == address(escrow);
            return holder == item.seller && _nonce(collection, id) == nonce && IERC721(collection).getApproved(id) == address(this);
        } catch {
            return false;
        }
    }

    /// @notice Buys an NFT. The price is divided between the seller, the creator and Krakt.
    /// @dev Send exactly `price` along for ETH, and nothing for a token, which needs an approval first.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID within the specified collection.
    /// @param currency The currency the buyer agreed to.
    /// @param price The price the buyer agreed to.
    function buy(address collection, uint256 id, address currency, uint256 price) external payable whenOpen nonReentrant {
        if (!isOpen(collection, id)) revert NotListed();
        if (!_isPrice(collection, id, currency, price) || msg.value != (currency == address(0) ? price : 0)) revert PriceChanged();
        _buy(collection, id, currency, price);
    }

    /// @notice Buys several NFTs at once. Those that are sold, or cost something else by now, are left out.
    /// @dev Send the sum of the ETH prices along. What is not spent comes back. Tokens need an approval first.
    /// @param orders The NFTs, each at the price the buyer agreed to.
    /// @return bought How many the buyer received.
    function buyMany(Order[] calldata orders) external payable whenOpen nonReentrant returns (uint256 bought) {
        uint256 left = msg.value;
        for (uint256 i; i < orders.length; ++i) {
            Order calldata item = orders[i];
            if (!isOpen(item.collection, item.id) || !_isPrice(item.collection, item.id, item.currency, item.price)) continue;
            if (item.currency == address(0)) {
                if (item.price > left) revert PriceChanged();
                left -= item.price;
            }
            _buy(item.collection, item.id, item.currency, item.price);
            ++bought;
        }
        if (bought == 0) revert NothingBought();
        if (left != 0) _sendEth(msg.sender, left);
    }

    /// @notice Offers to buy an NFT, or changes the offer. The money stays with the buyer until a seller accepts.
    /// @dev The buyer approves this market for the price first. Without the approval or the money nobody can accept.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id The NFT, or `ANY` for whichever one its owner gives.
    /// @param currency The token to pay with. WETH for an offer in ETH.
    /// @param price The price in currency base units.
    /// @param expiresAt Unix time, in seconds, after which it can't be accepted.
    function offer(address collection, uint256 id, address currency, uint128 price, uint64 expiresAt) external whenOpen {
        if (price == 0 || expiresAt <= block.timestamp || currency.code.length == 0 || collection.code.length == 0) revert InvalidValue();
        offers[collection][id][msg.sender] = Offer(expiresAt, feeBps, currency, price);
        emit OfferMade(collection, id, msg.sender, currency, price, expiresAt);
    }

    /// @notice Takes an offer back. Works at any time.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id Token ID for a single NFT or `ANY` for a collection-wide offer.
    function cancelOffer(address collection, uint256 id) external {
        if (offers[collection][id][msg.sender].expiresAt == 0) revert NoOffer();
        delete offers[collection][id][msg.sender];
        emit OfferCancelled(collection, id, msg.sender);
    }

    /// @notice Sells to an offer. Only the approved NFT's owner or the seller of an escrowed NFT can accept.
    /// @param collection ERC-721 contract that defines the token ID.
    /// @param id The NFT to sell.
    /// @param any True to accept an offer for `ANY` NFT of the collection.
    /// @param buyer Who offered.
    /// @param currency The currency the seller agreed to.
    /// @param price The price the seller agreed to.
    function acceptOffer(address collection, uint256 id, bool any, address buyer, address currency, uint256 price)
        external
        whenOpen
        nonReentrant
    {
        uint256 wanted = any ? ANY : id;
        Offer memory item = offers[collection][wanted][buyer];
        if (item.expiresAt == 0 || block.timestamp > item.expiresAt) revert NoOffer();
        if (item.currency != currency || item.price != price) revert PriceChanged();
        if (buyer == msg.sender) revert NotSeller();
        bool inEscrow = isEscrowed(collection, id);
        if (inEscrow) {
            if (listings[collection][id].seller != msg.sender || IERC721(collection).ownerOf(id) != address(escrow)) revert NotSeller();
        } else {
            _checkApproval(collection, id);
        }
        delete offers[collection][wanted][buyer];
        _clearListing(collection, id);
        emit OfferAccepted(collection, wanted, buyer, id);

        address payer = buyer;
        if (currency == weth) {
            IERC20(currency).safeTransferFrom(buyer, address(this), price);
            IWeth9(currency).withdraw(price);
            (payer, currency) = (address(this), address(0));
        }
        _settle(collection, id, Sale(msg.sender, buyer, payer, currency, price, item.feeBps, 0, inEscrow));
    }

    /// @notice Sets the fees. The owner only.
    /// @param feeBps_ Krakt's fee on a sale, up to `MAX_FEE_BPS`.
    /// @param maxRoyaltyBps_ The most of a price that goes to the creator, up to `MAX_ROYALTY_BPS`.
    function setFees(uint16 feeBps_, uint16 maxRoyaltyBps_) external onlyOwner {
        if (feeBps_ > MAX_FEE_BPS || maxRoyaltyBps_ > MAX_ROYALTY_BPS) revert InvalidValue();
        (feeBps, maxRoyaltyBps) = (feeBps_, maxRoyaltyBps_);
        emit FeesChanged(feeBps_, maxRoyaltyBps_);
    }

    /// @notice Settlement inputs shared by listing purchases and accepted offers.
    struct Sale {
        /// @notice Recipient of the net sale proceeds.
        address seller;
        /// @notice Recipient of the NFT.
        address buyer;
        /// @notice Account from which ERC-20 payments are pulled. Native ETH is already held by the market.
        address payer;
        /// @notice Settlement asset, zero for ETH including unwrapped WETH offers.
        address currency;
        /// @notice Gross sale price in settlement asset base units.
        uint256 price;
        /// @notice Platform rate recorded when the order was placed, in basis points.
        uint16 feeBps;
        /// @notice Approval nonce for a wallet listing, zero for escrowed listings or accepted offers.
        uint256 nonce;
        /// @notice Whether the escrow contract holds the NFT for delivery.
        bool inEscrow;
    }

    /// @dev Compare only the requested currency and amount. Listing validity is checked separately.
    function _isPrice(address collection, uint256 id, address currency, uint256 price) private view returns (bool) {
        Listing storage item = listings[collection][id];
        return item.currency == currency && item.price == price;
    }

    /// @dev Consume the listing before settlement and use its saved fee ceiling and custody mode.
    function _buy(address collection, uint256 id, address currency, uint256 price) private {
        Listing memory item = listings[collection][id];
        uint256 nonce = _listedNonce[collection][id];
        _clearListing(collection, id);
        _settle(collection, id, Sale(item.seller, msg.sender, msg.sender, currency, price, item.feeBps, nonce, nonce == 0));
    }

    /// @dev Caps the platform rate at the order's original rate, attempts a capped royalty and pays the seller.
    ///      Wallet listings require a second nonce check after payouts and before delivery.
    function _settle(address collection, uint256 id, Sale memory sale) private {
        uint256 fee = sale.price * (feeBps < sale.feeBps ? feeBps : sale.feeBps) / 10_000;
        (address creator, uint256 royalty) = _royalty(collection, id, sale.price);
        if (royalty != 0 && !_payCreator(sale.payer, sale.currency, creator, royalty)) (creator, royalty) = (address(0), 0);
        if (fee != 0) _payKrakt(sale.payer, sale.currency, fee);
        uint256 rest = sale.price - fee - royalty;
        if (sale.currency == address(0)) _sendEth(sale.seller, rest);
        else IERC20(sale.currency).safeTransferFrom(sale.payer, sale.seller, rest);
        // A payout callback could have changed the NFT's approval after isOpen.
        if (sale.nonce != 0 && _nonce(collection, id) != sale.nonce) revert NotListed();
        emit Bought(collection, id, sale.buyer, sale.seller, sale.currency, sale.price, fee, royalty, creator);
        if (sale.inEscrow) escrow.release(collection, id, sale.buyer, true);
        else IERC721(collection).safeTransferFrom(sale.seller, sale.buyer, id);
    }

    /// @dev Forward native proceeds atomically. A rejected payment reverts settlement.
    function _sendEth(address to, uint256 amount) private {
        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert TransferFailed();
    }

    /// @dev What the collection asks for its creator, within the owner's limit. Nothing when it does not answer.
    function _royalty(address collection, uint256 id, uint256 price) private view returns (address creator, uint256 amount) {
        (bool answered, bytes memory data) = collection.staticcall(abi.encodeCall(IERC2981.royaltyInfo, (id, price)));
        if (!answered || data.length < 64) return (address(0), 0);
        uint256 raw;
        (raw, amount) = abi.decode(data, (uint256, uint256));
        creator = address(uint160(raw));
        uint256 most = price * maxRoyaltyBps / 10_000;
        if (amount > most) amount = most;
        if (creator == address(0) || amount == 0) return (address(0), 0);
    }

    /// @dev A failed royalty payment leaves that amount in the seller's proceeds.
    function _payCreator(address payer, address currency, address creator, uint256 amount) private returns (bool paid) {
        if (currency == address(0)) {
            assembly ("memory-safe") {
                paid := call(ROYALTY_GAS, creator, amount, 0, 0, 0, 0)
            }
        } else {
            paid = IERC20(currency).trySafeTransferFrom(payer, creator, amount);
        }
    }

    /// @dev Deposits ETH or the measured ERC-20 receipt in the platform vault.
    function _payKrakt(address payer, address currency, uint256 fee) private {
        if (currency == address(0)) {
            feeVault.depositFee{value: fee}(currency, fee);
        } else {
            uint256 before = IERC20(currency).balanceOf(address(this));
            IERC20(currency).safeTransferFrom(payer, address(this), fee);
            fee = IERC20(currency).balanceOf(address(this)) - before;
            if (fee == 0) return;
            IERC20(currency).forceApprove(address(feeVault), fee);
            feeVault.depositFee(currency, fee);
        }
    }
}
