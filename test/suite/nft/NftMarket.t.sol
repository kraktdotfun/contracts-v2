// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC2981} from "@openzeppelin/contracts/token/common/ERC2981.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {KraktDualEdition} from "../../../src/nft/KraktDualEdition.sol";
import {KraktNftEscrow, KraktNftMarket} from "../../../src/nft/KraktNftMarket.sol";
import {IListingNonce, ListingNonce} from "../../../src/nft/ListingNonce.sol";

/// @dev WETH as Ink has it: it pays out with 2,300 gas.
contract Weth is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        payable(msg.sender).transfer(amount);
    }
}

contract Art is ListingNonce, ERC2981 {
    constructor() initializer {
        __ERC721_init("Art", "ART");
    }

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }

    function burn(uint256 id) external {
        _burn(id);
    }

    function setRoyalty(address to, uint96 bps) external {
        _setDefaultRoyalty(to, bps);
    }

    function supportsInterface(bytes4 id) public view override(ListingNonce, ERC2981) returns (bool) {
        return ListingNonce.supportsInterface(id) || ERC2981.supportsInterface(id);
    }
}

contract PlainArt is ERC721 {
    constructor() ERC721("Plain", "PLN") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }
}

/// @dev Changes the approval in the payout callback, before the NFT is delivered.
contract ReapprovingSeller {
    Art private immutable art;

    constructor(Art art_) {
        art = art_;
    }

    receive() external payable {
        art.approve(msg.sender, 2);
    }
}

contract Dollar is ERC20 {
    address public blocked;

    constructor() ERC20("Dollar", "USD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address who) external {
        blocked = who;
    }

    function _update(address from, address to, uint256 amount) internal override {
        require(to == address(0) || to != blocked, "blocked");
        super._update(from, to, amount);
    }
}

/// @dev Takes fees like the vault does.
contract VaultStub {
    mapping(address asset => uint256) public got;

    function depositFee(address asset, uint256 amount) external payable returns (uint256) {
        if (asset == address(0)) require(msg.value == amount, "value");
        else ERC20(asset).transferFrom(msg.sender, address(this), amount);
        got[asset] += amount;
        return amount;
    }
}

contract Refuses {
    receive() external payable {
        revert("no");
    }
}

contract BurnsGas {
    uint256 private spun;

    receive() external payable {
        while (true) ++spun;
    }
}

/// @dev A seller that tries to buy again while it is being paid.
contract Reenters {
    KraktNftMarket private immutable market;
    address private immutable art;
    bool public tried;
    bool public worked;

    constructor(KraktNftMarket market_, address art_) {
        (market, art) = (market_, art_);
    }

    function put(uint256 id, uint128 price) external {
        ERC721(art).approve(address(market), id);
        market.list(art, id, address(0), price, uint64(block.timestamp + 1 days));
    }

    receive() external payable {
        tried = true;
        (worked,) = address(market).call{value: 1 ether}(abi.encodeCall(market.buy, (art, 2, address(0), 1 ether)));
    }
}

contract NftMarketTest is Test {
    KraktNftMarket private market;
    VaultStub private vault;
    Art private art;
    Dollar private usd;
    Weth private weth;
    address private owner = makeAddr("owner");
    address private seller = makeAddr("seller");
    address private buyer = makeAddr("buyer");
    address private maker = makeAddr("maker");
    uint64 private until;

    function setUp() public {
        vault = new VaultStub();
        weth = new Weth();
        market = new KraktNftMarket(owner, KraktFeeVault(payable(address(vault))), address(weth));
        (art, usd) = (new Art(), new Dollar());
        art.mint(seller, 1);
        art.setRoyalty(maker, 500);
        vm.deal(buyer, 100 ether);
        usd.mint(buyer, 1_000e18);
        vm.prank(buyer);
        usd.approve(address(market), type(uint256).max);
        until = uint64(block.timestamp + 7 days);
    }

    function _list(address currency, uint128 price) private {
        vm.startPrank(seller);
        art.approve(address(market), 1);
        market.list(address(art), 1, currency, price, until);
        vm.stopPrank();
    }

    function _buy(address currency, uint256 price, uint256 value) private {
        vm.prank(buyer);
        market.buy{value: value}(address(art), 1, currency, price);
    }

    function test_ethIsDividedBetweenSellerCreatorAndKrakt() public {
        _list(address(0), 1 ether);
        assertTrue(market.isOpen(address(art), 1));
        assertEq(art.ownerOf(1), seller, "stays with the seller until sold");
        _buy(address(0), 1 ether, 1 ether);
        assertEq(art.ownerOf(1), buyer);
        assertEq(vault.got(address(0)), 0.01 ether);
        assertEq(maker.balance, 0.05 ether);
        assertEq(seller.balance, 0.94 ether);
        assertEq(address(market).balance, 0);
        assertFalse(market.isOpen(address(art), 1));
    }

    function test_tokensAreDividedTheSameWay() public {
        _list(address(usd), 100e18);
        _buy(address(usd), 100e18, 0);
        assertEq(vault.got(address(usd)), 1e18);
        assertEq(usd.balanceOf(maker), 5e18);
        assertEq(usd.balanceOf(seller), 94e18);
        assertEq(usd.balanceOf(address(market)), 0);
        assertEq(usd.allowance(address(market), address(vault)), 0);
    }

    function testFuzz_everyPartAddsUp(uint128 price, uint16 fee, uint16 most, uint16 asked) public {
        price = uint128(bound(price, 1, type(uint128).max));
        (fee, most, asked) = (uint16(bound(fee, 0, 1_000)), uint16(bound(most, 0, 5_000)), uint16(bound(asked, 0, 10_000)));
        art.setRoyalty(maker, asked);
        vm.prank(owner);
        market.setFees(fee, most);
        vm.deal(buyer, price);
        _list(address(0), price);
        _buy(address(0), price, price);
        assertEq(seller.balance + maker.balance + vault.got(address(0)), price);
        assertLe(maker.balance, uint256(price) * most / 10_000);
        assertEq(buyer.balance + address(market).balance, 0);
    }

    function test_onlyTheOwnerOfTheNftListsItAndOnlyWithAnApprovalForIt() public {
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.list(address(art), 1, address(0), 1, until);
        vm.startPrank(seller);
        vm.expectRevert(KraktNftMarket.NotApproved.selector);
        market.list(address(art), 1, address(0), 1, until);
        art.setApprovalForAll(address(market), true);
        vm.expectRevert(KraktNftMarket.NotApproved.selector);
        market.list(address(art), 1, address(0), 1, until);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.list(address(art), 1, address(0), 0, until);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.list(address(art), 1, address(0), 1, uint64(block.timestamp));
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.list(address(art), 1, makeAddr("no token"), 1, until);
    }

    function test_theBuyerPaysThePriceTheyAgreedToOrNothing() public {
        _list(address(0), 1 ether);
        vm.prank(seller);
        market.list(address(art), 1, address(0), 2 ether, until);
        vm.startPrank(buyer);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buy{value: 1 ether}(address(art), 1, address(0), 1 ether);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buy{value: 1 ether}(address(art), 1, address(0), 2 ether);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buy(address(art), 1, address(usd), 2 ether);
        vm.stopPrank();
        vm.prank(seller);
        market.list(address(art), 1, address(usd), 1 ether, until);
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buy{value: 1}(address(art), 1, address(usd), 1 ether);
    }

    function test_anOldListingNeverComesBack() public {
        _list(address(0), 1 ether);
        address friend = makeAddr("friend");
        vm.prank(seller);
        art.transferFrom(seller, friend, 1);
        assertFalse(market.isOpen(address(art), 1));
        vm.prank(friend);
        art.transferFrom(friend, seller, 1);
        assertFalse(market.isOpen(address(art), 1), "the approval ended with the first move");
        vm.prank(seller);
        art.approve(address(market), 1);
        assertFalse(market.isOpen(address(art), 1), "a new approval cannot revive a listing");
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        market.buy{value: 1 ether}(address(art), 1, address(0), 1 ether);
        // Burned and drawn again by the same person.
        _list(address(0), 1 ether);
        art.burn(1);
        assertFalse(market.isOpen(address(art), 1));
        art.mint(seller, 1);
        vm.prank(seller);
        art.approve(address(market), 1);
        assertFalse(market.isOpen(address(art), 1));
    }

    function test_changedOrRepeatedApprovalsRequireRelistingOnlyThatNft() public {
        _list(address(0), 1 ether);
        art.mint(seller, 2);
        vm.startPrank(seller);
        art.approve(address(market), 2);
        market.list(address(art), 2, address(0), 2 ether, until);
        art.approve(address(0), 1);
        art.approve(address(market), 1);
        assertFalse(market.isOpen(address(art), 1));
        market.list(address(art), 1, address(0), 1 ether, until);
        assertTrue(market.isOpen(address(art), 1));
        art.approve(address(market), 1);
        vm.stopPrank();
        assertFalse(market.isOpen(address(art), 1));
        assertTrue(market.isOpen(address(art), 2));

        KraktNftMarket.Order[] memory orders = new KraktNftMarket.Order[](2);
        orders[0] = _order(1, address(0), 1 ether);
        orders[1] = _order(2, address(0), 2 ether);
        vm.prank(buyer);
        assertEq(market.buyMany{value: 3 ether}(orders), 1);
        assertEq(buyer.balance, 98 ether);
        assertEq(art.ownerOf(1), seller);
        assertEq(art.ownerOf(2), buyer);
        vm.prank(seller);
        market.list(address(art), 1, address(0), 4 ether, until);
        _buy(address(0), 4 ether, 4 ether);
        assertEq(art.ownerOf(1), buyer);
    }

    function test_aNewApprovalDuringPaymentCancelsTheWholePurchase() public {
        address recipient = address(new ReapprovingSeller(art));
        art.mint(recipient, 2);
        vm.startPrank(recipient);
        art.approve(address(market), 2);
        market.list(address(art), 2, address(0), 1 ether, until);
        vm.stopPrank();
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        vm.prank(buyer);
        market.buy{value: 1 ether}(address(art), 2, address(0), 1 ether);
        assertTrue(market.isOpen(address(art), 2));
        assertEq(art.ownerOf(2), recipient);
        assertEq(buyer.balance, 100 ether);
        assertEq(vault.got(address(0)), 0);
    }

    function test_aListingEndsWithItsTimeAndWhenItIsTakenOff() public {
        _list(address(0), 1 ether);
        vm.warp(until + 1);
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        market.buy{value: 1 ether}(address(art), 1, address(0), 1 ether);
        until = uint64(block.timestamp + 1 days);
        _list(address(0), 1 ether);
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.unlist(address(art), 1);
        vm.prank(seller);
        market.unlist(address(art), 1);
        assertFalse(market.isOpen(address(art), 1));
        vm.prank(seller);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.unlist(address(art), 1);
    }

    function test_aRaisedFeeSparesTheListingsThereAreAndALowerOneHelpsThem() public {
        _list(address(0), 1 ether);
        vm.prank(owner);
        market.setFees(1_000, 1_000);
        _buy(address(0), 1 ether, 1 ether);
        assertEq(vault.got(address(0)), 0.01 ether);
        vm.prank(buyer);
        art.transferFrom(buyer, seller, 1);
        _list(address(0), 1 ether);
        vm.prank(owner);
        market.setFees(0, 0);
        uint256 before = maker.balance;
        _buy(address(0), 1 ether, 1 ether);
        assertEq(vault.got(address(0)), 0.01 ether, "no fee");
        assertEq(maker.balance, before, "no creator share");
    }

    function test_onlyTheOwnerSetsTheFeesWithinTheirLimits() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        market.setFees(0, 0);
        vm.startPrank(owner);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.setFees(1_001, 0);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.setFees(0, 5_001);
    }

    function test_aCreatorWhoCantBePaidNeverStopsASale() public {
        art.setRoyalty(address(new Refuses()), 500);
        _list(address(0), 1 ether);
        _buy(address(0), 1 ether, 1 ether);
        assertEq(seller.balance, 0.99 ether);
        art.setRoyalty(address(new BurnsGas()), 500);
        vm.prank(buyer);
        art.transferFrom(buyer, seller, 1);
        _list(address(0), 1 ether);
        vm.prank(buyer);
        market.buy{value: 1 ether, gas: 600_000}(address(art), 1, address(0), 1 ether);
        assertEq(seller.balance, 1.98 ether);
        art.setRoyalty(maker, 500);
        usd.setBlocked(maker);
        vm.prank(buyer);
        art.transferFrom(buyer, seller, 1);
        _list(address(usd), 100e18);
        _buy(address(usd), 100e18, 0);
        assertEq(usd.balanceOf(seller), 99e18);
    }

    function test_plainErc721CanAcceptOffersWithoutEscrowAndPaysNoRoyalty() public {
        PlainArt plain = new PlainArt();
        plain.mint(seller, 9);
        vm.prank(buyer);
        market.offer(address(plain), 9, address(usd), 100e18, until);
        vm.startPrank(seller);
        plain.approve(address(market), 9);
        vm.expectRevert(KraktNftMarket.UnsupportedListing.selector);
        market.list(address(plain), 9, address(0), 1 ether, until);
        assertFalse(market.isOpen(address(plain), 9));
        market.acceptOffer(address(plain), 9, false, buyer, address(usd), 100e18);
        vm.stopPrank();
        assertEq(plain.ownerOf(9), buyer);
        assertEq(usd.balanceOf(seller), 99e18);
    }

    function _escrow(address holder) private returns (PlainArt plain) {
        plain = new PlainArt();
        plain.mint(holder, 9);
        vm.startPrank(holder);
        plain.approve(address(market), 9);
        market.listEscrowed(address(plain), 9, address(0), 1 ether, until);
        vm.stopPrank();
        assertTrue(market.isEscrowed(address(plain), 9));
        assertTrue(market.isOpen(address(plain), 9));
        assertEq(plain.ownerOf(9), address(market.escrow()));
    }

    function test_escrowRequiresExplicitApprovalAndConsentAndRejectsUnsolicitedSafeTransfers() public {
        PlainArt plain = new PlainArt();
        plain.mint(seller, 9);
        KraktNftEscrow custody = market.escrow();
        vm.startPrank(seller);
        plain.setApprovalForAll(address(market), true);
        vm.expectRevert(KraktNftMarket.NotApproved.selector);
        market.listEscrowed(address(plain), 9, address(0), 1 ether, until);
        vm.expectRevert();
        plain.safeTransferFrom(seller, address(custody), 9);
        plain.approve(address(market), 9);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.listEscrowed(address(plain), 9, address(0), 0, until);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.UnsupportedListing.selector);
        market.listEscrowed(address(art), 1, address(0), 1 ether, until);
        vm.stopPrank();
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.listEscrowed(address(plain), 9, address(0), 1 ether, until);
        assertEq(plain.ownerOf(9), seller);
        assertFalse(market.isEscrowed(address(plain), 9));
        assertEq(art.ownerOf(1), seller);
    }

    function test_escrowRepriceAndBuyPaySellerOnceAndClearCustody() public {
        PlainArt plain = _escrow(seller);
        KraktNftEscrow custody = market.escrow();
        vm.startPrank(owner);
        vm.expectRevert(KraktNftEscrow.OnlyMarket.selector);
        custody.release(address(plain), 9, owner, false);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.unlist(address(plain), 9);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.listEscrowed(address(plain), 9, address(0), 1, until);
        vm.stopPrank();
        vm.prank(seller);
        market.listEscrowed(address(plain), 9, address(usd), 100e18, until);
        vm.startPrank(buyer);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buy{value: 1 ether}(address(plain), 9, address(0), 1 ether);
        market.buy(address(plain), 9, address(usd), 100e18);
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        market.buy(address(plain), 9, address(usd), 100e18);
        vm.stopPrank();
        assertFalse(market.isEscrowed(address(plain), 9));
        assertEq(plain.ownerOf(9), buyer);
        assertEq(usd.balanceOf(seller), 99e18);
        assertEq(vault.got(address(usd)), 1e18);
    }

    function test_escrowAndWalletListingsSettleTogether() public {
        PlainArt plain = _escrow(seller);
        _list(address(0), 1 ether);
        assertFalse(market.isEscrowed(address(art), 1));
        KraktNftMarket.Order[] memory orders = new KraktNftMarket.Order[](3);
        orders[0] = KraktNftMarket.Order(address(plain), 9, address(0), 1 ether);
        orders[1] = _order(1, address(0), 1 ether);
        orders[2] = orders[0];
        vm.prank(buyer);
        assertEq(market.buyMany{value: 3 ether}(orders), 2);
        assertEq(plain.ownerOf(9), buyer);
        assertEq(art.ownerOf(1), buyer);
        assertEq(seller.balance, 1.93 ether);
        assertEq(buyer.balance, 98 ether);
        assertEq(vault.got(address(0)), 0.02 ether);
    }

    function test_escrowOnlySellerCanAcceptTokenOrCollectionOffer() public {
        for (uint256 i; i < 2; ++i) {
            PlainArt plain = _escrow(seller);
            vm.prank(buyer);
            market.offer(address(plain), i == 0 ? 9 : type(uint256).max, address(usd), 100e18, until);
            vm.prank(maker);
            vm.expectRevert(KraktNftMarket.NotSeller.selector);
            market.acceptOffer(address(plain), 9, i == 1, buyer, address(usd), 100e18);
            vm.prank(seller);
            market.acceptOffer(address(plain), 9, i == 1, buyer, address(usd), 100e18);
            assertEq(plain.ownerOf(9), buyer);
            assertFalse(market.isEscrowed(address(plain), 9));
            assertFalse(market.isOpen(address(plain), 9));
        }
        assertEq(usd.balanceOf(seller), 198e18);
    }

    function test_expiredEscrowReturnsOnlyToOriginalSellerWithoutAReceiverCallback() public {
        address wallet = address(new Refuses());
        PlainArt plain = _escrow(wallet);
        vm.warp(until);
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        market.reclaimExpired(address(plain), 9);
        vm.warp(until + 1);
        assertFalse(market.isOpen(address(plain), 9));
        vm.prank(owner);
        market.setPaused(true);
        vm.prank(buyer);
        market.reclaimExpired(address(plain), 9);
        assertEq(plain.ownerOf(9), wallet);
        assertFalse(market.isEscrowed(address(plain), 9));
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        market.reclaimExpired(address(plain), 9);
    }

    function test_pauseStopsNewOrdersAndSalesButPreservesCancellationsAndReturns() public {
        PlainArt plain = _escrow(seller);
        _list(address(0), 1 ether);
        _offer(1, address(usd), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        market.setPaused(true);
        vm.prank(owner);
        market.setPaused(true);
        assertFalse(market.isOpen(address(art), 1));
        assertFalse(market.isOpen(address(plain), 9));
        vm.startPrank(seller);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.list(address(art), 1, address(0), 2 ether, until);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.listEscrowed(address(plain), 9, address(0), 2 ether, until);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        vm.stopPrank();
        vm.startPrank(buyer);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.offer(address(art), 1, address(usd), 200e18, until);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.buy{value: 1 ether}(address(art), 1, address(0), 1 ether);
        vm.expectRevert(KraktNftMarket.MarketPaused.selector);
        market.buyMany(new KraktNftMarket.Order[](0));
        market.cancelOffer(address(art), 1);
        vm.stopPrank();
        vm.prank(seller);
        market.unlist(address(plain), 9);
        assertEq(plain.ownerOf(9), seller);
        vm.prank(owner);
        market.setPaused(false);
        assertTrue(market.isOpen(address(art), 1));
        assertFalse(market.isOpen(address(plain), 9));
        _buy(address(0), 1 ether, 1 ether);
    }

    function test_aSellerCantBuyWhileBeingPaid() public {
        Reenters greedy = new Reenters(market, address(art));
        art.mint(address(greedy), 5);
        art.mint(address(greedy), 2);
        greedy.put(5, 1 ether);
        greedy.put(2, 1 ether);
        vm.deal(address(greedy), 5 ether);
        vm.prank(buyer);
        market.buy{value: 1 ether}(address(art), 5, address(0), 1 ether);
        assertTrue(greedy.tried());
        assertFalse(greedy.worked());
        assertTrue(market.isOpen(address(art), 2));
    }

    function _offer(uint256 id, address currency, uint128 price) private {
        vm.startPrank(buyer);
        if (currency == address(weth)) {
            weth.deposit{value: price}();
            weth.approve(address(market), price);
        }
        market.offer(address(art), id, currency, price, until);
        vm.stopPrank();
    }

    function _accept(uint256 id, bool any, address currency, uint256 price) private {
        vm.startPrank(seller);
        art.approve(address(market), id);
        market.acceptOffer(address(art), id, any, buyer, currency, price);
        vm.stopPrank();
    }

    function test_anOfferInWethPaysTheSellerInEth() public {
        _offer(1, address(weth), 1 ether);
        assertEq(weth.balanceOf(buyer), 1 ether, "stays with the buyer until accepted");
        vm.prank(seller);
        art.approve(address(market), 1);
        vm.expectEmit(address(market));
        emit KraktNftMarket.OfferAccepted(address(art), 1, buyer, 1);
        vm.expectEmit(address(market));
        emit KraktNftMarket.Bought(address(art), 1, buyer, seller, address(0), 1 ether, 0.01 ether, 0.05 ether, maker);
        vm.prank(seller);
        market.acceptOffer(address(art), 1, false, buyer, address(weth), 1 ether);
        assertEq(art.ownerOf(1), buyer);
        assertEq(seller.balance, 0.94 ether);
        assertEq(maker.balance, 0.05 ether);
        assertEq(vault.got(address(0)), 0.01 ether);
        assertEq(weth.balanceOf(buyer) + weth.balanceOf(address(market)) + address(market).balance, 0);
    }

    function test_anOfferForAnyNftIsAcceptedOnceAndInItsToken() public {
        art.mint(seller, 2);
        _offer(type(uint256).max, address(usd), 100e18);
        _accept(2, true, address(usd), 100e18);
        assertEq(art.ownerOf(2), buyer);
        assertEq(usd.balanceOf(seller), 94e18);
        assertEq(usd.balanceOf(maker), 5e18);
        assertEq(vault.got(address(usd)), 1e18);
        vm.startPrank(seller);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.acceptOffer(address(art), 1, true, buyer, address(usd), 100e18);
        vm.stopPrank();
    }

    function test_anOfferForOneNftIsNotForAnother() public {
        art.mint(seller, 2);
        _offer(2, address(usd), 100e18);
        vm.startPrank(seller);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.acceptOffer(address(art), 1, true, buyer, address(usd), 100e18);
    }

    function test_theSellerGetsThePriceTheyAgreedToOrNothing() public {
        _offer(1, address(usd), 100e18);
        _offer(1, address(usd), 50e18);
        vm.startPrank(seller);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(weth), 50e18);
        vm.stopPrank();
        // The money is gone by now: nothing moves.
        vm.prank(buyer);
        usd.transfer(maker, 1_000e18);
        vm.prank(seller);
        vm.expectRevert();
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 50e18);
        assertEq(art.ownerOf(1), seller);
    }

    function test_onlyTheOwnerOfTheNftAcceptsAndOnlyWithAnApproval() public {
        _offer(1, address(usd), 100e18);
        vm.prank(maker);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        vm.prank(seller);
        vm.expectRevert(KraktNftMarket.NotApproved.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        art.mint(buyer, 3);
        _offer(3, address(usd), 100e18);
        vm.startPrank(buyer);
        art.approve(address(market), 3);
        vm.expectRevert(KraktNftMarket.NotSeller.selector);
        market.acceptOffer(address(art), 3, false, buyer, address(usd), 100e18);
    }

    function test_anOfferEndsWithItsTimeAndWhenItIsTakenBack() public {
        _offer(1, address(usd), 100e18);
        vm.warp(until + 1);
        vm.startPrank(seller);
        art.approve(address(market), 1);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
        vm.stopPrank();
        until = uint64(block.timestamp + 1 days);
        _offer(1, address(usd), 100e18);
        vm.prank(seller);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.cancelOffer(address(art), 1);
        vm.prank(buyer);
        market.cancelOffer(address(art), 1);
        vm.prank(seller);
        vm.expectRevert(KraktNftMarket.NoOffer.selector);
        market.acceptOffer(address(art), 1, false, buyer, address(usd), 100e18);
    }

    function test_anOfferNeedsAPriceATimeAndATokenAndAcceptingEndsTheListing() public {
        vm.startPrank(buyer);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.offer(address(art), 1, address(usd), 0, until);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.offer(address(art), 1, address(usd), 1, uint64(block.timestamp));
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.offer(address(art), 1, address(0), 1, until);
        vm.expectRevert(KraktNftMarket.InvalidValue.selector);
        market.offer(makeAddr("no collection"), 1, address(usd), 1, until);
        vm.stopPrank();
        _list(address(0), 5 ether);
        _offer(1, address(usd), 100e18);
        _accept(1, false, address(usd), 100e18);
        (address listed,,,,) = market.listings(address(art), 1);
        assertEq(listed, address(0));
    }

    function test_aRaisedFeeSparesTheOffersThereAre() public {
        _offer(1, address(usd), 100e18);
        vm.prank(owner);
        market.setFees(1_000, 1_000);
        _accept(1, false, address(usd), 100e18);
        assertEq(vault.got(address(usd)), 1e18);
    }

    function testFuzz_everyPartOfAnOfferAddsUp(uint96 price, uint16 fee, uint16 most, uint16 asked) public {
        price = uint96(bound(price, 1, type(uint96).max));
        (fee, most, asked) = (uint16(bound(fee, 0, 1_000)), uint16(bound(most, 0, 5_000)), uint16(bound(asked, 0, 10_000)));
        art.setRoyalty(maker, asked);
        vm.prank(owner);
        market.setFees(fee, most);
        vm.deal(buyer, price);
        _offer(1, address(weth), price);
        _accept(1, false, address(weth), price);
        assertEq(seller.balance + maker.balance + vault.got(address(0)), price);
        assertEq(address(market).balance + weth.balanceOf(address(market)) + weth.balanceOf(buyer), 0);
    }

    function test_nobodySendsEthToTheMarketByMistake() public {
        vm.prank(buyer);
        (bool sent,) = address(market).call{value: 1}("");
        assertFalse(sent);
    }

    function _order(uint256 id, address currency, uint256 price) private view returns (KraktNftMarket.Order memory) {
        return KraktNftMarket.Order(address(art), id, currency, price);
    }

    function test_severalAreBoughtAtOnceAndGoneOnesAreLeftOut() public {
        art.mint(seller, 2);
        art.mint(seller, 3);
        art.mint(seller, 4);
        vm.startPrank(seller);
        for (uint256 id = 1; id < 5; ++id) {
            art.approve(address(market), id);
        }
        market.list(address(art), 1, address(0), 1 ether, until);
        market.list(address(art), 2, address(usd), 100e18, until);
        market.list(address(art), 3, address(0), 3 ether, until);
        market.list(address(art), 4, address(0), 2 ether, until);
        market.unlist(address(art), 4);
        vm.stopPrank();
        KraktNftMarket.Order[] memory orders = new KraktNftMarket.Order[](5);
        orders[0] = _order(1, address(0), 1 ether);
        orders[1] = _order(2, address(usd), 100e18);
        orders[2] = _order(3, address(0), 2 ether);
        orders[3] = _order(4, address(0), 2 ether);
        orders[4] = orders[0];
        vm.prank(buyer);
        assertEq(market.buyMany{value: 6 ether}(orders), 2);
        assertEq(art.ownerOf(1), buyer);
        assertEq(art.ownerOf(2), buyer);
        assertEq(art.ownerOf(3), seller, "costs more by now");
        assertEq(buyer.balance, 99 ether, "the rest came back");
        assertEq(seller.balance, 0.94 ether);
        assertEq(usd.balanceOf(seller), 94e18);
        assertEq(address(market).balance, 0);
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NothingBought.selector);
        market.buyMany{value: 6 ether}(orders);
    }

    function test_severalCantBeBoughtWithTooLittleEth() public {
        art.mint(seller, 2);
        vm.startPrank(seller);
        art.approve(address(market), 2);
        market.list(address(art), 2, address(0), 1 ether, until);
        vm.stopPrank();
        _list(address(0), 1 ether);
        KraktNftMarket.Order[] memory orders = new KraktNftMarket.Order[](2);
        (orders[0], orders[1]) = (_order(1, address(0), 1 ether), _order(2, address(0), 1 ether));
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.PriceChanged.selector);
        market.buyMany{value: 1.5 ether}(orders);
    }
}

/// @dev Exercise both collection implementations as clones, including a reusable token ID.
contract NftListingNonceTest is Test {
    KraktNftMarket private market;
    address private seller = makeAddr("seller");

    function setUp() public {
        market = new KraktNftMarket(address(this), KraktFeeVault(payable(address(new VaultStub()))), address(0));
    }

    function _list(ListingNonce art) private {
        assertTrue(art.supportsInterface(type(IListingNonce).interfaceId));
        vm.startPrank(seller);
        art.approve(address(market), 1);
        market.list(address(art), 1, address(0), 1 ether, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        assertTrue(market.isOpen(address(art), 1));
    }

    function test_redrawingTheSameIdRequiresANewListing() public {
        KraktCollection art = KraktCollection(Clones.clone(address(new KraktCollection())));
        KraktCollection.Settings memory settings;
        settings.name = "Art";
        settings.symbol = "ART";
        settings.baseURI = "ipfs://art/";
        settings.supply = 1;
        art.initialize(settings);
        assertEq(art.draw(seller, 0), 1);
        _list(art);
        uint256 nonce = art.listingNonce(1);
        art.takeBack(1, false);
        assertEq(art.draw(seller, 0), 1);
        vm.prank(seller);
        art.approve(address(market), 1);
        assertGt(art.listingNonce(1), nonce);
        assertFalse(market.isOpen(address(art), 1));
        _list(art);
    }

    function test_bothDualEditionsInvalidateListingsAfterReapproval() public {
        address implementation = address(new KraktDualEdition());
        for (uint256 i; i < 2; ++i) {
            KraktDualEdition art = KraktDualEdition(Clones.clone(implementation));
            art.initialize("Dual", "DUAL", i == 1, 0, address(0));
            art.issue(seller, 1, 1);
            _list(art);
            vm.prank(seller);
            art.approve(address(market), 1);
            assertFalse(market.isOpen(address(art), 1));
            _list(art);
        }
    }
}
