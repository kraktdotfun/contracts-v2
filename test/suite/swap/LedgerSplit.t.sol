// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktReferrals} from "../../../src/fees/KraktReferrals.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev Verify unsigned fee allocation, claim ownership, and changes to the fees of future trades.
contract LedgerSplitTest is SwapBase, RewardTradeFixture {
    address internal token;
    address internal trader;
    address internal r1;
    address internal r2;
    uint256 internal constant AMOUNT = 0.4999 ether;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 0, "LEDGER");
        (trader, r1, r2) = (makeAddr("trader"), makeAddr("referrer"), makeAddr("referrer of the referrer"));
        vm.prank(owner);
        d.referrals.setEnabled(true);
        vm.prank(r1);
        d.referrals.bind(r2);
        vm.prank(owner);
        d.referrals.setEnabled(false);
        vm.deal(trader, 100 ether);
    }

    function _bind() internal {
        vm.prank(trader);
        d.referrals.bind(r1);
    }

    function _enableReferralShare(uint16 share) internal {
        vm.startPrank(owner);
        d.referrals.setEnabled(true);
        d.ledger.setShares(10_000 - share, share, 0, 0);
        vm.stopPrank();
    }

    function _owed(address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(address(0), who);
    }

    /// @dev One router buy by `trader` of `amount`; returns the platform fee the Buy event reports.
    function _tradeAndPlatformFee(uint256 amount) internal returns (uint256 platform) {
        vm.recordLogs();
        if (rewardRecipient != address(0)) {
            _rewardTrade(d, token, trader, amount, true);
        } else {
            vm.prank(trader);
            d.router.buyExactInput{value: amount}(token, amount, 1, trader, vm.getBlockTimestamp(), address(0));
        }
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertEq(e.projectFee, 0);
        assertEq(e.referrer, address(0), "the hook never names a referrer itself");
        return e.platformFee;
    }

    function test_noReferrerSendsTheWholePlatformFeeToTheTreasury() public {
        _enableReferralShare(5_000);
        address treasury_ = d.ledger.treasury();
        uint256 before = _owed(treasury_);
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertEq(platform, _feeWithin(AMOUNT, 100), "platform fee on a 0% creator-fee market is ceil(A * 1%)");
        assertEq(_owed(treasury_) - before, platform);
        assertEq(_owed(r1), 0);
    }

    function test_withReferralsOffBindingIsRefusedAndTreasuryGetsEverything() public {
        vm.startPrank(owner);
        d.referrals.setEnabled(false);
        d.ledger.setShares(10_000, 0, 0, 0);
        vm.stopPrank();
        vm.prank(trader);
        vm.expectRevert(KraktReferrals.ReferralUnavailable.selector);
        d.referrals.bind(r1);
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), 0);
        assertEq(_owed(d.ledger.treasury()), platform);
    }

    function test_aBoundReferrerWithoutASignatureLeavesTheWholeFeeToTreasury() public {
        _enableReferralShare(5_000);
        _bind();
        assertEq(d.referrals.resolve(trader), r1);
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertGt(platform, 0);
        assertEq(_owed(r1), 0);
        assertEq(_owed(r2), 0);
        assertEq(_owed(d.ledger.treasury()), platform);
    }

    function test_aBindingDoesNotEmitAReferralCredit() public {
        _enableReferralShare(2_000);
        _bind();
        vm.recordLogs();
        vm.prank(trader);
        d.router.buyExactInput{value: AMOUNT}(token, AMOUNT, 1, trader, vm.getBlockTimestamp(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        TradeEvent memory e = _lastTradeEvent(logs);
        assertGt(e.platformFee, 0);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.ledger)) {
                assertTrue(logs[i].topics[0] != KraktFeeVault.ReferralCredited.selector, "no unsigned referral credit");
            }
        }
    }

    function test_disablingTheRegistryKeepsBindingsAndDoesNotChangeUnsignedFees() public {
        _enableReferralShare(5_000);
        _bind();
        uint256 first = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), 0);
        vm.prank(owner);
        d.referrals.setEnabled(false);
        _next();
        uint256 second = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), 0);
        assertEq(_owed(d.ledger.treasury()), first + second);
        assertEq(d.referrals.referrerOf(trader), r1, "the binding stays");
    }

    function test_creditsAcrossSeveralTradesAddUpExactly() public {
        _enableRewards(d, r1);
        uint256 sum;
        uint256 total;
        for (uint256 i; i < 3; ++i) {
            uint256 platform = _tradeAndPlatformFee(AMOUNT / (i + 1) + i);
            (sum, total) = (sum + platform * 5_000 / BPS, total + platform);
            _next();
        }
        assertEq(_owed(r1), sum);
        assertEq(_owed(d.ledger.treasury()), total - sum);
    }

    function test_theHookHoldsAtLeastWhatTheLedgerOwes() public {
        _enableRewards(d, r1);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(d.ledger.treasury()) + _owed(r1) + d.ledger.projectOwed(token);
        assertGe(manager.balanceOf(address(d.hook), 0), owed, "the hook's claims cover every credit");
    }

    // ---------------------------------------------------------------- owner setters

    function test_aNewShareAppliesToLaterTradesOnly() public {
        _enableRewards(d, r1);
        uint256 first = _tradeAndPlatformFee(AMOUNT);
        vm.expectEmit(false, false, false, true, address(d.ledger));
        emit KraktFeeVault.SharesSet(8_000, 2_000, 0, 0);
        vm.prank(owner);
        d.ledger.setShares(8_000, 2_000, 0, 0);
        (, uint16 referral,,) = d.ledger.shares();
        assertEq(referral, 2_000);
        _next();
        uint256 second = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), first * 5_000 / BPS + second * 2_000 / BPS);
    }

    function test_zeroReferralShareSendsEverythingToTheTreasury() public {
        _enableReferralShare(0);
        _bind();
        uint256 platform = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(r1), 0);
        assertEq(_owed(d.ledger.treasury()), platform);
    }

    function test_sharesMustSumToTheEntireFee() public {
        vm.startPrank(owner);
        d.ledger.setShares(0, 10_000, 0, 0);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.setShares(5_000, 1_000, 1_000, 3_001);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.setShares(5_000, 1_000, 1_000, 2_999);
        vm.stopPrank();
        (, uint16 referral,,) = d.ledger.shares();
        assertEq(referral, 10_000);
    }

    function test_onlyTheOwnerSetsTheShareTheProgramAndTheTreasury() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.setShares(9_000, 1_000, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.setAttributionSigner(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.routeAllToTreasury();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.referrals.setEnabled(true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        d.ledger.setTreasury(alice);
        vm.stopPrank();
    }

    function test_newTreasuryReceivesLaterFeesAndTheOldKeepsWhatItWasOwed() public {
        address oldTreasury = d.ledger.treasury();
        uint256 first = _tradeAndPlatformFee(AMOUNT);
        address fresh = makeAddr("new treasury");
        vm.expectEmit(true, false, false, true, address(d.ledger));
        emit KraktFeeVault.TreasurySet(fresh);
        vm.prank(owner);
        d.ledger.setTreasury(fresh);
        assertEq(d.ledger.treasury(), fresh);
        _next();
        uint256 second = _tradeAndPlatformFee(AMOUNT);
        assertEq(_owed(oldTreasury), first, "what the old treasury was owed stays with it");
        assertEq(_owed(fresh), second);
    }

    function test_treasuryCannotBeZero() public {
        vm.prank(owner);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.setTreasury(address(0));
    }

    // ---------------------------------------------------------------- claims

    function test_aBeneficiaryClaimsItsWholeBalanceToAnyAddress() public {
        _enableRewards(d, r1);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(r1);
        assertGt(owed, 0);
        address to = makeAddr("claim target");
        vm.expectEmit(true, true, true, true, address(d.ledger));
        emit KraktFeeVault.QuoteClaimed(address(0), r1, to, owed);
        vm.prank(r1);
        assertEq(d.ledger.claimQuote(address(0), to), owed);
        assertEq(to.balance, owed);
        assertEq(_owed(r1), 0);
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), to);
    }

    function test_claimRefusesAZeroReceiverAndNothingOwed() public {
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuote(address(0), address(0));
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), r1);
    }

    function test_claimQuotesPaysEachQuoteOnceAndSkipsEmptyOnes() public {
        _enableRewards(d, r1);
        _tradeAndPlatformFee(AMOUNT);
        uint256 owed = _owed(r1);
        address[] memory quotes = new address[](3);
        quotes[0] = address(quote18);
        quotes[1] = address(0);
        quotes[2] = address(0);
        address to = makeAddr("claim target");
        vm.prank(r1);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, to);
        assertEq(amounts[0], 0);
        assertEq(amounts[1], owed);
        assertEq(amounts[2], 0, "a repeated quote is paid once");
        assertEq(to.balance, owed);
    }

    function test_claimQuotesRefusesEmptyListsZeroReceiversAndNothingOwed() public {
        address[] memory none = new address[](0);
        address[] memory one = new address[](1);
        vm.startPrank(r1);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuotes(none, r1);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuotes(one, address(0));
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuotes(one, r1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- hook-only entry points

    function test_ledgerEntryPointsAreForTheHookOnly() public {
        vm.startPrank(alice);
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.record(token, address(0), alice, bob, 1, 1, 1);
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.payModule(token, address(0), alice, 1);
        vm.stopPrank();
    }

    function test_ledgerRefusesPlainNativeTransfers() public {
        // Native swap fees must enter through the authorized swap deposit function.
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(d.ledger).call{value: 1}("");
        assertFalse(ok);
        assertEq(address(d.ledger).balance, 0);
    }

    function test_theRemovedPayoutQueueIsGone() public {
        for (uint256 i; i < 6; ++i) {
            string[6] memory sigs = ["payNext(address)", "payStep(address,address,uint256)", "requeue(address,address)", "PAY_GAS()", "PAY_COOLDOWN()", "credits(address,address)"];
            (bool ok,) = address(d.ledger).call(abi.encodeWithSignature(sigs[i]));
            assertFalse(ok, sigs[i]);
        }
    }

    function test_flushWithNothingOwedAndViews() public {
        assertEq(d.ledger.flushProjectFees(token), 0);
        assertEq(d.ledger.hook(), address(d.hook));
        assertEq(address(d.ledger.referrals()), address(d.referrals));
        assertFalse(d.ledger.overdue(token, address(0), 1));
        assertTrue(d.ledger.hasWork(token, address(0), 0), "a zero threshold counts as reached");
        assertFalse(d.ledger.hasWork(token, address(0), 1));
    }
}
