// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktHook} from "../../src/market/KraktHook.sol";
import {KraktFactory} from "../../src/core/KraktFactory.sol";
import {KraktReferrals} from "../../src/fees/KraktReferrals.sol";
import {KraktLockBox} from "../../src/market/KraktLock.sol";
import {KraktRewards} from "../../src/modules/KraktRewards.sol";
import {RewardBase} from "../../src/tokens/RewardBase.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev One pass through everything a Krakt market does, on a fork of Ink against the real Uniswap v4 PoolManager, USDC and WETH.
///      Run with `INK_RPC=https://rpc-gel.inkonchain.com INK_BLOCK=<pinned block> forge test --match-path '*fork*'`.
///      Without `INK_RPC` every test here is skipped.
contract InkEndToEndForkTest is KraktBase {
    uint32 internal constant LOCK = 30 days;
    uint32 internal constant VEST = 60 days;

    function setUp() public virtual override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
        // The account of the usual name forwards every coin it receives on Ink (see `_trader`).
        alice = makeAddr("krakt ink fork holder");
        assertEq(alice.code.length, 0, "a plain account on Ink");
        vm.deal(alice, 1_000_000 ether);
        // The shared fixture turns the optional features on; these tests check them switched off.
        vm.startPrank(owner);
        d.referrals.setEnabled(false);
        d.factory.setSocialLaunchEnabled(false);
        vm.stopPrank();
    }

    function test_runsOnInkAgainstTheRealPoolManager() public view {
        assertTrue(forked);
        assertEq(block.chainid, 57073, "Ink mainnet");
        assertEq(address(manager), INK_POOL_MANAGER);
        assertGt(INK_POOL_MANAGER.code.length, 0);
    }

    /// @dev The usual test names (alice, bob, ...) are real accounts on Ink, some with code that forwards the coin they receive,
    ///      so balance checks here use a fresh account.
    function _trader() internal returns (address who) {
        who = makeAddr("krakt ink fork trader");
        assertEq(who.code.length, 0, "a plain account on Ink");
        vm.deal(who, 100 ether);
    }

    function test_launchBuySellWithTheFlatPlatformFee() public {
        address trader = _trader();
        address noFee = _launchPlain("INK0");
        address withFee = _launchLanes("INK1", 5_000, 5_000);
        assertEq(d.marketCore.market(noFee).protocolFeeBps, 100, "1% platform fee with no creator fee");
        assertEq(d.marketCore.market(withFee).protocolFeeBps, 100, "1% platform fee with a creator fee too");
        assertEq(d.marketCore.market(withFee).projectFeeBps, 200, "the creator fee as launched");

        uint256 treasuryBefore = d.ledger.nativeOwed(treasury);
        uint256 got = _buy(noFee, trader, 1 ether);
        assertGt(got, 0);
        uint256 platform = d.ledger.nativeOwed(treasury) - treasuryBefore;
        assertApproxEqAbs(platform, 1 ether / 100, 1, "1% of the buy, rounded up");
        _next();
        uint256 back = _sell(noFee, trader, got / 2);
        assertGt(back, 0);

        treasuryBefore = d.ledger.nativeOwed(treasury);
        _next();
        vm.recordLogs();
        _buy(withFee, trader, 1 ether);
        assertApproxEqAbs(d.ledger.nativeOwed(treasury) - treasuryBefore, 1 ether / 100, 1, "1% of the buy, rounded up");
        (uint256 platformFee, uint256 creatorFee) = _buyFees(vm.getRecordedLogs());
        assertApproxEqAbs(platformFee, 1 ether / 100, 1);
        assertApproxEqAbs(creatorFee, 1 ether * 2 / 100, 1, "the 2% creator fee is taken in the same trade");
    }

    function _buyFees(Vm.Log[] memory logs) internal view returns (uint256 platformFee, uint256 creatorFee) {
        bytes32 topic = KraktHook.Buy.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook) || logs[i].topics[0] != topic) continue;
            (,,, platformFee, creatorFee,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
        }
    }

    function test_aLockedAndVestedLaunchBuyReleasesOverTime() public {
        KraktFactory.LaunchConfig memory config = _cfgFor(address(0), START_CAP, 0, "");
        config.lockDuration = LOCK;
        config.vestDuration = VEST;
        vm.prank(creator);
        (address token,, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(_token("INKL"), config, 1 ether, 1, vm.getBlockTimestamp(), address(0));
        KraktLockBox box = KraktLockBox(payable(d.creatorLock.boxFor(token)));
        assertEq(ERC20(token).balanceOf(address(box)), bought, "the first buy sits in the lock box");
        assertEq(ERC20(token).balanceOf(creator), 0);
        assertEq(box.claimable(), 0, "nothing before the lock ends");
        _skip(LOCK + VEST / 2);
        uint256 half = box.claimable();
        assertGt(half, 0);
        assertLt(half, bought);
        _skip(VEST);
        vm.prank(creator);
        box.claim();
        assertEq(ERC20(token).balanceOf(creator), bought, "everything after the vest");
    }

    function test_rewardsRecipientChangeRenounceAndTheSwitchToHolders() public {
        address token = _launchLanes("INKR", 5_000, 5_000);
        KraktRewards m = _module(token);
        uint256 startingBalance = alice.balance;
        uint256 creatorBefore = creatorWallet.balance;
        for (uint256 i; i < 4; ++i) {
            _buy(token, alice, 2 ether);
            _next();
            _buy(token, bob, 1 ether);
            _next();
        }
        d.ledger.flushProjectFees(token);
        for (uint256 i; i < 6; ++i) {
            d.hook.poke(token);
            _next();
        }
        // A successful automatic distribution can exhaust the claim before claimAll.
        if (alice.balance == startingBalance - 8 ether) {
            vm.prank(alice);
            assertGt(m.claimAll(alice), 0, "manual holder reward");
        }
        assertGt(alice.balance, startingBalance - 8 ether, "holder received ETH");
        assertGt(creatorWallet.balance, creatorBefore, "creator received ETH");
        vm.prank(alice);
        vm.expectRevert(KraktRewards.NothingToClaim.selector);
        m.claimAll(alice);

        // The creator may redirect the wallet lane after the strategy lock.
        _skip(1 days);
        address[] memory r = new address[](1);
        uint16[] memory s = new uint16[](1);
        (r[0], s[0]) = (makeAddr("new wallet"), 10_000);
        vm.prank(creator);
        m.setRecipients(r, s);
        assertEq(m.recipientCount(), 1);

        // Then hand the creator share to holders for good: no manager is left.
        vm.prank(creator);
        m.giveCreatorShareToHolders();
        assertEq(m.manager(), address(0));
        assertEq(m.recipientCount(), 0);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.NotManager.selector);
        m.setRecipients(r, s);
    }

    function test_renouncingKeepsTheLanesAsTheyAre() public {
        address token = _launchLanes("INKN", 10_000, 0);
        KraktRewards m = _module(token);
        vm.prank(creator);
        m.renounceManager();
        assertEq(m.manager(), address(0));
        assertEq(m.recipientCount(), 1, "the wallet lane stays as launched");
        assertFalse(RewardBase(token).rewardsOn());
    }

    function test_socialLaunchesAndReferralsCanBeTurnedOff() public {
        assertFalse(d.factory.socialLaunchEnabled());
        address[] memory none = new address[](0);
        uint16[] memory noShares = new uint16[](0);
        bytes memory social = abi.encode(KraktRewards.Config(10_000, 0, keccak256("x:@krakt"), none, noShares));
        vm.prank(creator);
        vm.expectRevert(KraktFactory.SocialLaunchDisabled.selector);
        d.factory.launch(_token("INKS"), _cfgFor(address(0), START_CAP, 200, social));

        assertFalse(d.referrals.enabled());
        vm.prank(alice);
        vm.expectRevert(KraktReferrals.ReferralUnavailable.selector);
        d.referrals.bind(bob);
        address token = _launchPlain("INKF");
        uint256 before = d.ledger.nativeOwed(treasury);
        vm.prank(alice);
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, alice, vm.getBlockTimestamp(), bob);
        assertEq(d.referrals.referrerOf(alice), address(0), "the router does not bind while referrals are off");
        assertEq(d.ledger.nativeOwed(bob), 0);
        assertGt(d.ledger.nativeOwed(treasury), before, "the whole platform fee goes to the treasury");
    }
}
