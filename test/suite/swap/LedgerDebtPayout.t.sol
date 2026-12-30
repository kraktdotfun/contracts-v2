// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktBase} from "../KraktBase.sol";
import {DebtHookQuote, DebtReceiver} from "./DebtActors.sol";

/// @dev Exercise the pool manager unlock during ETH redemption. The inherited token callback also
///      detects an unintended payout of a raw credit.
contract NativeDebtReceiver is DebtReceiver {
    constructor(IPoolManager manager_, address quote_) DebtReceiver(manager_, quote_) {}

    receive() external payable {
        ++received;
        if (!armed) return;
        armed = false;
        manager.take(Currency.wrap(address(0)), address(this), 1);
        ++debts;
    }
}

/// @dev A receiver opening an unsettled debt can only block its own ETH redemption.
///      Claims must never trigger a transfer callback on an unsold quote token.
contract LedgerDebtPayoutTest is KraktBase, RewardTradeFixture {
    uint256 internal constant VOLUME = 3_000 ether;

    DebtHookQuote internal hq;
    DebtReceiver internal receiver;
    address internal token;
    address internal trader = makeAddr("trader");

    function setUp() public override {
        super.setUp();
        hq = new DebtHookQuote();
        receiver = new NativeDebtReceiver(manager, address(hq));
        hq.setHooked(address(receiver), true);
        hq.mint(trader, 1e30);
        hq.mint(bob, 1e30);
        token = _launch(creator, "DEBT", _cfgFor(address(hq), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        _enableRewards(d, address(receiver));
    }

    function _trade(address who) internal returns (uint256 got) {
        got = _rewardTrade(d, token, who, VOLUME, true);
        _next();
    }

    function _fundEth() internal returns (uint256 owed) {
        _rewardTrade(d, _launchPlain("DETH"), alice, 1 ether, true);
        owed = d.ledger.nativeOwed(address(receiver));
        assertGt(owed, 0);
    }

    function _owedByReceiver() internal view returns (uint256) {
        return d.ledger.quoteOwed(address(hq), address(receiver));
    }

    function test_aTradeNeverCallsTheReceiverAndTheBalanceAccrues() public {
        receiver.setArmed(true);
        for (uint256 i; i < 3; ++i) {
            assertGt(_trade(trader), 0, "the trade went through");
        }
        assertGt(_owedByReceiver(), 0, "the signed referral share accrued");
        assertEq(hq.balanceOf(address(receiver)), 0, "nothing was paid");
        assertEq(receiver.received(), 0, "the receiver was never called inside a trade");
        assertEq(receiver.debts(), 0);
    }

    function test_unsoldTokensCannotTriggerAReceiverCallbackEvenWithEthAvailable() public {
        receiver.setArmed(true);
        _trade(trader);
        uint256 raw = _owedByReceiver();
        assertGt(raw, 0);
        uint256 ethOwed = _fundEth();
        address[] memory quotes = new address[](1);
        quotes[0] = address(hq);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        receiver.claimQuotes(d.ledger, quotes, address(receiver));
        assertEq(_owedByReceiver(), raw);
        assertEq(d.ledger.nativeOwed(address(receiver)), ethOwed);
        assertEq(hq.balanceOf(address(receiver)), 0);
        assertEq(receiver.received(), 0);
        assertTrue(receiver.armed());
    }

    function test_aClaimToAReceiverThatOpensADebtRevertsAndKeepsTheBalance() public {
        receiver.setArmed(true);
        uint256 owed = _fundEth();
        address[] memory quotes = new address[](1);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        receiver.claimQuotes(d.ledger, quotes, address(receiver));
        assertEq(d.ledger.nativeOwed(address(receiver)), owed);
        assertEq(address(receiver).balance, 0);
        assertEq(receiver.debts(), 0, "the debt the callback opened was undone with the claim");
        assertTrue(receiver.armed(), "so was its change of state");
    }

    function test_claimQuotesPaysEthToAnotherAddressAndLeavesTokensUntouched() public {
        receiver.setArmed(true);
        _trade(trader);
        _trade(trader);
        uint256 raw = _owedByReceiver();
        uint256 owed = _fundEth();
        address to = makeAddr("claim target");
        address[] memory quotes = new address[](2);
        (quotes[0], quotes[1]) = (address(hq), address(0));
        uint256[] memory amounts = receiver.claimQuotes(d.ledger, quotes, to);
        assertEq(amounts.length, 2);
        assertEq(amounts[0], 0);
        assertEq(amounts[1], owed);
        assertEq(to.balance, owed);
        assertEq(hq.balanceOf(to), 0);
        assertEq(_owedByReceiver(), raw);
        assertEq(d.ledger.nativeOwed(address(receiver)), 0);
        assertEq(receiver.received(), 0);
    }

    function test_aReceiverThatNeverOpensADebtIsPaidToItselfWhenItClaims() public {
        uint256 owed = _fundEth();
        address[] memory quotes = new address[](1);
        uint256[] memory amounts = receiver.claimQuotes(d.ledger, quotes, address(receiver));
        assertEq(amounts[0], owed);
        assertEq(address(receiver).balance, owed);
        assertEq(receiver.received(), 1, "called back once, opened nothing");
        assertEq(d.ledger.nativeOwed(address(receiver)), 0);
    }

    function test_otherBeneficiariesClaimWhileTheReceiverIsRefused() public {
        receiver.setArmed(true);
        _trade(trader);
        for (uint256 i; i < 3; ++i) {
            _trade(bob);
        }
        uint256 treasuryRaw = d.ledger.quoteOwed(address(hq), treasury);
        assertGt(treasuryRaw, 0);
        uint256 receiverEth = _fundEth();
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        receiver.claimQuotes(d.ledger, new address[](1), address(receiver));
        uint256 treasuryOwed = d.ledger.nativeOwed(treasury);
        assertGt(treasuryOwed, 0);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), treasuryOwed);
        assertEq(d.ledger.nativeOwed(address(receiver)), receiverEth);
        assertEq(d.ledger.quoteOwed(address(hq), treasury), treasuryRaw);
        assertEq(hq.balanceOf(treasury), 0);
        assertEq(hq.balanceOf(address(receiver)), 0);
    }

    function test_claimQuotesRefusesWhenNothingIsOwed() public {
        address to = makeAddr("claim target");
        address[] memory quotes = new address[](1);
        quotes[0] = address(hq);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        receiver.claimQuotes(d.ledger, quotes, to);
    }

    function test_theHookIsTheOnlyCallerOfRecord() public {
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.record(token, address(hq), address(0), address(0), 1, 0, 1);
    }

    function test_theHookIsTheOnlyCallerOfPayModule() public {
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.payModule(token, address(hq), address(0), 1);
    }
}
