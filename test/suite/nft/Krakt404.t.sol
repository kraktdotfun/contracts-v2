// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {Krakt404Cards} from "../../../src/nft/Krakt404Cards.sol";
import {Krakt404Nft} from "../../../src/nft/Krakt404Nft.sol";
import {OrderQueue} from "../../../src/nft/OrderQueue.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {Krakt404Token} from "../../../src/tokens/Krakt404Token.sol";
import {NftBase} from "./Nfts.t.sol";

/// @dev A quote its issuer can freeze: no transfer and no balance works then.
contract FreezableQuote is ERC20("Freezable", "FRZ") {
    bool private _frozen;

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function freeze(bool frozen) external {
        _frozen = frozen;
    }

    function balanceOf(address account) public view override returns (uint256) {
        require(!_frozen, "frozen");
        return super.balanceOf(account);
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!_frozen, "frozen");
        super._update(from, to, value);
    }
}

abstract contract Krakt404Base is NftBase {
    uint256 internal constant UNIT = 1_000_000 ether;
    bytes32 private constant MOVED = keccak256("Transfer(address,address,uint256)");

    Krakt404Token internal coin;
    Krakt404Cards internal cards;
    Krakt404Nft internal tool;
    KraktCollection internal art;
    KraktProjectModule internal module;
    /// @dev Cards as a wallet app counts them, from the events alone.
    mapping(uint256 id => address) internal seen;
    mapping(address => uint256) internal seenCount;
    /// @dev Whether the next launch burns the coins of a kept card instead of allowing the way back.
    bool internal burns;

    function _rules(uint256 unit) internal view returns (KraktCoinNft.Rules memory) {
        return KraktCoinNft.Rules(uint128(unit), burns, !burns, burns ? 0 : 200);
    }

    function _config404(uint16 fee, uint256 unit, uint16 toNfts) internal view returns (KraktFactory.LaunchConfig memory c) {
        uint16 rest = 10_000 - toNfts;
        address[] memory wallets = new address[](rest == 0 ? 0 : 1);
        uint16[] memory shares = new uint16[](rest == 0 ? 0 : 1);
        if (rest != 0) (wallets[0], shares[0]) = (creatorWallet, rest);
        c = _cfg(
            fee,
            abi.encode(
                KraktProjectModule.ProjectConfig(
                    fee == 0 ? 0 : 10_000,
                    0,
                    bytes32(0),
                    fee == 0 ? new address[](0) : wallets,
                    fee == 0 ? new uint16[](0) : shares,
                    [uint16(0), 0, toNfts],
                    abi.encode(_settings(1_000), _rules(unit))
                )
            )
        );
        if (fee == 0) c.moduleConfig = _noFeeConfig(unit);
        c.typeId = TypeIds.KRAKT_404;
    }

    function _noFeeConfig(uint256 unit) private view returns (bytes memory) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        return abi.encode(
            KraktProjectModule.ProjectConfig(
                10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], abi.encode(_settings(1_000), _rules(unit))
            )
        );
    }

    function _use(address token) internal {
        coin = Krakt404Token(token);
        cards = coin.cards();
        module = KraktProjectModule(payable(d.marketCore.market(token).module));
        tool = Krakt404Nft(payable(module.tools(2)));
        art = tool.collection();
    }

    function _launch404(string memory symbol, uint16 fee, uint256 unit) internal {
        _use(_launch(creator, symbol, _config404(fee, unit, fee == 0 ? 0 : 5_000)));
        _pastLaunchLimits();
    }

    /// @dev Coins straight from the pool manager, so a test can pick exact amounts.
    function _give(address to, uint256 amount) internal {
        vm.prank(address(manager));
        coin.transfer(to, amount);
    }

    /// @dev Follows the card events like a wallet app and fails on any that make no sense.
    function _follow() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(cards) || logs[i].topics[0] != MOVED) continue;
            address from = address(uint160(uint256(logs[i].topics[1])));
            address to = address(uint160(uint256(logs[i].topics[2])));
            uint256 id = uint256(logs[i].topics[3]);
            assertEq(seen[id], from, "a card leaves the wallet that has it");
            if (from != address(0)) --seenCount[from];
            if (to != address(0)) ++seenCount[to];
            seen[id] = to;
        }
    }

    function _expected(address who) internal view returns (uint256 shown) {
        shown = coin.balanceOf(who) / coin.unit();
        if (shown > cards.MAX_SHOWN()) shown = cards.MAX_SHOWN();
    }

    function _check(address who) internal view {
        uint256 shown = _expected(who);
        assertEq(cards.balanceOf(who), shown, "cards match the coins");
        assertEq(seenCount[who], shown, "events match the coins");
        for (uint256 n = 1; n <= shown; ++n) {
            assertEq(cards.ownerOf(cards.idOf(who, n)), who);
            assertEq(seen[cards.idOf(who, n)], who);
        }
    }

    function _keepOne(address who) internal returns (uint256 id) {
        uint256 fee = tool.orderFee(1);
        vm.startPrank(who);
        coin.approve(address(tool), UNIT);
        tool.order{value: fee}(1);
        vm.stopPrank();
        entropy.deliver(entropy.last(), keccak256(abi.encode("k", entropy.last())));
        return _firstOf404(who);
    }

    function _firstOf404(address who) internal view returns (uint256) {
        for (uint256 id = 1; id <= art.maxSupply(); ++id) {
            try art.ownerOf(id) returns (address holder) {
                if (holder == who) return id;
            } catch {}
        }
        revert("holds none");
    }
}

/// @dev A contract that can hold coins.
contract Vault {}

contract Krakt404Test is Krakt404Base {
    function setUp() public override {
        super.setUp();
        vm.recordLogs();
        _launch404("CARD", 100, UNIT);
    }

    function test_buyingAFullUnitShowsACardAndSellingTakesItAway() public {
        uint256 bought = _buy(address(coin), alice, 0.0001 ether);
        assertLt(bought, UNIT);
        _follow();
        _check(alice);
        assertEq(cards.balanceOf(alice), 0, "less than a unit is no card");

        while (coin.balanceOf(alice) < 3 * UNIT) _buy(address(coin), alice, 0.005 ether);
        _follow();
        _check(alice);
        assertGe(cards.balanceOf(alice), 3);

        _next();
        _sell(address(coin), alice, coin.balanceOf(alice) - 2 * UNIT + 1);
        _follow();
        _check(alice);
        assertEq(cards.balanceOf(alice), 1, "one coin below two units leaves one card");
        _next();
        _sell(address(coin), alice, coin.balanceOf(alice));
        _follow();
        _check(alice);
        assertEq(cards.balanceOf(alice), 0);
    }

    function test_tradesThroughAnotherRouterWorkTheSame() public {
        _swapBuy(address(coin), alice, 0.05 ether);
        _follow();
        _check(alice);
        assertGt(cards.balanceOf(alice), 0);
        _next();
        _swapSell(address(coin), alice, coin.balanceOf(alice));
        _follow();
        _check(alice);
    }

    function test_onlyTwentyCardsAreShownAndHugeTransfersStillWork() public {
        _give(alice, 400 * UNIT);
        _give(bob, 0.5 ether);
        _follow();
        _check(alice);
        assertEq(cards.balanceOf(alice), 20);
        vm.prank(alice);
        coin.transfer(bob, 350 * UNIT);
        _follow();
        _check(alice);
        _check(bob);
        assertEq(cards.balanceOf(alice), 20, "still fifty units left");
        vm.prank(alice);
        uint256 before = gasleft();
        coin.transfer(carol, 50 * UNIT);
        uint256 used = before - gasleft();
        assertLt(used, 180_000, "the largest change of cards");
        _follow();
        _check(alice);
        _check(carol);
    }

    function test_aTransferToOneselfChangesNothing() public {
        _give(alice, 3 * UNIT);
        _follow();
        vm.prank(alice);
        coin.transfer(alice, 2 * UNIT);
        _follow();
        _check(alice);
    }

    function test_contractsShowNoCardsAndDelegatedWalletsDo() public {
        address vault = address(new Vault());
        _give(vault, 5 * UNIT);
        address dead = 0x000000000000000000000000000000000000dEaD;
        _give(dead, 5 * UNIT);
        address[7] memory none =
            [vault, dead, address(manager), address(d.router), address(d.hook), address(tool), address(0)];
        for (uint256 i; i < none.length; ++i) {
            assertEq(cards.balanceOf(none[i]), 0);
        }
        address wallet = makeAddr("delegated");
        vm.etch(wallet, abi.encodePacked(hex"ef0100", vault));
        _give(wallet, 2 * UNIT);
        _follow();
        _check(wallet);
        assertEq(cards.balanceOf(wallet), 2);
        address odd = makeAddr("23 bytes of other code");
        vm.etch(odd, new bytes(23));
        _give(odd, 2 * UNIT);
        assertEq(cards.balanceOf(odd), 0);
        _follow();
        assertEq(seenCount[vault] + seenCount[dead] + seenCount[odd], 0);
    }

    function test_cardsCannotBeMovedOrApproved() public {
        _give(alice, UNIT);
        uint256 id = cards.idOf(alice, 1);
        vm.startPrank(alice);
        vm.expectRevert(Krakt404Cards.CardsFollowTheCoins.selector);
        cards.transferFrom(alice, bob, id);
        vm.expectRevert(Krakt404Cards.CardsFollowTheCoins.selector);
        cards.safeTransferFrom(alice, bob, id);
        vm.expectRevert(Krakt404Cards.CardsFollowTheCoins.selector);
        cards.safeTransferFrom(alice, bob, id, "");
        vm.expectRevert(Krakt404Cards.CardsFollowTheCoins.selector);
        cards.approve(bob, id);
        vm.expectRevert(Krakt404Cards.CardsFollowTheCoins.selector);
        cards.setApprovalForAll(bob, true);
        vm.stopPrank();
        assertEq(cards.getApproved(id), address(0));
        assertFalse(cards.isApprovedForAll(alice, bob));
        assertTrue(cards.locked(id));
        assertEq(cards.tokenURI(id), "ipfs://collection");
        assertEq(cards.name(), "Art cards");
        assertTrue(cards.supportsInterface(0x80ac58cd) && cards.supportsInterface(0xb45a3c0e));
    }

    function testFuzz_onlyTheExactIdNamesACard(uint256 id) public {
        _give(alice, 3 * UNIT);
        if (id >> 96 == uint160(alice) && uint96(id) >= 1 && uint96(id) <= 3) return;
        vm.expectRevert(abi.encodeWithSelector(Krakt404Cards.NoSuchCard.selector, id));
        cards.ownerOf(id);
    }

    function test_idsWithExtraBitsAreNoCards() public {
        _give(alice, 3 * UNIT);
        uint256[4] memory wrong = [cards.idOf(alice, 0), cards.idOf(alice, 4), cards.idOf(alice, 1) | 1 << 255, cards.idOf(alice, 1) | 1 << 95];
        for (uint256 i; i < wrong.length; ++i) {
            if (address(uint160(wrong[i] >> 96)) == alice && uint96(wrong[i]) == 1) continue;
            vm.expectRevert(abi.encodeWithSelector(Krakt404Cards.NoSuchCard.selector, wrong[i]));
            cards.ownerOf(wrong[i]);
        }
    }

    function test_nobodyCanFakeEventsOrOpenTheCardsAgain() public {
        vm.startPrank(alice);
        vm.expectRevert(Krakt404Cards.NotAllowed.selector);
        cards.moved(address(0), 0, 0, alice, 0, 1);
        vm.expectRevert(Krakt404Cards.NotAllowed.selector);
        cards.open(art, 1);
        vm.expectRevert(Krakt404Token.NotAllowed.selector);
        coin.setUnit(1);
        vm.expectRevert();
        coin.initialize(alice, 1 ether, cards);
        vm.stopPrank();
        vm.prank(address(tool));
        vm.expectRevert(Krakt404Cards.NotAllowed.selector);
        cards.open(art, 1);
        vm.prank(address(cards));
        vm.expectRevert(Krakt404Token.NotAllowed.selector);
        coin.setUnit(1);
    }

    function test_keepWithASignatureTurnsACardIntoAnNftAndBack() public {
        (address user, uint256 key) = makeAddrAndKey("signer");
        vm.deal(user, 1 ether);
        _give(user, 2 * UNIT);
        _follow();
        assertEq(cards.balanceOf(user), 2);
        uint256 deadline = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) = _permit(key, user, 2 * UNIT, deadline);
        // Handing the signature in first stops nothing.
        vm.prank(bob);
        coin.permit(user, address(tool), 2 * UNIT, deadline, v, r, s);
        uint256 fee = tool.orderFee(2);
        vm.prank(user);
        tool.keep{value: fee}(2, deadline, v, r, s);
        _follow();
        _check(user);
        assertEq(cards.balanceOf(user), 0, "the cards went with the coins");
        assertEq(art.balanceOf(user), 0, "and the NFTs are on their way");
        entropy.deliver(entropy.last(), keccak256("art"));
        assertEq(art.balanceOf(user), 2);
        assertEq(coin.balanceOf(address(tool)), 2 * UNIT);

        uint256 id = _firstOf404(user);
        vm.prank(user);
        assertEq(tool.undo(id, user), UNIT * 98 / 100);
        _follow();
        _check(user);
        assertEq(cards.balanceOf(user), 0, "the 2% fee leaves less than a unit");
    }

    function test_keepRefusesAWrongSignatureAndWrongCounts() public {
        (address user,) = makeAddrAndKey("signer");
        (, uint256 other) = makeAddrAndKey("other");
        vm.deal(user, 1 ether);
        _give(user, 20 * UNIT);
        uint256 deadline = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) = _permit(other, user, UNIT, deadline);
        uint256 fee = tool.orderFee(1);
        vm.startPrank(user);
        vm.expectRevert();
        tool.keep{value: fee}(1, deadline, v, r, s);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        tool.keep{value: fee}(0, deadline, v, r, s);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        tool.keep{value: fee}(11, deadline, v, r, s);
        vm.stopPrank();
        assertEq(coin.balanceOf(user), 20 * UNIT);
    }

    function test_aMissingRandomNumberGivesTheCardBack() public {
        _give(alice, UNIT);
        uint256 fee = tool.orderFee(1);
        vm.startPrank(alice);
        coin.approve(address(tool), UNIT);
        bytes32 request = tool.order{value: fee}(1);
        vm.stopPrank();
        _follow();
        assertEq(cards.balanceOf(alice), 0);
        _skip(1 days);
        tool.callOff(request);
        _follow();
        _check(alice);
        assertEq(cards.balanceOf(alice), 1);
    }

    function test_keptNftsEarnFromTradesAndCardsDoNot() public {
        _give(alice, UNIT);
        _give(bob, UNIT);
        uint256 id = _keepOne(alice);
        for (uint256 i; i < 10; ++i) {
            uint256 bought = _buy(address(coin), carol, 5 ether);
            _next();
            _sell(address(coin), carol, bought);
            _next();
        }
        _skip(8 days);
        assertGt(tool.claimable(id), 0);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256 before = alice.balance;
        uint256 cardHolder = bob.balance;
        tool.claim(ids);
        assertGt(alice.balance, before);
        assertEq(bob.balance, cardHolder);
        assertEq(coin.streams(), 0, "nothing is owed for a card");
    }

    function test_keepingACardOfABurnCoinBurnsItsCoinsForGood() public {
        burns = true;
        _launch404("BURN", 100, UNIT);
        while (coin.balanceOf(alice) < 2 * UNIT) _buy(address(coin), alice, 0.005 ether);
        _follow();
        _check(alice);
        uint256 held = coin.balanceOf(alice);
        uint256 supply = coin.totalSupply();
        uint256 fee = tool.orderFee(1);
        vm.startPrank(alice);
        coin.approve(address(tool), UNIT);
        tool.order{value: fee}(1);
        vm.stopPrank();
        assertEq(coin.totalSupply(), supply, "nothing burns before the NFT is there");
        entropy.deliver(entropy.last(), keccak256("burn"));
        _follow();
        _check(alice);
        assertEq(art.balanceOf(alice), 1);
        assertEq(coin.balanceOf(alice), held - UNIT);
        assertEq(coin.totalSupply(), supply - UNIT, "one unit is gone for good");
        assertEq(coin.balanceOf(address(tool)), 0);

        uint256 id = _firstOf404(alice);
        vm.startPrank(alice);
        vm.expectRevert(KraktCoinNft.UndoNotAllowed.selector);
        tool.undo(id, alice);
        vm.expectRevert(KraktCoinNft.UndoNotAllowed.selector);
        tool.undoWithoutFees(id, alice);
        vm.stopPrank();

        for (uint256 i; i < 10; ++i) {
            uint256 bought = _buy(address(coin), carol, 5 ether);
            _next();
            _sell(address(coin), carol, bought);
            _next();
        }
        _skip(8 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256 before = alice.balance;
        tool.claim(ids);
        assertGt(alice.balance, before, "a burned card's NFT earns from trades");
        vm.prank(alice);
        art.transferFrom(alice, bob, id);
        assertEq(art.ownerOf(id), bob, "and can be sold");
    }

    function test_aMissingRandomNumberBurnsNothing() public {
        burns = true;
        _launch404("BURN", 100, UNIT);
        _give(alice, UNIT);
        uint256 supply = coin.totalSupply();
        uint256 fee = tool.orderFee(1);
        vm.startPrank(alice);
        coin.approve(address(tool), UNIT);
        bytes32 request = tool.order{value: fee}(1);
        vm.stopPrank();
        _skip(1 days);
        tool.callOff(request);
        _follow();
        _check(alice);
        assertEq(coin.balanceOf(alice), UNIT);
        assertEq(coin.totalSupply(), supply);
    }

    function test_aCoinWithoutACreatorFeeHasCardsToo() public {
        _launch404("FREE", 0, UNIT);
        _buy(address(coin), alice, 0.05 ether);
        _follow();
        _check(alice);
        assertGt(cards.balanceOf(alice), 0);
        _keepOne(alice);
        assertEq(art.balanceOf(alice), 1);
    }

    function test_theCreatorsFirstBuyShowsCardsUnlessItIsLocked() public {
        KraktFactory.LaunchConfig memory config = _config404(100, UNIT, 5_000);
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy{value: 0.05 ether}(_token("FB1"), config, 0.05 ether, 1, block.timestamp, address(0));
        _use(token);
        _follow();
        _check(creator);
        assertGt(cards.balanceOf(creator), 0);

        config.lockDuration = 30 days;
        vm.prank(creator);
        (token,,) = d.router.launchAndBuy{value: 0.05 ether}(_token("FB2"), config, 0.05 ether, 1, block.timestamp, address(0));
        _use(token);
        address box = d.creatorLock.boxFor(token);
        assertGt(coin.balanceOf(box), UNIT);
        assertEq(cards.balanceOf(box) + cards.balanceOf(creator), 0);
    }

    function test_theCoinsComeOutWhenTheQuoteIsFrozen() public {
        FreezableQuote quote = new FreezableQuote();
        quote.mint(alice, 1_000_000 ether);
        quote.mint(bob, 1_000_000 ether);
        KraktFactory.LaunchConfig memory config = _config404(300, UNIT, 5_000);
        (config.quote, config.quotePrice) = (address(quote), abi.encode(uint256(2_800 ether)));
        _use(_launch(creator, "ICE", config));
        _pastLaunchLimits();
        _give(alice, UNIT);
        _give(bob, UNIT);
        uint256 id = _keepOne(alice);
        uint256 other = _keepOne(bob);
        for (uint256 i; i < 10; ++i) {
            uint256 bought = _buy(address(coin), bob, 5_000 ether);
            _next();
            _sell(address(coin), bob, bought);
            _next();
        }
        tool.sync();
        _skip(3 days);
        uint256 lost = tool.claimable(id);
        assertGt(lost, 0);

        quote.freeze(true);
        vm.prank(alice);
        vm.expectRevert();
        tool.undo(id, alice);
        vm.prank(bob);
        vm.expectRevert(KraktCoinNft.NotHolder.selector);
        tool.undoWithoutFees(id, bob);
        uint256 before = coin.balanceOf(alice);
        vm.prank(alice);
        assertEq(tool.undoWithoutFees(id, alice), UNIT * 98 / 100);
        assertEq(coin.balanceOf(alice) - before, UNIT * 98 / 100);
        assertEq(tool.claimable(id), 0);

        // Once the quote works again, everything goes to the NFT that is left.
        quote.freeze(false);
        uint256 held = quote.balanceOf(address(tool));
        _skip(8 days);
        tool.sync();
        _skip(8 days);
        assertApproxEqAbs(tool.claimable(other), held, 1e6, "nothing given up is stuck");
        uint256[] memory ids = new uint256[](1);
        ids[0] = other;
        tool.claim(ids);
    }

    function test_theAddressOfASaltedLaunchCanBeKnownBefore() public {
        KraktFactory.LaunchConfig memory config = _config404(100, UNIT, 5_000);
        config.salt = keccak256("salt");
        address predicted = d.factory.predictToken(creator, _token("SALT"), config);
        assertEq(_launch(creator, "SALT", config), predicted);
    }

    /// forge-config: default.fuzz.runs = 200
    function testFuzz_cardsAlwaysMatchTheCoins(uint256 seed) public {
        address[4] memory who = [alice, bob, carol, address(new Vault())];
        // The pool can only take back what it sold, and `_give` is not a sale.
        uint256 sold;
        for (uint256 i; i < 14; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address from = who[seed % 4];
            address to = who[(seed >> 8) % 4];
            uint256 kind = (seed >> 16) % 5;
            uint256 amount = (seed >> 32) % (60 * UNIT);
            if ((seed >> 24) % 3 == 0) amount = amount / UNIT * UNIT;
            if (kind == 0) _give(to, amount % (20 * UNIT));
            if (kind == 1 && from != who[3]) sold += _buy(address(coin), from, 0.0001 ether + amount % 0.2 ether);
            if (kind == 2) {
                uint256 held = coin.balanceOf(from);
                vm.prank(from);
                coin.transfer(to, amount > held ? held : amount);
            }
            if (kind == 3 && from != who[3]) {
                uint256 most = coin.balanceOf(from) < sold ? coin.balanceOf(from) : sold;
                if (most > 1 ether) {
                    uint256 selling = 1 ether + amount % (most - 1 ether + 1);
                    _sell(address(coin), from, selling);
                    sold -= selling;
                }
            }
            if (kind == 4) {
                uint256 held = coin.balanceOf(from);
                vm.prank(from);
                coin.burn(amount > held ? held : amount);
            }
            _next();
            _follow();
            for (uint256 j; j < 3; ++j) {
                _check(who[j]);
            }
            assertEq(cards.balanceOf(who[3]) + seenCount[who[3]], 0);
        }
    }

    function _permit(uint256 key, address holder, uint256 value, uint256 deadline) internal view returns (uint8, bytes32, bytes32) {
        bytes32 hash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                holder, address(tool), value, coin.nonces(holder), deadline
            )
        );
        return vm.sign(key, keccak256(abi.encodePacked("\x19\x01", coin.DOMAIN_SEPARATOR(), hash)));
    }
}

/// @dev Run with `--isolate -vv`: the same trades on a coin with NFTs and on a Krakt 404 coin, each as its own transaction.
contract Krakt404GasTest is Krakt404Base {
    function _measure(string memory label) private {
        vm.prank(address(manager));
        coin.transfer(bob, 1);
        _next();
        _line(label, "first buy, below one card", _gasBuy(alice, 0.0001 ether));
        _line(label, "buy again, below one card", _gasBuy(alice, 0.0001 ether));
        _give(alice, UNIT - 1 ether - coin.balanceOf(alice));
        _next();
        _line(label, "buy again, one card appears", _gasBuy(alice, 0.0001 ether));
        vm.prank(alice);
        coin.approve(address(d.router), type(uint256).max);
        _next();
        uint256 amount = coin.balanceOf(alice) - UNIT + 1;
        vm.prank(alice);
        d.router.sellExactInput(address(coin), amount, 1, alice, block.timestamp);
        _line(label, "sell, one card goes", vm.lastCallGas().gasTotalUsed);
        _give(alice, 60 * UNIT - coin.balanceOf(alice));
        vm.prank(alice);
        coin.transfer(carol, 60 * UNIT);
        _line(label, "send 60 units to a new wallet", vm.lastCallGas().gasTotalUsed);
    }

    function _gasBuy(address who, uint256 amount) private returns (uint256 used) {
        vm.prank(who);
        d.router.buyExactInput{value: amount}(address(coin), amount, 1, who, block.timestamp, address(0));
        used = vm.lastCallGas().gasTotalUsed;
        _next();
    }

    function _line(string memory label, string memory what, uint256 used) private pure {
        console2.log(string.concat(label, ": ", what), used);
    }

    function test_gas() public {
        KraktFactory.LaunchConfig memory config = _config404(100, UNIT, 5_000);
        config.typeId = TypeIds.COIN_NFT;
        vm.prank(creator);
        (address token,) = d.factory.launch(_token("OLD"), config);
        _line("Coin with NFTs", "launch", vm.lastCallGas().gasTotalUsed);
        coin = Krakt404Token(token);
        _pastLaunchLimits();
        _measure("Coin with NFTs");
        config.typeId = TypeIds.KRAKT_404;
        vm.prank(creator);
        (token,) = d.factory.launch(_token("NEW"), config);
        _line("Krakt 404", "launch", vm.lastCallGas().gasTotalUsed);
        coin = Krakt404Token(token);
        _pastLaunchLimits();
        _measure("Krakt 404");
    }
}
