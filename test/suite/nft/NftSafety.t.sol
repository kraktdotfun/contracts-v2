// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktRegistry} from "../../../src/core/KraktRegistry.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktLockBox} from "../../../src/market/KraktLock.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {Krakt404Cards} from "../../../src/nft/Krakt404Cards.sol";
import {OrderQueue} from "../../../src/nft/OrderQueue.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {ToolClone} from "../../../src/project/PoolTool.sol";
import {CoinNftBase} from "./Nfts.t.sol";
import {Krakt404Base} from "./Krakt404.t.sol";

/// @dev A quote whose balances cannot be read for a while: by an error, by burning all gas, or by a huge answer.
contract MoodyQuote is ERC20("Moody", "MDY") {
    uint256 public mood;

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setMood(uint256 mood_) external {
        mood = mood_;
    }

    function balanceOf(address account) public view override returns (uint256) {
        if (mood == 1) revert("frozen");
        if (mood == 2) {
            assembly {
                invalid()
            }
        }
        if (mood == 3) {
            assembly {
                revert(0, 100000)
            }
        }
        return super.balanceOf(account);
    }
}

/// @dev What can go wrong between a coin and its NFTs: rules without a way out, launches without NFTs, and a quote that
///      stops working while an order is open.
contract NftSafetyTest is CoinNftBase {
    // ---------------------------------------------------------------- the rules

    /// @dev Coins are either burned or can come back. Nothing in between, and an undo fee only with an undo.
    function test_coinsAreEitherBurnedOrCanComeBack() public {
        for (uint256 i; i < 8; ++i) {
            (bool burns, bool undo, uint16 fee) = (i & 1 != 0, i & 2 != 0, i & 4 != 0 ? 200 : 0);
            KraktFactory.LaunchConfig memory config = _cfg(300, _data(_settings(20), KraktCoinNft.Rules(COINS, burns, undo, fee), 0));
            config.typeId = TypeIds.COIN_NFT;
            bool good = burns != undo && (undo || fee == 0);
            vm.prank(creator);
            if (!good) vm.expectRevert(KraktCoinNft.InvalidRules.selector);
            d.factory.launch(_token(string.concat("RULE", vm.toString(i))), config);
        }
    }

    function test_burnedCoinsLeaveTheSupplyAndReversibleOnesComeBackInFull() public {
        (address token, KraktCoinNft nfts,) = _launchNft("BURN", address(0), KraktCoinNft.Rules(COINS, true, false, 0), 0);
        _coins(token, nfts, alice, 3);
        uint256 supply = ERC20(token).totalSupply();
        _get(token, nfts, alice, 3);
        assertEq(supply - ERC20(token).totalSupply(), 3 * uint256(COINS));
        assertEq(ERC20(token).balanceOf(address(nfts)), 0);

        KraktCollection art;
        (token, nfts, art) = _launchNft("BACK", address(0), KraktCoinNft.Rules(COINS, false, true, 0), 0);
        _coins(token, nfts, alice, 3);
        supply = ERC20(token).totalSupply();
        uint256 before = ERC20(token).balanceOf(alice);
        _get(token, nfts, alice, 3);
        assertEq(before - ERC20(token).balanceOf(alice), 3 * uint256(COINS));
        for (uint256 i; i < 3; ++i) {
            uint256 id = _firstOf(art, alice);
            vm.prank(alice);
            nfts.undo(id, alice);
        }
        assertEq(ERC20(token).balanceOf(alice), before);
        assertEq(ERC20(token).totalSupply(), supply);
        assertEq(ERC20(token).balanceOf(address(nfts)), 0);
    }

    // ---------------------------------------------------------------- the launch

    function _projectData(uint16 toNfts, bytes memory nfts) private view returns (bytes memory) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000 - toNfts);
        return abi.encode(KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, toNfts], nfts));
    }

    function _refused(KraktFactory.LaunchConfig memory config, bytes32 typeId, bytes memory reason) private {
        config.typeId = typeId;
        address next = vm.computeCreateAddress(address(d.marketTokens), vm.getNonce(address(d.marketTokens)));
        vm.prank(creator);
        if (reason.length == 0) vm.expectRevert();
        else vm.expectRevert(reason);
        d.factory.launch(_token("NONE"), config);
        // Nothing of a refused launch stays.
        assertEq(next.code.length, 0);
        assertEq(d.marketCore.market(next).token, address(0));
    }

    /// @dev Every type with NFTs has its collection from the launch on, with and without a fee, or there is no launch.
    function test_aTypeWithNftsNeverLaunchesWithoutThem() public {
        bytes32[2] memory types = [TypeIds.COIN_NFT, TypeIds.KRAKT_404];
        bytes memory good = abi.encode(_settings(20), _undoable());
        for (uint256 t; t < 2; ++t) {
            for (uint16 fee; fee <= 300; fee += 300) {
                _refused(_cfg(fee, ""), types[t], abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
                _refused(_cfg(fee, _projectData(0, "")), types[t], abi.encodeWithSelector(KraktRewards.InvalidModuleConfig.selector));
                _refused(_cfg(fee, _projectData(5_000, "")), types[t], abi.encodeWithSelector(KraktRewards.InvalidModuleConfig.selector));
                _refused(_cfg(fee, _projectData(0, hex"1234")), types[t], "");
                _refused(_cfg(fee, _projectData(0, new bytes(64))), types[t], "");

                KraktFactory.LaunchConfig memory config = _cfg(fee, _projectData(0, good));
                config.typeId = types[t];
                address token = _launch(creator, string.concat("GOOD", vm.toString(2 * t + fee / 300)), config);
                KraktCoinNft tool = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
                assertEq(tool.token(), token);
                assertEq(tool.collection().maxSupply(), 20);
                assertEq(tool.collection().minter(), address(tool));
                if (t == 1) {
                    (bool ok, bytes memory cards) = token.staticcall(abi.encodeWithSignature("cards()"));
                    assertTrue(ok);
                    assertEq(address(Krakt404Cards(abi.decode(cards, (address))).collection()), address(tool.collection()));
                }
                address module = tool.module();
                vm.expectRevert(ToolClone.AlreadyInitialized.selector);
                vm.prank(module);
                tool.initialize(good);
                vm.expectRevert(ToolClone.NotModule.selector);
                tool.initialize(good);
            }
        }
    }

    function test_onlyTypesWithNftsTakeNfts() public {
        bytes memory good = abi.encode(_settings(20), _undoable());
        _refused(_cfg(300, _projectData(0, good)), TypeIds.PROJECT, abi.encodeWithSelector(KraktRewards.InvalidModuleConfig.selector));
        _refused(_cfg(0, _projectData(0, good)), TypeIds.PROJECT, abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        _refused(_cfg(0, _projectData(0, good)), TypeIds.MEMECOIN, abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));

        // Ordinary coins without a creator fee still launch, without a module.
        bytes32[3] memory plain = [TypeIds.UNIFIED, TypeIds.MEMECOIN, TypeIds.PROJECT];
        for (uint256 i; i < 3; ++i) {
            KraktFactory.LaunchConfig memory config = _cfg(0, "");
            config.typeId = plain[i];
            address token = _launch(creator, string.concat("PLAIN", vm.toString(i)), config);
            assertEq(d.marketCore.market(token).module, address(0));
        }
    }

    /// @dev A 404 module on ordinary coins, which have no cards: refused as a whole.
    function test_aMismatchedTypeIsRefused() public {
        (address module,, uint8 mask, uint8 kind,,,) = d.registry.tokenTypes(TypeIds.KRAKT_404);
        vm.prank(owner);
        d.registry.setTokenType(keccak256("MIXED"), KraktRegistry.TokenType(module, 100, mask, kind, false, true, address(d.marketTokens)));
        _refused(_cfg(300, _projectData(0, abi.encode(_settings(20), _undoable()))), keccak256("MIXED"), "");
    }

    // ---------------------------------------------------------------- delivery while the quote does not work

    function _moody() private returns (MoodyQuote quote, address token, KraktCoinNft nfts, KraktCollection art) {
        quote = new MoodyQuote();
        quote.mint(alice, 1e30);
        quote.mint(bob, 1e30);
        (token, nfts, art) = _launchNft("MOOD", address(quote), _undoable(), 5_000);
    }

    /// @dev Orders are delivered in full, with the gas they paid for, while the quote fails in every way. The rewards wait.
    function test_aDeliveryNeverWaitsForTheQuote() public {
        for (uint256 mood = 1; mood <= 3; ++mood) {
            uint256 state = vm.snapshotState();
            (MoodyQuote quote, address token, KraktCoinNft nfts, KraktCollection art) = _moody();
            // The very first order, and later ones while NFTs are held and money streams.
            bytes32 first = _order(token, nfts, alice, 10);
            quote.mint(address(nfts), 70 ether);
            quote.setMood(mood);
            entropy.deliver(entropy.last(), bytes32(uint256(7)));
            assertEq(art.balanceOf(alice), 10, "delivered in full");
            assertEq(nfts.promised(), 0);
            (, uint32 count,,,,,) = nfts.orders(first);
            assertEq(count, 0);
            // The same number again does nothing, and a delivered order cannot be called off.
            entropy.deliver(entropy.last(), bytes32(uint256(8)));
            assertEq(art.totalSupply(), 10);
            _skip(2 days);
            vm.expectRevert(OrderQueue.OrderNotOpen.selector);
            nfts.callOff(first);

            quote.setMood(0);
            assertEq(nfts.waiting(), 70 ether, "nothing was taken in while the quote failed");
            nfts.sync();
            assertEq(nfts.waiting(), 0);
            _skip(3 days);
            uint256 id = _firstOf(art, alice);
            uint256 earned = nfts.claimable(id);
            assertGt(earned, 0);

            _order(token, nfts, bob, 10);
            quote.mint(address(nfts), 70 ether);
            earned = nfts.claimable(id);
            uint64 second = entropy.last();
            quote.setMood(mood);
            entropy.deliver(second, bytes32(uint256(9)));
            assertEq(art.balanceOf(bob), 10);
            assertEq(nfts.claimable(id), earned, "what was earned stays as it was");
            assertEq(nfts.claimable(_firstOf(art, bob)), 0, "a new NFT starts at zero");
            // The coins come out even now.
            id = _firstOf(art, bob);
            vm.prank(bob);
            nfts.undoWithoutFees(id, bob);

            quote.setMood(0);
            nfts.sync();
            _skip(8 days);
            uint256 owed;
            for (uint256 i = 1; i <= 20; ++i) owed += nfts.claimable(i); // zero for the one that went back
            assertApproxEqAbs(owed + nfts.waiting(), quote.balanceOf(address(nfts)), 100, "all of it reaches the holders");
            vm.revertToState(state);
        }
    }

    /// @dev Several orders at once, and one that never got its number.
    function test_theQueueMovesAndRefundsWorkWhileTheQuoteIsFrozen() public {
        (MoodyQuote quote, address token, KraktCoinNft nfts, KraktCollection art) = _moody();
        bytes32 stuck = _order(token, nfts, alice, 2);
        _order(token, nfts, bob, 3);
        uint64 second = entropy.last();
        quote.setMood(1);
        entropy.deliver(second, bytes32(uint256(1)));
        assertEq(art.balanceOf(bob), 0, "waits for its turn");
        _skip(1 days + 1);
        uint256 before = ERC20(token).balanceOf(alice);
        nfts.callOff(stuck);
        assertEq(ERC20(token).balanceOf(alice) - before, 2 * uint256(COINS));
        assertEq(art.balanceOf(bob), 3, "the next one is served at once");
        assertEq(nfts.promised(), 0);
    }

    /// @dev The first NFTs still start the money that waited for them, by themselves.
    function test_theFirstNftsStartTheWaitingMoney() public {
        (MoodyQuote quote, address token, KraktCoinNft nfts, KraktCollection art) = _moody();
        quote.mint(address(nfts), 70 ether);
        _get(token, nfts, alice, 1);
        assertEq(nfts.waiting(), 0);
        _skip(7 days);
        assertApproxEqAbs(nfts.claimable(_firstOf(art, alice)), 70 ether, 1);
    }
}

/// @dev Where every unit of the NFT holders' money is. Coins are never part of it.
contract RewardResidueTest is CoinNftBase {
    uint256 private funded;
    uint256 private paid;
    uint256 private steps;

    /// @dev Everything that came in is paid, owed, or waiting, up to one base unit per payment and per NFT held, plus one per
    ///      payout period. That rest stays in the contract, always covered and never owed twice.
    function _reconcile(KraktCoinNft nfts) private view returns (uint256 residue) {
        uint256 owed;
        for (uint256 id = 1; id <= 20; ++id) owed += nfts.claimable(id);
        uint256 known = paid + owed + nfts.waiting();
        assertLe(known, funded, "never more than came in");
        assertEq(address(nfts).balance, funded - paid, "the balance is what was not paid");
        residue = funded - known;
    }

    function _fund(KraktCoinNft nfts, uint256 amount) private {
        vm.deal(address(nfts), address(nfts).balance + amount);
        funded += amount;
        nfts.sync();
        ++steps;
    }

    function _claimAll(KraktCoinNft nfts, KraktCollection art, address who) private {
        while (art.balanceOf(who) != 0) {
            uint256 id = _firstOf(art, who);
            address to = makeAddr("sink");
            uint256 before = to.balance;
            vm.prank(who);
            nfts.undo(id, to);
            paid += to.balance - before;
            ++steps;
        }
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_onlyDustStaysBehind(uint256 seed) public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("DUST", address(0), _undoable(), 0);
        address[3] memory who = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) _coins(token, nfts, who[i], 12);
        for (uint256 i; i < 24; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address account = who[seed % 3];
            uint256 action = (seed >> 8) % 5;
            uint256 count = 1 + (seed >> 16) % 3;
            if (action == 0 && art.available() >= count && ERC20(token).balanceOf(account) >= count * COINS) {
                _get(token, nfts, account, count);
                ++steps;
            } else if (action == 1 && art.balanceOf(account) != 0) {
                uint256 id = _firstOf(art, account);
                address to = makeAddr("sink");
                uint256 before = to.balance;
                vm.prank(account);
                nfts.undo(id, to);
                paid += to.balance - before;
                ++steps;
            } else if (action == 2) {
                // From nearly nothing to a lot, also while nobody holds an NFT.
                _fund(nfts, 1 + (seed >> 32) % (10 ** ((seed >> 40) % 20)));
            } else if (action == 3 && art.balanceOf(account) != 0) {
                uint256 id = _firstOf(art, account);
                vm.prank(account);
                art.transferFrom(account, who[(seed >> 24) % 3], id);
            } else if (art.balanceOf(account) != 0) {
                uint256[] memory ids = new uint256[](1);
                ids[0] = _firstOf(art, account);
                uint256 before = account.balance;
                nfts.claim(ids);
                paid += account.balance - before;
                ++steps;
            }
            _skip((seed >> 64) % 3 days);
        }
        if (art.totalSupply() == 0) _get(token, nfts, alice, 1);
        // Let every period run out, also that of money that waited.
        for (uint256 i; i < 3; ++i) {
            nfts.sync();
            _skip(8 days);
        }
        assertLe(_reconcile(nfts), steps + 20 + 3, "one base unit a step at most");
        for (uint256 i; i < 3; ++i) _claimAll(nfts, art, who[i]);
        assertLe(_reconcile(nfts), steps + 3, "also after the last NFT was given back");
        assertEq(nfts.totalWeight(), 0);
        assertEq(ERC20(token).balanceOf(address(nfts)), 0);
    }

    /// @dev Money that comes while nobody holds an NFT waits whole for the next holder.
    function test_moneyWithoutHoldersWaitsForTheNext() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("NEXT", address(0), _undoable(), 0);
        _get(token, nfts, alice, 1);
        _fund(nfts, 7 ether);
        _skip(2 days);
        _claimAll(nfts, art, alice);
        assertApproxEqAbs(paid, 2 ether, 2);
        _skip(30 days);
        _get(token, nfts, bob, 1);
        _skip(5 days);
        _claimAll(nfts, art, bob);
        assertApproxEqAbs(paid, 7 ether, 4, "the five days that were left, a month later");
    }
}

/// @dev The card events of a Krakt 404 coin through a locked first buy and its release.
contract LockedCardsTest is Krakt404Base {
    event Locked(uint256 tokenId);

    /// @dev Replays every card event since the last call. Each new card says once that it is bound to its wallet.
    function _followAll() private returns (uint256 minted) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 bound;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(cards)) continue;
            if (logs[i].topics[0] == Locked.selector) {
                ++bound;
                uint256 locked = abi.decode(logs[i].data, (uint256));
                assertEq(uint256(logs[i - 1].topics[3]), locked, "right after the card was made");
                continue;
            }
            address from = address(uint160(uint256(logs[i].topics[1])));
            address to = address(uint160(uint256(logs[i].topics[2])));
            uint256 id = uint256(logs[i].topics[3]);
            assertEq(seen[id], from);
            if (from == address(0)) ++minted;
            else --seenCount[from];
            if (to != address(0)) ++seenCount[to];
            seen[id] = to;
        }
        assertEq(bound, minted);
    }

    function test_aLockedFirstBuyShowsNoCardsUntilItIsReleased() public {
        KraktFactory.LaunchConfig memory config = _config404(100, UNIT, 5_000);
        config.lockDuration = 30 days;
        vm.recordLogs();
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy{value: 0.05 ether}(_token("LCK"), config, 0.05 ether, 1, block.timestamp, address(0));
        _use(token);
        address box = d.creatorLock.boxFor(token);
        assertGt(coin.balanceOf(box), UNIT);
        assertEq(_followAll(), 0, "no card was announced");
        assertEq(cards.balanceOf(box), 0);
        assertEq(seenCount[box], 0);

        // Someone sends coins to the box: still a contract without cards.
        _pastLaunchLimits();
        _give(alice, 3 * UNIT);
        vm.prank(alice);
        coin.transfer(box, 2 * UNIT);
        _followAll();
        _check(alice);
        assertEq(seenCount[box], 0);

        _skip(31 days);
        vm.prank(creator);
        KraktLockBox(payable(box)).claim();
        assertGt(coin.balanceOf(creator), UNIT);
        _followAll();
        _check(creator);
        assertEq(seenCount[box], 0);
        vm.prank(creator);
        coin.transfer(bob, 2 * UNIT);
        _followAll();
        _check(creator);
        _check(bob);
    }

    function test_onlyThisCoinsBoxIsLeftOut() public {
        _launch404("ONE", 100, UNIT);
        address other = d.creatorLock.boxFor(address(quote18));
        assertEq(other.code.length, 0);
        _give(other, 2 * UNIT);
        assertEq(cards.balanceOf(other), 2);
        address own = d.creatorLock.boxFor(address(coin));
        assertEq(own.code.length, 0);
        _give(own, 2 * UNIT);
        assertEq(cards.balanceOf(own), 0);
    }
}
