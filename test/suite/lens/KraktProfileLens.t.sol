// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktProfileLens} from "../../../src/lens/KraktProfileLens.sol";
import {KraktLockBox} from "../../../src/market/KraktLock.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {RewardBase, TokenFeatures} from "../../../src/tokens/RewardBase.sol";
import {LensBase} from "./LensBase.sol";

/// @dev Every field of `KraktProfileLens` after a scripted history: lanes, wallets, and a creator lock. `takeoverActive` is a reserved field, always false in Krakt.
contract ProfileLensTest is LensBase {
    using StateLibrary for IPoolManager;

    KraktProfileLens internal lens;
    address internal tokenA; // both lanes, one Creator Wallet
    address internal tokenP; // no creator fee, no module
    address internal tokenL; // launched with a locked and vesting first buy
    address internal tokenS; // Social Handle payout lane with holder rewards

    function setUp() public override {
        super.setUp();
        lens = d.profileLens;
        tokenA = _launchLanes("PROFA", 5_000, 5_000);
        tokenP = _launchPlain("PROFP");
        tokenL = _launchLocked();
        KraktRewards.Config memory social = _social();
        tokenS = _launch(creator, "PROFS", _cfg(300, abi.encode(social)));
        _pastLaunchLimits();
        _buyIn(tokenA, alice, 3 ether);
        _next();
        _buyIn(tokenA, bob, 1 ether);
        _next();
        _buyIn(tokenA, carol, 1 ether);
        _next();
        _buyIn(tokenS, alice, 2 ether);
        _next();
        _buyIn(tokenP, carol, 1 ether);
    }

    function _social() internal pure returns (KraktRewards.Config memory cfg) {
        cfg.payoutBps = 5_000;
        cfg.rewardBps = 5_000;
        cfg.identityHash = keccak256("@someone");
        cfg.recipients = new address[](0);
        cfg.shares = new uint16[](0);
    }

    function _launchLocked() internal returns (address token) {
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 1 days;
        config.vestDuration = 2 days;
        vm.prank(creator);
        (token,,) = d.router.launchAndBuy{value: 1 ether}(_token("PROFL"), config, 1 ether, 1, vm.getBlockTimestamp(), address(0));
        _pastLaunchLimits();
    }

    // ---------------------------------------------------------------- market profile

    function _assertProfile(address token) internal view {
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(token);
        Types.Market memory m = d.marketCore.market(token);
        assertEq(p.token, token);
        assertEq(p.quote, m.quote);
        assertEq(p.creator, m.creator);
        assertEq(p.module, m.module);
        assertEq(p.launchTimestamp, m.launchTimestamp);
        assertEq(p.startCap, m.startCap);
        assertEq(p.features, RewardBase(token).features());
        assertEq(p.typeId, m.typeId);
        assertEq(p.protocolFeeBps, m.protocolFeeBps);
        assertEq(p.projectFeeBps, m.projectFeeBps);
        assertTrue(p.metadataImmutable);
        assertEq(p.unsweptProjectFees, d.ledger.projectOwed(token));
        if (m.module != address(0)) {
            KraktRewards mod = KraktRewards(payable(m.module));
            (uint16 pay, uint16 reward,, uint8 target) = mod.laneConfig();
            assertEq(p.payoutBps, pay);
            assertEq(p.rewardBps, reward);
            assertEq(p.creatorTarget, target);
            assertEq(p.manager, mod.manager());
            (bytes32 idHash, uint64 deadline,, address account,) = mod.social();
            assertEq(p.identityHash, idHash);
            assertEq(p.claimDeadline, deadline);
            assertEq(p.payoutAccount, account);
            (uint256 holder, uint256 payoutR, uint256 rewardWaiting, uint256 escrow,, uint256 creatorOwed) = mod.reserves();
            assertEq(p.holderReserve, holder);
            assertEq(p.payoutReserve, payoutR);
            assertEq(p.rewardWaiting, rewardWaiting);
            assertEq(p.escrowTotal, escrow);
            assertEq(p.creatorOwed, creatorOwed);
            assertEq(p.recipients.length, mod.recipientCount());
            assertEq(p.recipientShares.length, mod.recipientCount());
            for (uint256 i; i < p.recipients.length; ++i) {
                assertEq(p.recipients[i], mod.recipientAt(i));
                assertEq(p.recipientShares[i], mod.payoutShare(p.recipients[i]));
            }
        } else {
            assertEq(p.payoutBps + p.rewardBps, 0, "no module, no lanes");
            assertEq(p.manager, address(0));
            assertEq(p.recipients.length, 0);
            assertEq(p.holderReserve + p.payoutReserve + p.rewardWaiting + p.escrowTotal, 0);
        }
        assertEq(p.isFullyImmutable, m.module == address(0) || p.manager == address(0));
        assertFalse(p.takeoverActive, "reserved, always false");

        KraktLiquidity adapter = KraktLiquidity(payable(m.adapter));
        KraktLiquidity.MarketLiquidity memory ml = adapter.marketLiquidity(token);
        assertEq(p.launchLiquidity, ml.launch.liquidity);
        (uint160 sqrtPrice,,,) = manager.getSlot0(PoolId.wrap(m.marketId));
        assertEq(p.activeLockedLiquidity, adapter.lockedLiquidityAt(token, sqrtPrice));
        assertGt(p.launchLiquidity, 0, "the launch position holds the supply");

        address box = d.creatorLock.boxFor(token);
        if (box.code.length != 0) {
            KraktLockBox b = KraktLockBox(payable(box));
            assertEq(p.lockBox, box);
            assertEq(p.lockedAmount, b.amount());
            assertEq(p.lockedClaimed, b.claimed());
            assertEq(p.unlockAt, b.unlockAt());
            assertEq(p.vestEnd, b.vestEnd());
        } else {
            assertEq(p.lockBox, address(0));
            assertEq(p.lockedAmount + p.lockedClaimed + p.unlockAt + p.vestEnd, 0);
        }
    }

    function test_profileOfATwoLaneMarketHasExactValues() public view {
        _assertProfile(tokenA);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenA);
        Types.Market memory m = d.marketCore.market(tokenA);
        assertEq(p.token, tokenA);
        assertEq(p.quote, address(0));
        assertEq(p.creator, creator);
        assertEq(p.module, m.module);
        assertEq(p.startCap, START_CAP);
        assertEq(p.protocolFeeBps, 100);
        assertEq(p.projectFeeBps, 200);
        assertEq(p.payoutBps, 5_000);
        assertEq(p.rewardBps, 5_000);
        assertEq(p.identityHash, bytes32(0));
        assertEq(p.claimDeadline, 0);
        assertEq(p.payoutAccount, address(0));
        assertEq(p.escrowTotal, 0);
        assertEq(p.launchLiquidity, d.adapter.marketLiquidity(tokenA).launch.liquidity);
        assertEq(p.manager, creator, "the creator manages the Creator Wallet lane");
        assertEq(p.recipients.length, 1);
        assertEq(p.recipients[0], creatorWallet);
        assertEq(p.recipientShares[0], 10_000);
        assertEq(p.creatorTarget, 0);
        assertFalse(p.isFullyImmutable);
        assertFalse(p.takeoverActive);
        assertEq(p.lockBox, address(0), "no creator lock");
    }

    function test_profileOfAMarketWithNoModule() public view {
        _assertProfile(tokenP);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenP);
        assertTrue(p.isFullyImmutable, "nothing to change");
        assertFalse(p.takeoverActive);
        assertEq(p.module, address(0));
        assertEq(p.projectFeeBps, 0);
    }

    function test_profileOfASocialHandleMarket() public view {
        _assertProfile(tokenS);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenS);
        assertEq(p.identityHash, keccak256("@someone"));
        assertEq(p.claimDeadline, d.marketCore.market(tokenS).launchTimestamp + 3 days);
        assertEq(p.payoutAccount, address(0), "nobody has claimed yet");
        assertEq(p.manager, address(0), "a Social Handle lane has no Creator Wallet manager");
        assertTrue(p.isFullyImmutable);
        assertFalse(p.takeoverActive);
        assertEq(p.recipients.length, 0);
    }

    function test_profileOfAMarketWithACreatorLock() public view {
        _assertProfile(tokenL);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenL);
        uint256 launched = d.marketCore.market(tokenL).launchTimestamp;
        assertTrue(p.lockBox != address(0));
        assertGt(p.lockedAmount, 0);
        assertEq(p.lockedClaimed, 0);
        assertEq(p.unlockAt, launched + 1 days);
        assertEq(p.vestEnd, launched + 3 days);
        assertEq(RewardBase(tokenL).balanceOf(p.lockBox), p.lockedAmount, "the box holds the creator's first buy");
    }

    function test_profileFollowsTheLockAfterAClaim() public {
        _skip(2 days);
        KraktLockBox box = KraktLockBox(payable(d.creatorLock.boxFor(tokenL)));
        vm.prank(creator);
        box.claim();
        _assertProfile(tokenL);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenL);
        assertGt(p.lockedClaimed, 0, "part of the vest was claimed");
        assertLt(p.lockedClaimed, p.lockedAmount);
    }

    function test_profileFollowsTradesAndTime() public {
        _next();
        _buyIn(tokenA, carol, 2 ether);
        _assertProfile(tokenA);
        _skip(3 days);
        _assertProfile(tokenA);
        _assertProfile(tokenS);
    }

    function test_profileAfterTheCreatorShareIsGivenToHolders() public {
        _skip(2 days);
        KraktRewards module = _module(tokenA);
        vm.prank(creator);
        module.giveCreatorShareToHolders();
        _assertProfile(tokenA);
        KraktProfileLens.MarketProfile memory p = lens.marketProfile(tokenA);
        assertEq(p.creatorTarget, 3, "the payout lane goes to holders");
        assertEq(p.manager, address(0));
        assertEq(p.recipients.length, 0);
        assertTrue(p.isFullyImmutable);
        assertFalse(p.takeoverActive, "nothing left to take over");
    }

    function test_profileOfAnUnknownAddressIsEmpty() public {
        KraktProfileLens.MarketProfile memory empty;
        assertEq(abi.encode(lens.marketProfile(makeAddr("nobody"))), abi.encode(empty));
        assertEq(abi.encode(lens.marketProfile(address(0))), abi.encode(empty));
    }

    function test_profilesInTheOrderGivenAndPages() public {
        address[] memory tokens = new address[](3);
        (tokens[0], tokens[1], tokens[2]) = (tokenS, makeAddr("nobody"), tokenA);
        KraktProfileLens.MarketProfile[] memory items = lens.marketProfiles(tokens);
        assertEq(items.length, 3);
        assertEq(items[0].token, tokenS);
        assertEq(items[1].token, address(0));
        assertEq(abi.encode(items[2]), abi.encode(lens.marketProfile(tokenA)));

        (uint256 total, uint256 next, KraktProfileLens.MarketProfile[] memory page) = lens.marketProfilesPage(0, 3, false);
        assertEq(total, 4);
        assertEq(next, 3);
        assertEq(page[0].token, tokenA);
        assertEq(page[2].token, tokenL);
        (, next, page) = lens.marketProfilesPage(0, 2, true);
        assertEq(page[0].token, tokenS);
        assertEq(page[1].token, tokenL);
        assertEq(next, 2);
        (total, next, page) = lens.marketProfilesPage(4, 5, false);
        assertEq(total, 4);
        assertEq(next, 4);
        assertEq(page.length, 0);
        assertEq(lens.MAX_PAGE(), 100);
        assertEq(lens.PROTOCOL_RELEASE(), 5);
    }

    function test_rewardsFeatureBitIsSetWhenRewardsAreOn() public view {
        assertTrue(RewardBase(tokenA).rewardsOn());
        assertTrue(lens.marketProfile(tokenA).features & TokenFeatures.REWARDS != 0, "REWARDS bit set when rewardsOn()");
    }

    // ---------------------------------------------------------------- holders

    function test_holdersPageOfARewardMarket() public view {
        RewardBase rewards = RewardBase(tokenA);
        assertTrue(rewards.rewardsOn());
        uint256 count = rewards.holderCount();
        assertGt(count, 1);
        (uint256 total, uint256 next, KraktProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenA, 0, 100);
        assertEq(total, count);
        assertEq(next, count);
        assertEq(items.length, count);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].account, rewards.holderAt(i));
            assertEq(items[i].balance, rewards.balanceOf(items[i].account));
            assertEq(items[i].rewardClaimable, rewards.withdrawable(0, items[i].account));
            assertEq(items[i].heldClaimable, 0, "no escrow stream");
            assertGe(items[i].balance, rewards.MIN_INDEX_BALANCE(), "only holders above the index minimum are listed");
        }
    }

    function test_holdersPagesAddUpToTheWholeList() public view {
        RewardBase rewards = RewardBase(tokenA);
        uint256 count = rewards.holderCount();
        (uint256 total, uint256 next, KraktProfileLens.HolderInfo[] memory first) = lens.holdersPage(tokenA, 0, 1);
        assertEq(total, count);
        assertEq(next, 1);
        assertEq(first.length, 1);
        (, uint256 next2, KraktProfileLens.HolderInfo[] memory rest) = lens.holdersPage(tokenA, next, 100);
        assertEq(next2, count);
        assertEq(rest.length, count - 1);
        assertEq(first[0].account, rewards.holderAt(0));
        assertEq(rest[0].account, rewards.holderAt(1));
        (, uint256 beyond, KraktProfileLens.HolderInfo[] memory none) = lens.holdersPage(tokenA, count, 10);
        assertEq(none.length, 0);
        assertEq(beyond, count);
        (,, none) = lens.holdersPage(tokenA, 0, 0);
        assertEq(none.length, 0);
    }

    function test_holdersPageOfATokenWithoutRewardsIsEmpty() public view {
        (uint256 total, uint256 next, KraktProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenP, 0, 100);
        assertEq(total, 0);
        assertEq(next, 0);
        assertEq(items.length, 0);
    }

    function test_holdersPageOfASocialHandleMarketHoldsBackEscrowUntilTheWindowEnds() public {
        (uint256 total,, KraktProfileLens.HolderInfo[] memory items) = lens.holdersPage(tokenS, 0, 100);
        assertGt(total, 0);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].heldClaimable, 0, "the claim window is open");
        }
        _skip(8 days);
        (total,, items) = lens.holdersPage(tokenS, 0, 100);
        RewardBase rewards = RewardBase(tokenS);
        for (uint256 i; i < items.length; ++i) {
            assertEq(items[i].heldClaimable, rewards.withdrawable(1, items[i].account), "escrow stream after the window");
            assertEq(items[i].rewardClaimable, rewards.withdrawable(0, items[i].account));
        }
    }

    function test_lensWiring() public view {
        assertEq(address(lens.marketCore()), address(d.marketCore));
        assertEq(address(lens.feeLedger()), address(d.ledger));
        assertEq(address(lens.creatorLock()), address(d.creatorLock));
    }
}
