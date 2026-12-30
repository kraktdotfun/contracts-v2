// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The treasury and signed referrer accrue balances per asset on buys and sells alike.
///      Beneficiaries claim ETH independently. Unsold tokens stay in the open conversion batch.
contract ClaimOnlyLedgerTest is SwapBase, RewardTradeFixture {
    address internal trader;
    address internal r1;
    address internal r2;
    address internal r3;
    address internal r4;
    address internal nativeMarket;
    address internal erc20Market;

    function setUp() public override {
        super.setUp();
        trader = alice;
        (r1, r2, r3, r4) = (makeAddr("level 1"), makeAddr("level 2"), makeAddr("level 3"), makeAddr("level 4"));
        nativeMarket = _marketOf(QuoteKind.Native, 0, "CLAIMN");
        erc20Market = _marketOf(QuoteKind.Dec18, 0, "CLAIME");
    }

    function _owed(address quote, address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(quote, who);
    }

    function _referralShare(uint256 platform) internal pure returns (uint256) {
        return platform * 5_000 / BPS;
    }

    /// @dev A router buy by the trader. Returns the platform fee of the trade.
    function _tradeBuy(address market, uint256 amount) internal returns (uint256 platform) {
        vm.recordLogs();
        if (rewardRecipient == address(0)) _buy(market, trader, amount);
        else _rewardTrade(d, market, trader, amount, true);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && e.isBuy);
        return e.platformFee;
    }

    /// @dev A router sell by the trader. Returns the platform fee of the trade.
    function _tradeSell(address market, uint256 tokens) internal returns (uint256 platform) {
        vm.recordLogs();
        _rewardTrade(d, market, trader, tokens, false);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && !e.isBuy);
        return e.platformFee;
    }

    // ---------------------------------------------------------------- accrual

    function test_aBuyAccruesTheTreasuryAndReferrerAndPaysNobody() public {
        _enableRewards(d, r1);
        uint256 treasuryBalance = treasury.balance;
        uint256 r1Balance = r1.balance;
        uint256 platform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        uint256 referral = _referralShare(platform);
        assertEq(_owed(address(0), r1), referral);
        assertEq(_owed(address(0), r2) + _owed(address(0), r3), 0);
        assertEq(_owed(address(0), treasury), platform - referral);
        assertEq(treasury.balance, treasuryBalance, "the treasury was not paid in the trade");
        assertEq(r1.balance, r1Balance, "nor the signed referrer");
        assertEq(address(d.ledger).balance, 0, "the hook backs these credits with pool manager claims");
    }

    function test_aSellCreditsTheReferrerExactlyLikeABuy() public {
        _enableRewards(d, r1);
        uint256 buyPlatform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        uint256 r1After = _owed(address(0), r1);
        uint256 r2After = _owed(address(0), r2);
        uint256 r3After = _owed(address(0), r3);
        uint256 treasuryAfter = _owed(address(0), treasury);
        assertEq(r1After, _referralShare(buyPlatform));
        _next();
        uint256 sellPlatform = _tradeSell(nativeMarket, ERC20(nativeMarket).balanceOf(trader) / 2);
        assertGt(sellPlatform, 0);
        uint256 referral = _referralShare(sellPlatform);
        assertEq(_owed(address(0), r1) - r1After, referral);
        assertEq(_owed(address(0), r2), r2After);
        assertEq(_owed(address(0), r3), r3After);
        assertEq(_owed(address(0), treasury) - treasuryAfter, sellPlatform - referral, "the treasury keeps the rest");
    }

    function test_noLevelOfAManualReferralChainEarnsWithoutSignedAttribution() public {
        vm.prank(owner);
        d.ledger.setShares(5_000, 5_000, 0, 0);
        address[5] memory chain = [trader, r1, r2, r3, r4];
        for (uint256 i; i < 4; ++i) {
            vm.prank(chain[i]);
            d.referrals.bind(chain[i + 1]);
        }
        assertEq(d.referrals.resolve(trader), r1);
        uint256 platform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        assertGt(platform, 0);
        for (uint256 i = 1; i < chain.length; ++i) assertEq(_owed(address(0), chain[i]), 0);
        assertEq(_owed(address(0), treasury), platform);
    }

    function test_accrualIsPerQuoteAndPerBeneficiary() public {
        _enableRewards(d, r1);
        uint256 nativePlatform = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        _next();
        uint256 erc20Platform = _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 n1 = _referralShare(nativePlatform);
        uint256 e1 = _referralShare(erc20Platform);
        assertEq(_owed(address(0), r1), n1, "native balance");
        assertEq(_owed(address(quote18), r1), e1, "ERC-20 balance");
        assertEq(_owed(address(0), treasury), nativePlatform - n1);
        assertEq(_owed(address(quote18), treasury), erc20Platform - e1);
        assertEq(_owed(address(quote6), r1), 0, "no balance in a quote nobody traded");
        assertEq(d.ledger.nativeOwed(r1), n1, "the native view agrees");
        assertEq(quote18.balanceOf(address(d.ledger)), 0, "this hook trade deposits no tokens into the ledger");
    }

    function test_theHooksClaimsCoverEverythingTheLedgerOwes() public {
        _enableRewards(d, r1);
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 owed = _owed(address(quote18), treasury) + _owed(address(quote18), r1) + _owed(address(quote18), r2)
            + _owed(address(quote18), r3);
        assertGe(manager.balanceOf(address(d.hook), uint256(uint160(address(quote18)))), owed);
    }

    // ---------------------------------------------------------------- claims

    function test_unsoldErc20CreditsAccumulateButNeverPayOutInTokens() public {
        _enableRewards(d, r1);
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 owed = _owed(address(quote18), r1);
        assertGt(owed, 0);
        // Neither later trades nor elapsed time convert a raw credit to ETH.
        for (uint256 i; i < 3; ++i) {
            _next();
            _tradeSell(erc20Market, ERC20(erc20Market).balanceOf(trader) / 4);
        }
        _skip(30 days);
        uint256 owedNow = _owed(address(quote18), r1);
        assertGt(owedNow, owed, "the balance grew with later sells");
        address to = makeAddr("erc20 target");
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), to);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.payTreasury(address(quote18));
        assertEq(quote18.balanceOf(to), 0);
        assertEq(_owed(address(quote18), r1), owedNow);
        assertEq(d.ledger.nativeOwed(r1), 0);
        uint256 rawTotal = owedNow + _owed(address(quote18), treasury);
        assertGe(manager.balanceOf(address(d.hook), uint256(uint160(address(quote18)))), rawTotal);
    }

    function test_aTinyBalanceIsClaimableToo() public {
        _enableRewards(d, r1);
        _tradeBuy(nativeMarket, 1_000);
        uint256 owed = _owed(address(0), treasury);
        assertGt(owed, 0);
        assertLt(owed, 100, "far below any payout minimum");
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owed);
    }

    function test_claimQuotesPaysOnlyTheFirstEthEntryAndPreservesRawCredits() public {
        _enableRewards(d, r1);
        _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        _next();
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        uint256 nativeOwed = _owed(address(0), r1);
        uint256 erc20Owed = _owed(address(quote18), r1);
        assertGt(nativeOwed, 0);
        assertGt(erc20Owed, 0);
        address[] memory quotes = new address[](5);
        quotes[0] = address(quote18);
        quotes[1] = address(quote6); // nothing owed
        quotes[2] = address(0);
        quotes[3] = address(quote18); // a repeat
        quotes[4] = address(0); // a repeat
        address to = makeAddr("multi target");
        vm.prank(r1);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, to);
        assertEq(amounts.length, quotes.length);
        assertEq(amounts[0], 0);
        assertEq(amounts[1], 0);
        assertEq(amounts[2], nativeOwed);
        assertEq(amounts[3], 0, "repeated ERC20 assets are skipped too");
        assertEq(amounts[4], 0);
        assertEq(quote18.balanceOf(to), 0);
        assertEq(to.balance, nativeOwed);
        assertEq(_owed(address(0), r1), 0);
        assertEq(_owed(address(quote18), r1), erc20Owed);
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuotes(quotes, to);
    }

    function test_claimQuotesRevertsWhenNothingIsOwedInAnyOfThem() public {
        address[] memory quotes = new address[](2);
        quotes[0] = address(quote18);
        quotes[1] = address(0);
        vm.prank(r1);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuotes(quotes, r1);
    }

    function test_claimQuoteValidatesTheReceiverAndPaysEthOnlyOnce() public {
        _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        _next();
        uint256 ethFee = _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        vm.startPrank(treasury);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuote(address(quote18), address(0));
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), ethFee);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), treasury);
        vm.stopPrank();
    }

    function test_aBeneficiaryClaimsOnlyItsOwnBalance() public {
        _enableRewards(d, r1);
        _tradeBuy(nativeMarket, _unitOf(QuoteKind.Native) * 10);
        uint256 r1Owed = _owed(address(0), r1);
        uint256 treasuryOwed = _owed(address(0), treasury);
        vm.prank(bob);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), bob);
        vm.prank(r1);
        d.ledger.claimQuote(address(0), r1);
        assertEq(_owed(address(0), treasury), treasuryOwed, "the treasury's balance is untouched");
        assertEq(r1.balance, r1Owed);
    }

    function test_treasuryChangePreservesOldRawUnitsAndOnlyRoutesNewFeesToTheNewTreasury() public {
        uint256 oldUnits = _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        address fresh = makeAddr("fresh treasury");
        vm.prank(owner);
        d.ledger.setTreasury(fresh);
        _next();
        uint256 platform = _tradeBuy(erc20Market, _unitOf(QuoteKind.Dec18) * 10);
        assertEq(_owed(address(quote18), fresh), platform);
        vm.prank(treasury);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), treasury);
        assertEq(_owed(address(quote18), treasury), oldUnits);
        assertEq(quote18.balanceOf(treasury), 0);
    }

    // ---------------------------------------------------------------- the market's pending creator fees

    function test_hasWorkAndOverdueReadTheMarketsPendingCreatorFees() public {
        address withFee = _marketOf(QuoteKind.Native, 200, "CLAIMPF");
        assertFalse(d.ledger.hasWork(withFee, address(0), 1));
        assertFalse(d.ledger.overdue(withFee, address(0), 1));
        uint256 threshold = _jobThreshold(withFee);
        // A small trade: the creator fee accrues, below the threshold, and no job runs.
        _buy(withFee, alice, _unitOf(QuoteKind.Native) * 5);
        uint256 pending = d.ledger.projectOwed(withFee);
        assertGt(pending, 0);
        assertLt(pending, threshold);
        assertTrue(d.ledger.hasWork(withFee, address(0), pending));
        assertFalse(d.ledger.hasWork(withFee, address(0), pending + 1));
        assertTrue(d.ledger.overdue(withFee, address(0), pending));
        assertFalse(d.ledger.overdue(withFee, address(0), pending + 1));
        assertTrue(d.ledger.hasWork(withFee, address(0), 0), "a zero threshold counts as reached");
    }

    function test_recordReportsWorkWaitingOnlyAtANonZeroThreshold() public {
        address hook = address(d.hook);
        vm.startPrank(hook);
        assertFalse(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 5, 0), "a zero threshold never says waiting");
        assertFalse(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 4, 10));
        assertTrue(d.ledger.record(nativeMarket, address(0), address(0), address(0), 0, 1, 10), "5 + 4 + 1 reaches the threshold");
        vm.stopPrank();
        assertEq(d.ledger.projectOwed(nativeMarket), 10);
    }
}
