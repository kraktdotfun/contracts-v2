// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {KraktDrop} from "../../../src/nft/KraktDrop.sol";
import {KraktDropFactory} from "../../../src/nft/KraktDropFactory.sol";
import {OrderQueue} from "../../../src/nft/OrderQueue.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {EntropyUser} from "../../../src/project/EntropyUser.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {ToolClone} from "../../../src/project/PoolTool.sol";
import {KraktBase} from "../KraktBase.sol";
import {TestEntropy} from "../project/ProjectTools.t.sol";

abstract contract NftBase is KraktBase {
    TestEntropy internal entropy;

    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        entropy = new TestEntropy();
        config.entropy = address(entropy);
    }

    /// @dev Three rarity levels weighing 1, 3 and 10, with a 5% royalty.
    function _settings(uint32 supply) internal view returns (KraktCollection.Settings memory s) {
        s.name = "Art";
        s.symbol = "ART";
        s.baseURI = "ipfs://folder/";
        s.contractURI = "ipfs://collection";
        (s.supply, s.royaltyBps, s.royaltyReceiver) = (supply, 500, creatorWallet);
        s.tierEnds = new uint32[](3);
        s.tierWeights = new uint16[](3);
        (s.tierEnds[0], s.tierEnds[1], s.tierEnds[2]) = (supply - 4, supply - 1, supply);
        (s.tierWeights[0], s.tierWeights[1], s.tierWeights[2]) = (1, 3, 10);
    }
}

/// @dev Launches of coins with NFTs, orders and their delivery.
abstract contract CoinNftBase is NftBase {
    uint128 internal constant COINS = 1_000_000 ether;

    function _data(KraktCollection.Settings memory s, KraktCoinNft.Rules memory r, uint16 toHolders)
        internal
        view
        returns (bytes memory)
    {
        uint16 rest = 10_000 - toHolders;
        address[] memory wallets = new address[](rest == 0 ? 0 : 1);
        uint16[] memory shares = new uint16[](rest == 0 ? 0 : 1);
        if (rest != 0) (wallets[0], shares[0]) = (creatorWallet, rest);
        return abi.encode(
            KraktProjectModule.ProjectConfig(
                10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, toHolders], abi.encode(s, r)
            )
        );
    }

    function _launchNft(string memory symbol, address quote, KraktCoinNft.Rules memory r, uint16 toHolders)
        internal
        returns (address token, KraktCoinNft nfts, KraktCollection art)
    {
        KraktFactory.LaunchConfig memory config =
            _cfgFor(quote, quote == address(0) ? START_CAP : 2_800 ether, 300, _data(_settings(20), r, toHolders));
        config.typeId = TypeIds.COIN_NFT;
        token = _launch(creator, symbol, config);
        nfts = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        art = nfts.collection();
        _pastLaunchLimits();
    }

    function _undoable() internal pure returns (KraktCoinNft.Rules memory) {
        return KraktCoinNft.Rules(COINS, false, true, 200);
    }

    function _coins(address token, KraktCoinNft nfts, address who, uint256 count) internal {
        while (ERC20(token).balanceOf(who) < count * COINS) _buy(token, who, 0.5 ether);
        vm.prank(who);
        ERC20(token).approve(address(nfts), type(uint256).max);
    }

    function _order(address token, KraktCoinNft nfts, address who, uint256 count) internal returns (bytes32 request) {
        _coins(token, nfts, who, count);
        uint256 fee = nfts.orderFee(count);
        vm.prank(who);
        request = nfts.order{value: fee}(count);
    }

    function _get(address token, KraktCoinNft nfts, address who, uint256 count) internal {
        _order(token, nfts, who, count);
        entropy.deliver(entropy.last(), keccak256(abi.encode("r", entropy.last())));
    }

    function _firstOf(KraktCollection art, address who) internal view returns (uint256) {
        for (uint256 id = 1; id <= art.maxSupply(); ++id) {
            try art.ownerOf(id) returns (address holder) {
                if (holder == who) return id;
            } catch {}
        }
        revert("holds none");
    }
}

contract CoinNftTest is CoinNftBase {
    function test_onlyOwnerChangesNftRewardDurationWithinBoundsForExistingAndFutureLaunches() public {
        (, KraktCoinNft current,) = _launchNft("EARLY", address(0), _undoable(), 10_000);
        assertEq(current.PERIOD(), 7 days);
        address admin = d.marketCore.owner();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        d.marketCore.setNftRewardDuration(1 days);
        vm.startPrank(admin);
        vm.expectRevert(KraktMarket.InvalidNftRewardDuration.selector);
        d.marketCore.setNftRewardDuration(1 hours - 1);
        vm.expectRevert(KraktMarket.InvalidNftRewardDuration.selector);
        d.marketCore.setNftRewardDuration(365 days + 1);
        d.marketCore.setNftRewardDuration(365 days);
        assertEq(current.PERIOD(), 365 days);
        d.marketCore.setNftRewardDuration(1 hours);
        vm.stopPrank();
        (, KraktCoinNft fresh,) = _launchNft("LATE", address(0), _undoable(), 10_000);
        assertEq(current.PERIOD(), 1 hours);
        assertEq(fresh.PERIOD(), 1 hours);
    }

    function test_coinsBecomeARandomNftAndComeBack() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("UNDO", address(0), _undoable(), 0);
        _get(token, nfts, alice, 1);
        assertEq(art.balanceOf(alice), 1);
        assertEq(art.totalSupply(), 1);
        assertEq(ERC20(token).balanceOf(address(nfts)), COINS);
        uint256 id = _firstOf(art, alice);

        vm.prank(bob);
        vm.expectRevert(KraktCoinNft.NotHolder.selector);
        nfts.undo(id, bob);

        uint256 supply = ERC20(token).totalSupply();
        uint256 before = ERC20(token).balanceOf(alice);
        vm.prank(alice);
        uint256 coins = nfts.undo(id, alice);
        assertEq(coins, uint256(COINS) * 98 / 100, "the 2% undo fee");
        assertEq(ERC20(token).balanceOf(alice) - before, coins);
        assertEq(supply - ERC20(token).totalSupply(), uint256(COINS) * 2 / 100, "is burned");
        assertEq(ERC20(token).balanceOf(address(nfts)), 0);
        assertEq(art.available(), 20);
        assertEq(nfts.totalWeight(), 0);
    }

    function test_aCoinWithNftsCanHaveNoCreatorFee() public {
        KraktFactory.LaunchConfig memory config = _cfg(0, _data(_settings(20), _undoable(), 0));
        config.typeId = TypeIds.PROJECT;
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("ZERO"), config);
        config.typeId = TypeIds.COIN_NFT;
        address token = _launch(creator, "ZERO", config);
        _pastLaunchLimits();
        KraktCoinNft nfts = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        _get(token, nfts, alice, 1);
        assertEq(nfts.collection().balanceOf(alice), 1);
        assertEq(d.ledger.projectOwed(token), 0);
        _next();
        _sell(token, alice, 1 ether);
    }

    function test_permanentNftsBurnTheCoins() public {
        (address token, KraktCoinNft nfts, KraktCollection art) =
            _launchNft("PERM", address(0), KraktCoinNft.Rules(COINS, true, false, 0), 0);
        _coins(token, nfts, alice, 3);
        uint256 supply = ERC20(token).totalSupply();
        _get(token, nfts, alice, 3);
        assertEq(supply - ERC20(token).totalSupply(), 3 * uint256(COINS));
        uint256 id = _firstOf(art, alice);
        vm.prank(alice);
        vm.expectRevert(KraktCoinNft.UndoNotAllowed.selector);
        nfts.undo(id, alice);
    }

    function test_theWholeCollectionCanBeDrawnOnceEach() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("ALL", address(0), _undoable(), 0);
        _get(token, nfts, alice, 10);
        _order(token, nfts, bob, 10);
        _coins(token, nfts, carol, 1);
        uint256 fee = nfts.orderFee(1);
        vm.prank(carol);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        nfts.order{value: fee}(1);
        entropy.deliver(entropy.last(), keccak256("last"));
        for (uint256 id = 1; id <= 20; ++id) {
            address holder = art.ownerOf(id);
            assertTrue(holder == alice || holder == bob);
        }
        assertEq(art.available(), 0);
        assertEq(nfts.totalWeight(), 16 + 3 * 3 + 10);
    }

    function test_feesCollectInTheNftByRarity() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("BACK", address(0), _undoable(), 5_000);
        _get(token, nfts, alice, 10);
        _get(token, nfts, bob, 10);
        for (uint256 i; i < 10; ++i) {
            uint256 bought = _buy(token, carol, 5 ether);
            _next();
            _sell(token, carol, bought);
            _next();
        }
        (uint256 perSecond,) = nfts.stream();
        assertGt(perSecond, 0, "started by the trades, nobody called sync");
        _skip(8 days);
        uint256 common = nfts.claimable(1);
        assertGt(common, 0, "paid by the trades");
        assertApproxEqRel(nfts.claimable(17), common * 3, 1e12);
        assertApproxEqRel(nfts.claimable(20), common * 10, 1e12);

        // The money goes with the NFT, whoever collects it.
        address holder = art.ownerOf(20);
        vm.prank(holder);
        art.transferFrom(holder, carol, 20);
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (20, 20);
        uint256 owed = nfts.claimable(20);
        uint256 before = carol.balance;
        nfts.claim(ids);
        assertEq(carol.balance - before, owed, "paid once");
    }

    function test_anUndoneNftStartsAgainWithNothing() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("AGAIN", address(0), _undoable(), 10_000);
        _get(token, nfts, alice, 10);
        vm.deal(address(nfts), address(nfts).balance + 7 ether);
        nfts.sync();
        _skip(3 days);
        uint256 id = _firstOf(art, alice);
        uint256 owed = nfts.claimable(id);
        uint256 before = alice.balance;
        vm.prank(alice);
        nfts.undo(id, alice);
        assertEq(alice.balance - before, owed, "the undo pays what it collected");
        assertEq(nfts.claimable(id), 0);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        before = address(nfts).balance;
        nfts.claim(ids);
        assertEq(address(nfts).balance, before, "an NFT nobody holds collects nothing");
        _get(token, nfts, bob, 10);
        assertEq(nfts.claimable(_firstOf(art, bob)), 0, "a new holder starts at zero");
    }

    function test_onlyTheRandomNumberServiceDeliversANumber() public {
        (, KraktCoinNft nfts,) = _launchNft("ONLY", address(0), _undoable(), 0);
        vm.expectRevert(EntropyUser.NotEntropy.selector);
        nfts._entropyCallback(1, address(entropy), bytes32(0));
    }

    function test_anUnansweredOrderCanBeCalledOffAfterADay() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("LATE", address(0), _undoable(), 0);
        _coins(token, nfts, alice, 2);
        uint256 before = ERC20(token).balanceOf(alice);
        bytes32 request = _order(token, nfts, alice, 2);
        vm.prank(alice);
        vm.expectRevert(OrderQueue.OrderNotOpen.selector);
        nfts.callOff(request);
        _skip(1 days);
        // Anyone may, and the coins still go to the buyer.
        vm.prank(bob);
        nfts.callOff(request);
        assertEq(ERC20(token).balanceOf(alice), before);
        assertEq(nfts.promised(), 0);
        entropy.deliver(entropy.last(), keccak256("too late"));
        assertEq(art.totalSupply(), 0);
        vm.expectRevert(OrderQueue.OrderNotOpen.selector);
        nfts.callOff(request);
    }

    /// @dev Two orders and the ids they get, with the answers delivered in either order and an undo in between.
    function _twoOrders(bool backwards, bool undoBetween) private returns (uint256 aliceId, uint256 bobId) {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("TWO", address(0), _undoable(), 0);
        entropy.deliver(_orderNumber(token, nfts, carol, 1), keccak256("first"));
        uint256 carolId = _firstOf(art, carol);
        uint64 one = _orderNumber(token, nfts, alice, 1);
        uint64 two = _orderNumber(token, nfts, bob, 1);
        if (undoBetween) {
            vm.prank(carol);
            nfts.undo(carolId, carol);
            assertEq(art.available(), 19, "an NFT given back waits while orders are open");
            assertEq(art.totalSupply(), 0);
        }
        if (backwards) {
            entropy.deliver(two, keccak256("two"));
            assertEq(art.balanceOf(bob), 0, "waits for the order before it");
            entropy.deliver(one, keccak256("one"));
            // One answer pays for its own order. Anyone can push the ones that waited.
            nfts.deliver();
        } else {
            entropy.deliver(one, keccak256("one"));
            entropy.deliver(two, keccak256("two"));
        }
        (aliceId, bobId) = (_firstOf(art, alice), _firstOf(art, bob));
        if (undoBetween) {
            vm.prank(alice);
            nfts.undo(aliceId, alice);
            assertEq(art.available(), 19, "both are back in the pool");
        }
    }

    function _orderNumber(address token, KraktCoinNft nfts, address who, uint256 count) private returns (uint64) {
        _order(token, nfts, who, count);
        return entropy.last();
    }

    /// @dev Once a number is known, nothing anyone does may change which NFT it gives.
    function test_whoDeliversAndWhoUndoesCannotChangeAResult() public {
        uint256 state = vm.snapshotState();
        (uint256 aliceId, uint256 bobId) = _twoOrders(false, false);
        vm.revertToState(state);
        (uint256 a, uint256 b) = _twoOrders(true, false);
        assertTrue(a == aliceId && b == bobId, "the order of delivery");
        vm.revertToState(state);
        (a, b) = _twoOrders(false, true);
        assertTrue(a == aliceId && b == bobId, "an undo in between");
        vm.revertToState(state);
        (a, b) = _twoOrders(true, true);
        assertTrue(a == aliceId && b == bobId, "both");
    }

    /// @dev Answers that wait behind an old order all arrive, also when one call cannot carry them.
    function test_waitingOrdersAreAllDeliveredAfterACallOff() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("WAIT", address(0), _undoable(), 0);
        bytes32 stuck = _order(token, nfts, alice, 1);
        uint64 two = _orderNumber(token, nfts, bob, 5);
        uint64 three = _orderNumber(token, nfts, carol, 5);
        entropy.deliver(three, keccak256("3"));
        entropy.deliver(two, keccak256("2"));
        assertEq(art.totalSupply(), 0);
        _skip(1 days);
        nfts.callOff{gas: 1_300_000}(stuck);
        nfts.deliver();
        assertEq(art.balanceOf(bob), 5);
        assertEq(art.balanceOf(carol), 5);
        assertEq(nfts.promised(), 0);
    }

    /// @dev Fees that arrived before anyone held an NFT start with the first one.
    function test_waitingFeesStartWithTheFirstNft() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("FIRST", address(0), _undoable(), 10_000);
        vm.deal(address(nfts), 7 ether);
        _get(token, nfts, alice, 1);
        _skip(3 days);
        assertGt(nfts.claimable(_firstOf(art, alice)), 1 ether);
    }

    /// @dev Money that waits for a first NFT, or for a larger sum, must not keep the market's jobs busy.
    function test_waitingFeesAreNotWork() public {
        (address token, KraktCoinNft nfts,) = _launchNft("WAIT", address(0), _undoable(), 10_000);
        vm.deal(address(nfts), 7 ether);
        assertFalse(nfts.hasWork(), "nobody holds an NFT");
        _get(token, nfts, alice, 1);
        nfts.sync();
        assertFalse(nfts.hasWork(), "all taken in");
        vm.deal(address(nfts), address(nfts).balance + 0.1 ether);
        assertFalse(nfts.hasWork(), "small next to what is being paid");
        _skip(1 days);
        assertTrue(nfts.hasWork(), "a day later it is taken in");
        vm.prank(nfts.module());
        nfts.work();
        assertFalse(nfts.hasWork());
        vm.expectRevert(ToolClone.NotModule.selector);
        nfts.work();
    }

    function test_retiredStockKeyIsAbsentAndCannotLaunch() public {
        bytes32 retired = keccak256("KRAKT_TYPE_STOCK_NFT");
        (address module,,,, bool restricted, bool enabled, address deployer) = d.registry.tokenTypes(retired);
        assertEq(module, address(0));
        assertEq(deployer, address(0));
        assertFalse(restricted);
        assertFalse(enabled);
        bytes memory data = _data(_settings(20), _undoable(), 10_000);
        KraktFactory.LaunchConfig memory config = _cfgFor(address(quote18), 2_800 ether, 300, data);
        config.typeId = retired;
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("STOCK"), config);
    }

    function test_stockRewardsUseOrdinaryCoinNftQuote() public {
        (address token, KraktCoinNft nfts,) = _launchNft("STOCK", address(quote18), _undoable(), 10_000);
        while (ERC20(token).balanceOf(alice) < COINS) _buy(token, alice, 100 ether);
        _get(token, nfts, alice, 1);
        quote18.mint(address(nfts), 7 ether);
        nfts.sync();
        _skip(8 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = _firstOf(nfts.collection(), alice);
        uint256 before = quote18.balanceOf(alice);
        nfts.claim(ids);
        assertGe(quote18.balanceOf(alice) - before, 6.99 ether);
    }

    function test_badRulesAndOtherTypesAreRefused() public {
        KraktCoinNft.Rules[5] memory bad = [
            KraktCoinNft.Rules(0, false, true, 0),
            KraktCoinNft.Rules(COINS, true, true, 0),
            KraktCoinNft.Rules(COINS, false, false, 0),
            KraktCoinNft.Rules(COINS, false, true, 1_001),
            KraktCoinNft.Rules(60_000_000 ether, false, true, 0)
        ];
        for (uint256 i; i < bad.length; ++i) {
            KraktFactory.LaunchConfig memory config = _cfg(300, _data(_settings(20), bad[i], 0));
            config.typeId = TypeIds.COIN_NFT;
            vm.prank(creator);
            vm.expectRevert(KraktCoinNft.InvalidRules.selector);
            d.factory.launch(_token("BAD"), config);
        }
        KraktFactory.LaunchConfig memory project = _cfg(300, _data(_settings(20), _undoable(), 0));
        project.typeId = TypeIds.PROJECT;
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        d.factory.launch(_token("BAD"), project);
    }

    /// @dev Orders, undos, payments and claims in any order: every NFT keeps its coins and every fee stays covered.
    function testFuzz_everyNftStaysBackedAndEveryFeeCovered(uint256 seed) public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("FUZZ", address(0), _undoable(), 5_000);
        address[3] memory who = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) _coins(token, nfts, who[i], 12);
        for (uint256 i; i < 25; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address account = who[seed % 3];
            uint256 action = (seed >> 8) % 4;
            uint256 count = 1 + (seed >> 16) % 3;
            if (action == 0 && art.available() >= count && ERC20(token).balanceOf(account) >= count * COINS) {
                _get(token, nfts, account, count);
            } else if (action == 1 && art.balanceOf(account) != 0) {
                uint256 id = _firstOf(art, account);
                vm.prank(account);
                nfts.undo(id, account);
            } else if (action == 2) {
                vm.deal(address(nfts), address(nfts).balance + (seed >> 32) % 3 ether);
                nfts.sync();
            } else if (art.balanceOf(account) != 0) {
                uint256[] memory ids = new uint256[](1);
                ids[0] = _firstOf(art, account);
                nfts.claim(ids);
            }
            _skip((seed >> 64) % 4 days);
            uint256 owed;
            uint256 weight;
            for (uint256 id = 1; id <= 20; ++id) {
                owed += nfts.claimable(id);
                try art.ownerOf(id) returns (address) {
                    weight += art.weightOf(id);
                } catch {}
            }
            assertLe(owed, address(nfts).balance);
            assertEq(weight, nfts.totalWeight());
            assertEq(ERC20(token).balanceOf(address(nfts)), art.totalSupply() * COINS);
        }
    }

    /// @dev Krakt's one rate also moves on a coin that is tied to NFTs. The creator's 3% stays.
    function test_aCoinWithNftsFollowsKraktsFee() public {
        (address token,,) = _launchNft("FEE", address(0), _undoable(), 0);
        uint16[3] memory rates = [uint16(0), 60, 100];
        for (uint256 i; i < rates.length; ++i) {
            vm.prank(owner);
            d.hook.setPlatformFeeBps(rates[i]);
            assertEq(d.marketCore.market(token).protocolFeeBps, rates[i]);
            assertEq(d.quoter.quoteBuy(token, 1 ether).projectFee, 0.03 ether);
            uint256 owed = d.ledger.nativeOwed(treasury);
            _buy(token, alice, 1 ether);
            assertEq(d.ledger.nativeOwed(treasury) - owed, 1 ether * uint256(rates[i]) / 10_000);
            _next();
        }
    }

    function test_theArtAndTheRoyaltyAreFixedAndPublic() public {
        (,, KraktCollection art) = _launchNft("META", address(0), _undoable(), 0);
        assertEq(art.tokenURI(7), "ipfs://folder/7.json");
        vm.expectRevert();
        art.tokenURI(21);
        (address receiver, uint256 amount) = art.royaltyInfo(1, 1 ether);
        assertEq(receiver, creatorWallet);
        assertEq(amount, 0.05 ether);
        assertTrue(art.supportsInterface(0x80ac58cd) && art.supportsInterface(0x2a55205a));
        assertEq(art.tierOf(16), 0);
        assertEq(art.tierOf(17), 1);
        assertEq(art.tierOf(20), 2);
        vm.expectRevert(KraktCollection.NotMinter.selector);
        art.draw(alice, 0);
        vm.expectRevert(KraktCollection.NotMinter.selector);
        art.takeBack(1, false);
        vm.expectRevert(KraktCollection.NotMinter.selector);
        art.release(1);
    }
}

/// @dev One sale of a collection without a coin, launched by `creator` and paid to `creatorWallet`.
abstract contract DropBase is NftBase {
    function _sale(uint128 price, bool random) internal view returns (KraktDrop.Sale memory s) {
        s.price = price;
        s.packSize = 1;
        s.random = random;
        s.payout = creatorWallet;
    }

    function _plain(uint32 supply) internal view returns (KraktCollection.Settings memory s) {
        s = _settings(20);
        s.supply = supply;
        s.tierEnds = new uint32[](0);
        s.tierWeights = new uint16[](0);
    }

    function _open(KraktCollection.Settings memory settings, KraktDrop.Sale memory s) internal returns (KraktDrop drop, KraktCollection art) {
        vm.prank(creator);
        (drop, art) = d.dropFactory.launch(settings, s);
        assertTrue(d.dropFactory.isDrop(address(drop)));
    }
}

/// @dev Fee distribution is off in this fixture, so the fee vault credits Krakt's whole part to the treasury.
contract DropTest is DropBase {
    function test_aFixedPriceSalePaysTheCreatorAndKrakt() public {
        (KraktDrop drop, KraktCollection art) = _open(_plain(20), _sale(1 ether, false));
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(EntropyUser.WrongValue.selector, 2 ether));
        drop.buy{value: 1 ether}(2);
        drop.buy{value: 2 ether}(2);
        vm.stopPrank();
        assertEq(art.balanceOf(alice), 2);
        uint256 before = d.ledger.nativeOwed(treasury);
        uint256 held = address(d.ledger).balance;
        uint256 paid = treasury.balance;
        drop.withdraw();
        assertEq(creatorWallet.balance, 1.98 ether);
        assertEq(d.ledger.nativeOwed(treasury) - before, 0.02 ether);
        assertEq(address(d.ledger).balance - held, 0.02 ether, "the credit is backed");
        assertEq(treasury.balance, paid, "the treasury claims from the vault");
        vm.expectRevert(KraktDrop.NothingEarned.selector);
        drop.withdraw();
    }

    function _setFee(uint16 bps) internal {
        vm.prank(owner);
        d.hook.setPlatformFeeBps(bps);
    }

    /// @dev Krakt's one rate reaches a sale that is already open. Money earned before a change keeps the rate of its sale.
    function test_anOpenSaleFollowsKraktsFeeUpAndDown() public {
        (KraktDrop drop,) = _open(_plain(20), _sale(1 ether, false));
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 creatorBefore = creatorWallet.balance;
        uint16[4] memory rates = [uint16(100), 0, 30, 100];
        uint256 fees;
        for (uint256 i; i < rates.length; ++i) {
            _setFee(rates[i]);
            assertEq(drop.platformFeeBps(), rates[i]);
            vm.prank(alice);
            drop.buy{value: 1 ether}(1);
            fees += 1 ether * uint256(rates[i]) / 10_000;
            assertEq(drop.platformFees(), fees);
        }
        // The change after the sales does not reach the money that waits.
        _setFee(0);
        drop.withdraw();
        assertEq(fees, 0.023 ether);
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, fees);
        assertEq(creatorWallet.balance - creatorBefore, 4 ether - fees);
        assertEq(address(drop).balance, 0);
        assertEq(drop.platformFees(), 0);
        // And the next withdrawal starts from zero.
        vm.prank(alice);
        drop.buy{value: 1 ether}(1);
        drop.withdraw();
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, fees, "nothing at 0%");
        assertEq(creatorWallet.balance - creatorBefore, 5 ether - fees);
    }

    /// @dev In a random sale the money is earned, and Krakt's part fixed, when the NFTs arrive. A refund pays no fee.
    function test_aRandomSaleAcrossAFeeChangeAddsUpWithARefund() public {
        KraktDrop.Sale memory s = _sale(1 ether, true);
        (KraktDrop drop,) = _open(_settings(20), s);
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 creatorBefore = creatorWallet.balance;
        uint256 fee = drop.orderFee(1);
        vm.startPrank(alice);
        drop.buy{value: 1 ether + fee}(1);
        bytes32 lost = drop.buy{value: 1 ether + fee}(1);
        drop.buy{value: 1 ether + fee}(1);
        vm.stopPrank();
        entropy.deliver(1, keccak256("a"));
        assertEq(drop.platformFees(), 0.01 ether);
        _setFee(50);
        entropy.deliver(3, keccak256("c"));
        _skip(1 days);
        drop.callOff(lost);
        assertEq(drop.earned(), 2 ether);
        assertEq(drop.platformFees(), 0.015 ether);
        drop.withdraw();
        assertEq(address(drop).balance, 1 ether, "the refund is whole");
        uint256 before = alice.balance;
        vm.prank(alice);
        drop.claimRefund();
        assertEq(alice.balance - before, 1 ether);
        assertEq(address(drop).balance, 0);
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, 0.015 ether);
        assertEq(creatorWallet.balance - creatorBefore, 1.985 ether);
    }

    function testFuzz_feeAndPayoutAlwaysAddUp(uint96 price, uint16 first, uint16 second) public {
        price = uint96(bound(price, 1, 100 ether));
        (KraktDrop drop,) = _open(_plain(20), _sale(price, false));
        vm.deal(alice, 1_000 ether);
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 creatorBefore = creatorWallet.balance;
        _setFee(uint16(bound(first, 0, 100)));
        vm.prank(alice);
        drop.buy{value: price}(1);
        _setFee(uint16(bound(second, 0, 100)));
        vm.prank(alice);
        drop.buy{value: price}(1);
        drop.withdraw();
        uint256 krakt = d.ledger.nativeOwed(treasury) - treasuryBefore;
        assertEq(krakt + creatorWallet.balance - creatorBefore, 2 * uint256(price));
        assertLe(krakt, 2 * uint256(price) / 100);
        assertEq(address(drop).balance, 0);
    }

    function test_aFreeSaleWithAWalletLimit() public {
        KraktDrop.Sale memory s = _sale(0, false);
        s.walletLimit = 2;
        (KraktDrop drop, KraktCollection art) = _open(_plain(3), s);
        vm.startPrank(alice);
        drop.buy(2);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        drop.buy(1);
        vm.stopPrank();
        vm.startPrank(bob);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        drop.buy(2);
        drop.buy(1);
        vm.stopPrank();
        assertEq(art.available(), 0);
    }

    function test_theEarlyListBuysFirstAtItsOwnPrice() public {
        KraktDrop.Sale memory s = _sale(1 ether, false);
        s.earlyPrice = 0.5 ether;
        s.earlyOpensAt = uint64(vm.getBlockTimestamp());
        s.opensAt = uint64(vm.getBlockTimestamp() + 1 days);
        bytes32 a = keccak256(bytes.concat(keccak256(abi.encode(alice, uint256(2)))));
        bytes32 b = keccak256(bytes.concat(keccak256(abi.encode(bob, uint256(1)))));
        s.earlyRoot = a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
        (KraktDrop drop, KraktCollection art) = _open(_plain(20), s);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = b;
        vm.startPrank(alice);
        vm.expectRevert(KraktDrop.NotOpen.selector);
        drop.buy{value: 1 ether}(1);
        vm.expectRevert(KraktDrop.NotOnList.selector);
        drop.buyEarly{value: 1.5 ether}(3, 3, proof);
        drop.buyEarly{value: 1 ether}(2, 2, proof);
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        drop.buyEarly{value: 0.5 ether}(1, 2, proof);
        vm.stopPrank();
        vm.prank(carol);
        vm.expectRevert(KraktDrop.NotOnList.selector);
        drop.buyEarly{value: 0.5 ether}(1, 2, proof);
        assertEq(art.balanceOf(alice), 2);
        _skip(1 days);
        vm.prank(carol);
        drop.buy{value: 1 ether}(1);
    }

    function test_aRandomSaleInDollarsEarnsOnDelivery() public {
        KraktDrop.Sale memory s = _sale(10e6, true);
        s.currency = address(quote6);
        (KraktDrop drop, KraktCollection art) = _open(_settings(20), s);
        uint256 fee = drop.orderFee(3);
        vm.startPrank(alice);
        quote6.approve(address(drop), type(uint256).max);
        bytes32 lost = drop.buy{value: fee}(3);
        uint256 fee2 = drop.orderFee(2);
        drop.buy{value: fee2}(2);
        vm.stopPrank();
        assertEq(drop.earned(), 0, "nothing is earned before the NFTs arrive");
        entropy.deliver(2, keccak256("x"));
        assertEq(art.balanceOf(alice), 0, "waits for the order before it");
        assertEq(drop.earned(), 0);
        _skip(1 days);
        assertEq(drop.bought(alice), 5);
        vm.prank(bob);
        drop.callOff(lost);
        assertEq(art.balanceOf(alice), 2, "and arrives once that one is called off");
        assertEq(drop.earned(), 20e6);
        assertEq(drop.bought(alice), 2, "the allowance is given back");
        drop.withdraw();
        assertEq(quote6.balanceOf(address(drop)), 30e6, "the refund is untouched");
        assertEq(d.ledger.quoteOwed(address(quote6), treasury), 200_000, "1% of the money earned");
        assertEq(quote6.allowance(address(drop), address(d.ledger)), 0);
        uint256 before = quote6.balanceOf(alice);
        vm.startPrank(alice);
        drop.claimRefund();
        assertEq(quote6.balanceOf(alice) - before, 30e6);
        vm.expectRevert(KraktDrop.NoRefund.selector);
        drop.claimRefund();
        vm.stopPrank();
        entropy.deliver(1, keccak256("late"));
        assertEq(art.balanceOf(alice), 2);
    }

    /// @dev A sale paid in a Krakt coin with holder rewards must not earn rewards on the money it keeps.
    function test_aSalePaidInAKraktCoinEarnsNoRewards() public {
        address coin = _launchLanes("PAY", 0, 10_000);
        KraktDrop.Sale memory s = _sale(1_000 ether, false);
        s.currency = coin;
        (KraktDrop drop,) = _open(_plain(20), s);
        assertTrue(RewardBase(coin).leftRewards(address(drop)));
        _buy(coin, alice, 1 ether);
        vm.startPrank(alice);
        ERC20(coin).approve(address(drop), type(uint256).max);
        drop.buy(2);
        vm.stopPrank();
        assertEq(RewardBase(coin).eligibleSupply(), ERC20(coin).balanceOf(alice));
        drop.withdraw();
        assertEq(d.ledger.quoteOwed(coin, treasury), 20 ether, "1% of 2,000 coins");
        uint256 people = ERC20(coin).balanceOf(alice) + ERC20(coin).balanceOf(creatorWallet);
        assertEq(RewardBase(coin).eligibleSupply(), people, "the vault earns no rewards");
    }

    function test_packsAreOffUntilTheOwnerAllowsThem() public {
        KraktDrop.Sale memory s = _sale(1 ether, true);
        s.packSize = 5;
        vm.prank(creator);
        vm.expectRevert(KraktDropFactory.PacksNotAllowed.selector);
        d.dropFactory.launch(_settings(20), s);
        vm.prank(owner);
        d.dropFactory.setSettings(false, true);
        (KraktDrop drop, KraktCollection art) = _open(_settings(20), s);
        uint256 fee = drop.orderFee(2);
        vm.prank(alice);
        drop.buy{value: 2 ether + fee}(2);
        entropy.deliver(1, keccak256("p"));
        assertEq(art.balanceOf(alice), 10);
    }

    function test_rarityNeedsARandomSaleAndOnlyTheCreatorEndsIt() public {
        vm.prank(creator);
        vm.expectRevert(KraktDrop.InvalidSale.selector);
        d.dropFactory.launch(_settings(20), _sale(1 ether, false));
        (KraktDrop drop, KraktCollection art) = _open(_plain(20), _sale(1 ether, false));
        KraktDrop.Sale memory s = _sale(0, false);
        KraktCollection.Settings memory settings = _plain(5);
        vm.expectRevert(KraktDrop.AlreadyInitialized.selector);
        drop.initialize(art, settings, s);
        vm.expectRevert(KraktDrop.NotCreator.selector);
        drop.close();
        vm.prank(creatorWallet);
        drop.close();
        vm.prank(alice);
        vm.expectRevert(KraktDrop.NotOpen.selector);
        drop.buy{value: 1 ether}(1);
        vm.prank(owner);
        d.dropFactory.setSettings(true, false);
        vm.expectRevert(KraktDropFactory.LaunchesPaused.selector);
        d.dropFactory.launch(settings, s);
    }
}

/// @dev The deployed shares: an unattributed fee is 70% treasury and 30% buyback.
contract DropFeeVaultTest is DropBase {
    function _usesFeeDistribution() internal pure override returns (bool) {
        return true;
    }

    function _buyAndWithdraw(KraktDrop drop, uint256 value) private {
        vm.prank(alice);
        drop.buy{value: value}(1);
        drop.withdraw();
    }

    function test_anEthFeeIsDividedByTheVault() public {
        (KraktDrop drop,) = _open(_plain(20), _sale(1 ether, false));
        address burner = address(d.burner);
        assertEq(d.dropFactory.treasury(), address(d.ledger));
        assertEq(address(d.dropFactory.feeVault()), address(d.ledger));
        assertEq(d.ledger.buybackWallet(), burner);
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 burnerBefore = d.ledger.nativeOwed(burner);
        uint256 held = address(d.ledger).balance;
        _buyAndWithdraw(drop, 1 ether);
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, 0.007 ether);
        assertEq(d.ledger.nativeOwed(burner) - burnerBefore, 0.003 ether);
        assertEq(address(d.ledger).balance - held, 0.01 ether);
        assertEq(address(drop).balance, 0);
        assertEq(creatorWallet.balance, 0.99 ether);
    }

    function test_aTokenFeeLandsInABatchWithNoAllowanceLeft() public {
        KraktDrop.Sale memory s = _sale(100e6, false);
        s.currency = address(quote6);
        (KraktDrop drop,) = _open(_plain(20), s);
        address burner = address(d.burner);
        vm.startPrank(alice);
        quote6.approve(address(drop), type(uint256).max);
        drop.buy(1);
        vm.stopPrank();
        drop.withdraw();
        assertEq(d.ledger.pendingSale(address(quote6)), 1e6);
        assertEq(d.ledger.batchUnits(address(quote6), 0, treasury), 700_000);
        assertEq(d.ledger.batchUnits(address(quote6), 0, burner), 300_000);
        assertEq(quote6.balanceOf(address(d.ledger)), 1e6);
        assertEq(quote6.balanceOf(address(drop)), 0);
        assertEq(quote6.balanceOf(creatorWallet), 99e6);
        assertEq(quote6.allowance(address(drop), address(d.ledger)), 0);
    }

    function test_aChosenAddressIsPaidDirectlyUntilTheVaultIsSetAgain() public {
        (KraktDrop drop,) = _open(_plain(20), _sale(1 ether, false));
        address chosen = makeAddr("chosen treasury");
        vm.prank(owner);
        d.dropFactory.setTreasury(chosen);
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 burnerBefore = d.ledger.nativeOwed(address(d.burner));
        _buyAndWithdraw(drop, 1 ether);
        assertEq(chosen.balance, 0.01 ether);
        assertEq(d.ledger.nativeOwed(treasury), treasuryBefore);
        assertEq(d.ledger.nativeOwed(address(d.burner)), burnerBefore);
        vm.prank(owner);
        d.dropFactory.setTreasury(address(d.ledger));
        _buyAndWithdraw(drop, 1 ether);
        assertEq(chosen.balance, 0.01 ether);
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, 0.007 ether);
        assertEq(d.ledger.nativeOwed(address(d.burner)) - burnerBefore, 0.003 ether);
    }

    function test_aStrangersDepositIsDividedAndGivesTheCallerNothing() public {
        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 burnerBefore = d.ledger.nativeOwed(address(d.burner));
        vm.startPrank(alice);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.depositFee{value: 1 ether}(address(0), 2 ether);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.depositFee{value: 1}(address(quote6), 1);
        assertEq(d.ledger.depositFee{value: 1 ether}(address(0), 1 ether), 1 ether);
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(treasury) - treasuryBefore, 0.7 ether);
        assertEq(d.ledger.nativeOwed(address(d.burner)) - burnerBefore, 0.3 ether);
        assertEq(d.ledger.nativeOwed(alice), 0);
    }
}
