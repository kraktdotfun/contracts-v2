// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {KraktCommunityRewards} from "../../../src/community/KraktCommunityRewards.sol";
import {KraktTakeover} from "../../../src/community/KraktTakeover.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktLockBox} from "../../../src/market/KraktLock.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev Calls the takeover while the pool manager is unlocked, with coins borrowed from it.
contract Borrower is IUnlockCallback {
    IPoolManager internal immutable manager;
    KraktTakeover internal immutable tk;

    constructor(IPoolManager manager_, KraktTakeover tk_) {
        (manager, tk) = (manager_, tk_);
    }

    function run(address token, uint256 amount, uint256 id) external {
        manager.unlock(abi.encode(token, amount, id));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address token, uint256 amount, uint256 id) = abi.decode(data, (address, uint256, uint256));
        if (amount != 0) {
            manager.take(Currency.wrap(token), address(this), amount);
            ERC20(token).approve(address(tk), amount);
        }
        if (id == 0) {
            tk.propose(token, address(this));
        } else if (amount == 0) {
            tk.execute(id);
        } else {
            tk.vote(id, true, amount);
        }
        return "";
    }
}

/// @dev Holders of a community coin vote in a new manager.
contract KraktTakeoverTest is KraktBase {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    KraktTakeover internal tk;
    address internal dave = makeAddr("dave");
    address internal newWallet = makeAddr("new wallet");

    function setUp() public override {
        super.setUp();
        tk = d.takeover;
    }

    // ---------------------------------------------------------------- helpers

    /// @dev A memecoin with a 1% limit, `payout` to the creator's wallet and `reward` to holders, on `quote`.
    function _coin(address quote, uint16 payout, uint16 reward) internal returns (address token) {
        KraktFactory.LaunchConfig memory config = _cfgFor(quote, START_CAP, 50, _lanes(payout, reward));
        (config.typeId, config.maxProjectFeeBps) = (TypeIds.MEMECOIN, 100);
        token = _launch(creator, "MEME", config);
        _pastLaunchLimits();
    }

    /// @dev Alice holds nearly half of the supply, bob and carol a little.
    function _community(address token) internal {
        _buy(token, alice, 1.5 ether);
        _next();
        _buy(token, bob, 0.2 ether);
        _next();
        _buy(token, carol, 0.2 ether);
        address[4] memory who = [alice, bob, carol, dave];
        for (uint256 i; i < 4; ++i) {
            vm.prank(who[i]);
            ERC20(token).approve(address(tk), type(uint256).max);
        }
        vm.warp(uint256(d.marketCore.market(token).launchTimestamp) + tk.MIN_MARKET_AGE());
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _ready() internal returns (address token) {
        token = _coin(address(0), 10_000, 0);
        _community(token);
    }

    function _propose(address token, address who, address candidate) internal returns (uint256 id) {
        vm.prank(who);
        id = tk.propose(token, candidate);
    }

    function _vote(uint256 id, address who, bool yes, uint256 amount) internal {
        vm.prank(who);
        tk.vote(id, yes, amount);
    }

    function _accept(uint256 id, address who) internal {
        vm.prank(who);
        tk.accept(id);
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _p(uint256 id) internal view returns (KraktTakeover.Proposal memory p) {
        (
            p.token,
            p.startTime,
            p.endTime,
            p.candidate,
            p.accepted,
            p.executed,
            p.proposer,
            p.holdersSupply,
            p.yesVotes,
            p.noVotes
        ) = tk.proposals(id);
    }

    function _quorum(uint256 supply) internal pure returns (uint256) {
        return (supply * 3_500 + 9_999) / 10_000;
    }

    /// @dev Alice votes yes until the turnout is exactly met.
    function _reach(uint256 id) internal {
        KraktTakeover.Proposal memory p = _p(id);
        uint256 have = uint256(p.yesVotes) + p.noVotes;
        if (_quorum(p.holdersSupply) > have) _vote(id, alice, true, _quorum(p.holdersSupply) - have);
    }

    function _end(uint256 id) internal {
        vm.warp(uint256(_p(id).endTime) + 1);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _won(address token, address who) internal returns (uint256 id) {
        id = _propose(token, alice, who);
        _reach(id);
        _accept(id, who);
        _end(id);
        tk.execute(id);
    }

    function _is(uint256 id, KraktTakeover.State state) internal view {
        assertEq(uint256(tk.stateOf(id)), uint256(state));
    }

    // ---------------------------------------------------------------- what a takeover changes

    function test_theCommunityTakesOver() public {
        address token = _ready();
        KraktRewards module = _module(token);
        uint256 aliceHad = ERC20(token).balanceOf(alice);
        uint256 supply = ERC20(token).totalSupply();
        assertTrue(tk.available(token));
        uint256 threshold = tk.proposalThreshold(token);

        vm.expectEmit(address(tk));
        emit KraktTakeover.TakeoverProposed(1, token, dave, alice, uint48(vm.getBlockTimestamp() + 3 days), tk.holdersSupply(token));
        uint256 id = _propose(token, alice, dave);
        assertEq(_p(id).yesVotes, threshold);
        assertEq(ERC20(token).balanceOf(alice), aliceHad - threshold);
        _is(id, KraktTakeover.State.Voting);
        assertTrue(tk.takeoverPending(token));
        _vote(id, bob, false, ERC20(token).balanceOf(bob));
        _reach(id);
        // Room for the holders the buy below adds.
        _vote(id, alice, true, 30_000_000 ether);
        _accept(id, dave);

        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        _end(id);
        _is(id, KraktTakeover.State.Passed);
        // Fees earned until now belong to the old wallet, also those not paid yet.
        _buy(token, carol, 0.05 ether);
        vm.expectEmit(address(tk));
        emit KraktTakeover.TakeoverExecuted(id, token, dave);
        vm.prank(newWallet);
        tk.execute(id);
        _is(id, KraktTakeover.State.Executed);
        assertEq(module.manager(), dave);
        assertEq(ERC20(token).totalSupply(), supply);
        assertFalse(tk.takeoverPending(token));

        // The old manager has no say left, the new one has all of it.
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (newWallet, 10_000);
        vm.startPrank(creator);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setFee(10);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setRecipients(wallets, shares);
        vm.stopPrank();
        uint256 oldOwed = creatorWallet.balance + module.payoutOwed(creatorWallet) + d.ledger.projectOwed(token);
        vm.startPrank(dave);
        module.setRecipients(wallets, shares);
        module.setFee(100);
        vm.stopPrank();
        assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet), oldOwed, "nothing earned before moves");
        _buy(token, carol, 1 ether);
        d.ledger.flushProjectFees(token);
        assertEq(newWallet.balance + module.payoutOwed(newWallet), 0.01 ether);
        assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet), oldOwed);

        // Everyone gets every coin back.
        vm.prank(alice);
        tk.withdraw(_ids(id));
        assertEq(ERC20(token).balanceOf(alice), aliceHad);
        vm.prank(bob);
        tk.withdraw(_ids(id));
        assertEq(ERC20(token).balanceOf(address(tk)), 0);
    }

    function test_theNewManagerStaysWithinTheLimitOfTheLaunch() public {
        address token = _ready();
        _won(token, dave);
        KraktRewards module = _module(token);
        vm.startPrank(dave);
        vm.expectRevert();
        module.setFee(101);
        module.setFee(100);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- which coins

    function test_onlyCommunityCoinsWithAManager() public {
        // Unknown, without a fee, for holders only.
        address holders = _coin(address(0), 0, 10_000);
        address[4] memory none = [address(quote18), address(0), _launchPlain("PLAIN"), holders];
        for (uint256 i; i < 4; ++i) {
            assertFalse(tk.available(none[i]));
            vm.expectRevert(KraktTakeover.NoTakeover.selector);
            tk.propose(none[i], dave);
        }
        // A project: its module has no takeover at all.
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        KraktFactory.LaunchConfig memory config = _cfg(50, "");
        config.typeId = TypeIds.PROJECT;
        config.moduleConfig =
            abi.encode(KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], ""));
        address project = _launch(creator, "PROJ", config);
        assertEq(_module(project).manager(), creator);
        assertFalse(tk.available(project));
        vm.expectRevert(KraktTakeover.NoTakeover.selector);
        tk.propose(project, dave);
        // A coin for a social account.
        config = _cfg(50, abi.encode(KraktRewards.Config(10_000, 0, keccak256("who"), new address[](0), new uint16[](0))));
        config.typeId = TypeIds.MEMECOIN;
        assertFalse(tk.available(_launch(creator, "SOC", config)));
        // One whose manager gave it up.
        address given = _coin(address(0), 10_000, 0);
        KraktRewards givenModule = _module(given);
        vm.prank(creator);
        givenModule.renounceManager();
        assertFalse(tk.available(given));
    }

    function test_onlyTheTakeoverReplacesAManager() public {
        address token = _ready();
        KraktCommunityRewards module = KraktCommunityRewards(payable(address(_module(token))));
        address[3] memory others = [creator, owner, alice];
        for (uint256 i; i < 3; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(KraktCommunityRewards.NotTakeover.selector);
            module.setManagerFromTakeover(others[i]);
        }
        assertEq(address(module.takeover()), address(tk));
    }

    // ---------------------------------------------------------------- proposing

    function test_aProposalNeedsAgeHoldersAndAStake() public {
        address token = _coin(address(0), 10_000, 0);
        _community(token);
        uint256 opens = vm.getBlockTimestamp();
        vm.warp(opens - 1);
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.MarketTooYoung.selector);
        tk.propose(token, dave);
        vm.warp(opens);

        address[3] memory wrong = [address(0), token, creator];
        for (uint256 i; i < 3; ++i) {
            vm.prank(alice);
            vm.expectRevert(KraktTakeover.NotCandidate.selector);
            tk.propose(token, wrong[i]);
        }
        // One unit under 1%, then exactly 1%.
        uint256 need = tk.proposalThreshold(token);
        assertEq(need, tk.holdersSupply(token) / 100);
        vm.prank(alice);
        ERC20(token).transfer(dave, need - 1);
        vm.prank(dave);
        vm.expectRevert(KraktTakeover.NotEnoughVotes.selector);
        tk.propose(token, dave);
        vm.prank(alice);
        ERC20(token).transfer(dave, 1);
        uint256 id = _propose(token, dave, dave);
        assertTrue(_p(id).accepted, "proposing yourself is accepting");
        assertEq(ERC20(token).balanceOf(dave), 0);
        // Under 35% of the supply with holders.
        uint256 burn = tk.holdersSupply(token) - tk.MIN_HOLDERS_SUPPLY() + 1;
        vm.prank(alice);
        ERC20(token).transfer(DEAD, burn);
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.TooFewHolders.selector);
        tk.propose(token, dave);
    }

    function test_cooldownAndAtMostTenAtOnce() public {
        address token = _ready();
        uint256 first = _propose(token, alice, dave);
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.ProposerCooldown.selector);
        tk.propose(token, dave);
        uint256 stake = tk.proposalThreshold(token);
        address last;
        for (uint256 i; i < 10; ++i) {
            last = makeAddr(string(abi.encode("p", i)));
            vm.prank(alice);
            ERC20(token).transfer(last, stake);
            vm.prank(last);
            ERC20(token).approve(address(tk), stake);
            if (i == 9) break;
            _propose(token, last, last);
        }
        assertEq(tk.activeProposalIds(token).length, 10);
        assertEq(tk.activeProposalIds(token)[9], first);
        vm.prank(last);
        vm.expectRevert(KraktTakeover.TooManyProposals.selector);
        tk.propose(token, last);
        _end(first);
        assertEq(tk.activeProposalIds(token).length, 0);
        assertEq(_propose(token, last, last), 11);
        assertEq(tk.tokenProposalCount(token), 11);
        assertEq(tk.tokenProposalAt(token, 10), 11);
    }

    // ---------------------------------------------------------------- outcomes

    function testFuzz_theOutcomeFollowsTheVotes(uint256 yes, uint256 no, bool accepts) public {
        address token = _ready();
        uint256 id = _propose(token, alice, dave);
        uint256 supply = _p(id).holdersSupply;
        yes = bound(yes, 0, ERC20(token).balanceOf(alice));
        no = bound(no, 0, ERC20(token).balanceOf(bob));
        if (yes != 0) _vote(id, alice, true, yes);
        if (no != 0) _vote(id, bob, false, no);
        if (accepts) _accept(id, dave);
        KraktTakeover.Proposal memory p = _p(id);
        assertEq(uint256(p.yesVotes) + p.noVotes, ERC20(token).balanceOf(address(tk)));
        _end(id);
        bool passes = accepts && p.yesVotes > p.noVotes && uint256(p.yesVotes) + p.noVotes >= _quorum(supply);
        _is(id, passes ? KraktTakeover.State.Passed : KraktTakeover.State.Failed);
        if (!passes) vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        assertEq(_module(token).manager(), passes ? dave : creator);
        vm.prank(alice);
        tk.withdraw(_ids(id));
        if (no != 0) {
            vm.prank(bob);
            tk.withdraw(_ids(id));
        }
        assertEq(ERC20(token).balanceOf(address(tk)), 0);
    }

    function test_turnoutToTheUnitAndATieFails() public {
        address token = _ready();
        uint256 state = vm.snapshotState();
        uint256 id = _propose(token, alice, bob);
        _accept(id, bob);
        _vote(id, alice, true, _quorum(_p(id).holdersSupply) - _p(id).yesVotes - 1);
        _end(id);
        _is(id, KraktTakeover.State.Failed);

        vm.revertToState(state);
        id = _propose(token, alice, bob);
        _accept(id, bob);
        _vote(id, alice, true, _quorum(_p(id).holdersSupply) / 2);
        _vote(id, alice, false, _p(id).yesVotes);
        _end(id);
        _is(id, KraktTakeover.State.Failed);
    }

    function test_votesStayUntilTheResultIsCertain() public {
        address token = _ready();
        uint256 id = _propose(token, alice, dave);
        _reach(id);
        _accept(id, dave);
        vm.startPrank(alice);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.withdraw(_ids(id));
        vm.warp(_p(id).endTime);
        tk.vote(id, true, 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(KraktTakeover.VotingClosed.selector);
        tk.vote(id, true, 1);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.withdraw(_ids(id));
        // Not carried out in time: void, and the coins come back.
        vm.warp(uint256(_p(id).endTime) + 2 days);
        _is(id, KraktTakeover.State.Passed);
        vm.warp(vm.getBlockTimestamp() + 1);
        _is(id, KraktTakeover.State.Expired);
        assertFalse(tk.takeoverPending(token));
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        tk.withdraw(_ids(id));
        vm.expectRevert(KraktTakeover.NothingToWithdraw.selector);
        tk.withdraw(_ids(id));
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.withdraw(_ids(99));
        vm.stopPrank();
        assertEq(ERC20(token).balanceOf(address(tk)), 0);
    }

    function test_oneTakeoverEndsTheOthers() public {
        address token = _ready();
        uint256 other = _propose(token, bob, bob);
        uint256 id = _won(token, dave);
        _is(other, KraktTakeover.State.Replaced);
        vm.prank(bob);
        tk.withdraw(_ids(other));
        vm.prank(carol);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.propose(token, carol);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        _next();
        assertEq(_propose(token, carol, creator), 3, "the old manager can be voted back");
    }

    // ---------------------------------------------------------------- tricks

    function test_aManagerCannotDodgeTheVote() public {
        address token = _ready();
        KraktRewards module = _module(token);
        uint256 id = _propose(token, alice, dave);
        _reach(id);
        _accept(id, dave);
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(creator);
            vm.expectRevert(KraktCommunityRewards.TakeoverPending.selector);
            module.renounceManager();
            vm.expectRevert(KraktCommunityRewards.TakeoverPending.selector);
            module.giveCreatorShareToHolders();
            vm.stopPrank();
            _end(id);
        }
        vm.prank(creator);
        module.setManager(carol);
        tk.execute(id);
        assertEq(module.manager(), dave);
        // With no vote open both work again.
        vm.prank(dave);
        module.renounceManager();
        assertEq(module.manager(), address(0));
    }

    function test_theSameCoinsNeverCountTwice() public {
        address token = _ready();
        uint256 id = _propose(token, alice, dave);
        uint256 all = ERC20(token).balanceOf(alice);
        _vote(id, alice, true, all);
        vm.prank(alice);
        vm.expectRevert();
        tk.vote(id, true, 1);
        vm.prank(alice);
        vm.expectRevert();
        ERC20(token).transfer(bob, 1);
        // An approval does not let anyone vote with the coins of another.
        vm.prank(dave);
        vm.expectRevert();
        tk.vote(id, true, 1);
        vm.prank(bob);
        vm.expectRevert(KraktTakeover.NotEnoughVotes.selector);
        tk.vote(id, true, 0);
        vm.prank(bob);
        vm.expectRevert();
        tk.vote(id, true, uint256(1) << 128);
        vm.prank(bob);
        vm.expectRevert(KraktTakeover.NotCandidate.selector);
        tk.accept(id);
    }

    function test_borrowedCoinsAndUnlocksDoNotHelp() public {
        address token = _ready();
        Borrower borrower = new Borrower(manager, tk);
        uint256 pool = ERC20(token).balanceOf(address(manager));
        vm.expectRevert(KraktTakeover.PoolManagerUnlocked.selector);
        borrower.run(token, pool / 2, 0);
        uint256 id = _propose(token, alice, dave);
        // The vote itself takes the coins, so the loan cannot be paid back.
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        borrower.run(token, pool / 2, id);
        _reach(id);
        _accept(id, dave);
        _end(id);
        vm.expectRevert(KraktTakeover.PoolManagerUnlocked.selector);
        borrower.run(token, 0, id);
        tk.execute(id);
    }

    function test_moreHoldersMeanMoreVotesNeeded() public {
        address token = _ready();
        uint256 id = _propose(token, alice, dave);
        _reach(id);
        _accept(id, dave);
        _buy(token, carol, 1 ether);
        assertGt(tk.holdersSupply(token), _p(id).holdersSupply);
        uint256 state = vm.snapshotState();
        _end(id);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        vm.revertToState(state);
        _vote(id, carol, true, _quorum(tk.holdersSupply(token)) - _p(id).yesVotes);
        _end(id);
        tk.execute(id);
        assertEq(_module(token).manager(), dave);
    }

    function test_theCreatorsLockedCoinsAreNotHolders() public {
        KraktFactory.LaunchConfig memory config = _cfg(50, _lanes(10_000, 0));
        (config.typeId, config.lockDuration) = (TypeIds.MEMECOIN, 30 days);
        vm.prank(creator);
        (address token,,) =
            d.router.launchAndBuy{value: 0.5 ether}(_token("LOCK"), config, 0.5 ether, 1, block.timestamp, address(0));
        _pastLaunchLimits();
        address box = d.creatorLock.boxFor(token);
        uint256 locked = ERC20(token).balanceOf(box);
        assertGt(locked, 0);
        assertEq(tk.holdersSupply(token), 0);
        _community(token);
        uint256 held = ERC20(token).balanceOf(alice) + ERC20(token).balanceOf(bob) + ERC20(token).balanceOf(carol);
        assertEq(tk.holdersSupply(token), held);
        // Coins sent to the box do not hide from the count.
        vm.prank(bob);
        ERC20(token).transfer(box, 1 ether);
        assertEq(tk.holdersSupply(token), held);
        vm.warp(vm.getBlockTimestamp() + 40 days);
        KraktLockBox(payable(box)).claim();
        assertEq(tk.holdersSupply(token), held + locked);
    }

    /// @dev On a coin that also pays holders, voting coins earn nothing, and no reward gets stuck here.
    function test_votingCoinsEarnNoRewardsAndNoneAreStuck() public {
        address token = _coin(address(0), 5_000, 5_000);
        _community(token);
        // Coins sent here first do not stop it.
        vm.prank(bob);
        ERC20(token).transfer(address(tk), 1 ether);
        uint256 id = _propose(token, alice, dave);
        RewardBase coin = RewardBase(token);
        assertTrue(coin.leftRewards(address(tk)));
        uint256 before = coin.accumulated(0, address(tk));
        _vote(id, alice, true, ERC20(token).balanceOf(alice));
        uint256 aliceHad = coin.accumulated(0, alice);
        uint256 carolHad = coin.accumulated(0, carol);
        _next();
        _buy(token, bob, 1 ether);
        d.ledger.flushProjectFees(token);
        assertEq(coin.accumulated(0, address(tk)), before);
        assertEq(coin.accumulated(0, alice), aliceHad);
        assertGt(coin.accumulated(0, carol), carolHad);
        _end(id);
        uint256 locked = _p(id).yesVotes;
        uint256 supply = coin.eligibleSupply();
        if (tk.stateOf(id) == KraktTakeover.State.Failed) {
            vm.prank(alice);
            tk.withdraw(_ids(id));
            assertEq(coin.eligibleSupply(), supply + locked, "they earn again");
        } else {
            revert("nobody accepted");
        }
    }

    function test_aConstructorNeedsPeriods() public {
        KraktMarket core = d.marketCore;
        vm.expectRevert(KraktTakeover.NotReady.selector);
        new KraktTakeover(core, d.creatorLock, 0, 1, 1);
        vm.expectRevert(KraktTakeover.NotReady.selector);
        new KraktTakeover(core, d.creatorLock, 1, 0, 1);
        assertEq(tk.votingPeriod(), 3 days);
        assertEq(tk.executionWindow(), 2 days);
        assertEq(tk.proposerCooldown(), 7 days);
    }

    function test_onlyTheMarketOwnerSetsRulesWithinBounds() public {
        assertEq(tk.MIN_MARKET_AGE(), 3 days);
        assertEq(tk.QUORUM_BPS(), 3_500);
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.Unauthorized.selector);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days, 1_000);
        vm.startPrank(owner);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days - 1, 1 days, 1 days, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(90 days + 1, 1 days, 1 days, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days - 1, 1 days, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 14 days + 1, 1 days, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 1 days - 1, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 7 days + 1, 1 days, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days - 1, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 1 days, 30 days + 1, 1_000);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days, 999);
        vm.expectRevert(KraktTakeover.InvalidVotingRules.selector);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days, 10_001);
        vm.expectEmit(address(tk));
        emit KraktTakeover.VotingRulesUpdated(90 days, 14 days, 7 days, 30 days, 10_000);
        tk.setVotingRules(90 days, 14 days, 7 days, 30 days, 10_000);
        vm.stopPrank();
        assertEq(tk.MIN_MARKET_AGE(), 90 days);
        assertEq(tk.votingPeriod(), 14 days);
        assertEq(tk.executionWindow(), 7 days);
        assertEq(tk.proposerCooldown(), 30 days);
        assertEq(tk.QUORUM_BPS(), 10_000);
    }

    function test_shorterNewVotesCannotHideAnOlderVoteOrChangeItsExecutionRules() public {
        address token = _ready();
        uint256 old = _propose(token, alice, dave);
        _reach(old);
        _accept(old, dave);
        uint48 start = _p(old).startTime;
        vm.prank(owner);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days, 9_000);
        uint256 newer = _propose(token, bob, bob);
        (uint48 executeUntil, uint16 quorum) = tk.proposalRules(old);
        assertEq(executeUntil, start + 5 days);
        assertEq(quorum, 3_500);
        assertEq(tk.nextProposalAt(token, alice), start + 7 days);
        assertEq(tk.nextProposalAt(token, bob), start + 1 days);
        assertEq(_p(newer).endTime, start + 1 days);
        vm.warp(uint256(start) + 2 days + 1);
        _is(newer, KraktTakeover.State.Failed);
        _is(old, KraktTakeover.State.Voting);
        assertEq(tk.activeProposalIds(token), _ids(old));
        assertTrue(tk.takeoverPending(token));
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.ProposerCooldown.selector);
        tk.propose(token, dave);
        vm.warp(executeUntil);
        _is(old, KraktTakeover.State.Passed);
        assertTrue(tk.takeoverPending(token));
        tk.execute(old);
        assertEq(_module(token).manager(), dave);
        assertFalse(tk.takeoverPending(token));
    }

    function test_newRulesApplyImmediatelyAndLaterChangesCannotReopenAnExpiredVote() public {
        address token = _ready();
        vm.prank(owner);
        tk.setVotingRules(4 days, 1 days, 1 days, 1 days, 1_000);
        vm.prank(alice);
        vm.expectRevert(KraktTakeover.MarketTooYoung.selector);
        tk.propose(token, dave);
        vm.prank(owner);
        tk.setVotingRules(1 days, 1 days, 1 days, 1 days, 1_000);
        uint256 id = _propose(token, alice, alice);
        _vote(id, alice, true, tk.holdersSupply(token) / 10);
        (uint48 executeUntil, uint16 quorum) = tk.proposalRules(id);
        assertEq(quorum, 1_000);
        _end(id);
        _is(id, KraktTakeover.State.Passed);
        vm.warp(uint256(executeUntil) + 1);
        _is(id, KraktTakeover.State.Expired);
        vm.prank(owner);
        tk.setVotingRules(90 days, 14 days, 7 days, 30 days, 10_000);
        _is(id, KraktTakeover.State.Expired);
        assertFalse(tk.takeoverPending(token));
        vm.expectRevert(KraktTakeover.NotReady.selector);
        tk.execute(id);
        vm.prank(alice);
        tk.withdraw(_ids(id));
    }

    function test_gas() public {
        address token = _ready();
        vm.prank(alice);
        uint256 left = gasleft();
        uint256 id = tk.propose(token, dave);
        emit log_named_uint("propose", left - gasleft());
        vm.prank(bob);
        left = gasleft();
        tk.vote(id, true, 1 ether);
        emit log_named_uint("vote", left - gasleft());
    }
}
