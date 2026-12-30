// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {AttackBase, HostileQuote, Reenterer} from "./AttackBase.sol";

/// @dev Verify independent per-asset claim balances and rejection of callbacks into the fee vault.
contract LedgerClaimsTest is AttackBase, RewardTradeFixture {
    uint256 internal constant HOSTILE_CAP = 5_000 ether;

    address internal beneficiary = makeAddr("beneficiary A");
    address internal landing = makeAddr("landing");
    address internal token;

    function setUp() public override {
        super.setUp();
        token = _launchLanes("LC", 5_000, 5_000);
    }

    function _fundAndTrade(address nativeToken, address wallet) internal {
        _enableRewards(d, wallet);
        _rewardTrade(d, nativeToken, alice, 1 ether, true);
        _next();
        _trade(nativeToken, 2, 0.5 ether);
    }

    // ---------------------------------------------------------------- whose balance can be claimed

    function test_claimingSomeoneElsesBalanceFindsNothing() public {
        _fundAndTrade(token, beneficiary);
        uint256 owedWallet = d.ledger.nativeOwed(beneficiary);
        uint256 owedTreasury = d.ledger.nativeOwed(treasury);
        assertGt(owedWallet, 0, "the beneficiary is owed a share");
        assertGt(owedTreasury, 0, "the treasury is owed the rest of the platform fee");
        address[] memory quotes = new address[](1);
        vm.startPrank(attacker);
        // The ledger pays the caller's own balance only; naming the owner as the receiver, or the owner's quote, changes nothing.
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), attacker);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), beneficiary);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), treasury);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuotes(quotes, attacker);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuote(address(0), address(0));
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.claimQuotes(new address[](0), attacker);
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(beneficiary), owedWallet, "the beneficiary's balance is untouched");
        assertEq(d.ledger.nativeOwed(treasury), owedTreasury, "so is the treasury's");
        assertEq(attacker.balance, 1_000_000 ether);
        // The owner of a balance may send it anywhere.
        vm.prank(beneficiary);
        assertEq(d.ledger.claimQuote(address(0), landing), owedWallet);
        assertEq(landing.balance, owedWallet);
        // Not even the protocol owner can take the treasury's balance.
        vm.prank(owner);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), owner);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owedTreasury);
    }

    function test_aBalanceInOneQuoteCannotBeClaimedAsAnother() public {
        _fundAndTrade(token, beneficiary);
        assertGt(d.ledger.nativeOwed(beneficiary), 0);
        // The beneficiary is owed nothing in a token quote, so claiming one pays nothing even though the native balance is large.
        vm.prank(beneficiary);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(quote18), beneficiary);
        assertGt(d.ledger.nativeOwed(beneficiary), 0, "the native balance is still there");
    }

    // ---------------------------------------------------------------- claiming twice

    function test_doubleClaimPaysOnceAndRepeatedQuotesInABatchPayOnce() public {
        _fundAndTrade(token, beneficiary);
        uint256 owed = d.ledger.nativeOwed(beneficiary);
        vm.startPrank(beneficiary);
        assertEq(d.ledger.claimQuote(address(0), beneficiary), owed);
        assertEq(beneficiary.balance, owed);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(0), beneficiary);
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(beneficiary), 0);

        // New fees arrive; a batch that lists the same quote three times pays the balance once.
        _rewardTrade(d, token, alice, 0.5 ether, true);
        uint256 owed2 = d.ledger.nativeOwed(beneficiary);
        assertGt(owed2, 0);
        address[] memory quotes = new address[](3);
        uint256 before = landing.balance;
        vm.prank(beneficiary);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, landing);
        assertEq(amounts[0], owed2, "the first entry carries the balance");
        assertEq(amounts[1], 0, "the repeats find nothing");
        assertEq(amounts[2], 0);
        assertEq(landing.balance - before, owed2, "paid once");
        assertEq(d.ledger.nativeOwed(beneficiary), 0);
    }

    function test_theHooksClaimsAlwaysCoverWhatTheLedgerOwes() public {
        _fundAndTrade(token, beneficiary);
        // The pool manager holds the hook's fee claims; they cover every balance the ledger shows, plus the creator fee.
        uint256 held = manager.balanceOf(address(d.hook), 0);
        uint256 owes = d.ledger.nativeOwed(treasury) + d.ledger.nativeOwed(beneficiary) + d.ledger.projectOwed(token);
        assertGe(held, owes, "the hook holds at least what the ledger owes");
        vm.prank(beneficiary);
        d.ledger.claimQuote(address(0), beneficiary);
        vm.prank(treasury);
        d.ledger.claimQuote(address(0), treasury);
        assertGe(manager.balanceOf(address(d.hook), 0), d.ledger.projectOwed(token), "and the creator fee is still covered");
    }

    // ---------------------------------------------------------------- re-entry from the receiver

    function _reentrantBeneficiary() internal returns (Reenterer wallet) {
        wallet = new Reenterer();
        _fundAndTrade(token, address(wallet));
    }

    function test_reentrantClaimIntoClaimIsRefusedAndPaysOnce() public {
        Reenterer wallet = _reentrantBeneficiary();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        assertGt(owed, 0);
        wallet.arm(address(d.ledger), abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(wallet))));
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(wallet))));
        assertTrue(ok, "the claim pays");
        assertEq(wallet.received(), owed, "paid once, in full");
        assertEq(address(wallet).balance, owed);
        assertFalse(wallet.lastCallOk(), "the nested claim was refused");
        assertEq(bytes4(wallet.lastReturn()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(d.ledger.nativeOwed(address(wallet)), 0);
    }

    function test_reentrantClaimIntoBatchClaimPaysOnce() public {
        Reenterer wallet = _reentrantBeneficiary();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        address[] memory quotes = new address[](1);
        wallet.arm(address(d.ledger), abi.encodeCall(KraktFeeVault.claimQuotes, (quotes, address(wallet))));
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(wallet))));
        assertTrue(ok);
        assertFalse(wallet.lastCallOk());
        assertEq(bytes4(wallet.lastReturn()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(address(wallet).balance, owed);
    }

    function test_aTradeOrPokeFromInsideTheClaimCallbackIsRefused() public {
        Reenterer wallet = _reentrantBeneficiary();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        bytes memory claim = abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(wallet)));
        // The claim runs inside a pool manager unlock, so anything that needs its own unlock cannot run from the callback.
        vm.deal(address(wallet), 2 ether);
        wallet.setCallValue(1 ether);
        wallet.arm(
            address(d.router), abi.encodeCall(KraktRouter.buyExactInput, (token, 1 ether, 1, address(wallet), type(uint256).max, address(0)))
        );
        uint256 before = address(wallet).balance;
        (bool ok,) = wallet.callOut(address(d.ledger), 0, claim);
        assertTrue(ok);
        assertFalse(wallet.lastCallOk(), "a trade cannot open a second unlock");
        assertEq(address(wallet).balance - before, owed, "the claim paid once and the failed buy kept its coin");

        _rewardTrade(d, token, alice, 0.5 ether, true);
        owed = d.ledger.nativeOwed(address(wallet));
        assertGt(owed, 0);
        wallet.setCallValue(0);
        wallet.arm(address(d.hook), abi.encodeCall(KraktHook.poke, (token)));
        (ok,) = wallet.callOut(address(d.ledger), 0, claim);
        assertTrue(ok);
        assertFalse(wallet.lastCallOk(), "a poke cannot open a second unlock either");
    }

    function test_aRefusingReceiverKeepsItsBalanceAndClaimsToAnotherAddress() public {
        Reenterer wallet = _reentrantBeneficiary();
        uint256 owed = d.ledger.nativeOwed(address(wallet));
        wallet.setRefuse(true);
        (bool ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(wallet))));
        assertFalse(ok, "paying a receiver that refuses undoes the claim");
        assertEq(d.ledger.nativeOwed(address(wallet)), owed, "nothing was lost");
        (ok,) = wallet.callOut(address(d.ledger), 0, abi.encodeCall(KraktFeeVault.claimQuote, (address(0), landing)));
        assertTrue(ok);
        assertEq(landing.balance, owed);
    }

    // ---------------------------------------------------------------- a hostile quote token on claim

    HostileQuote internal hq;
    address internal hostileToken;

    function _hostileMarket() internal {
        hq = new HostileQuote(18);
        hq.mint(attacker, 1e30);
        hostileToken = _launch(attacker, "HQC", _cfgFor(address(hq), HOSTILE_CAP, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        _enableRewards(d, beneficiary);
        _rewardTrade(d, hostileToken, attacker, 500 ether, true);
        for (uint256 i; i < 3; ++i) {
            _next();
            vm.prank(attacker);
            d.router.buyExactInput(hostileToken, 500 ether, 1, attacker, type(uint256).max, address(0));
        }
        assertGt(d.ledger.quoteOwed(address(hq), beneficiary), 0, "the beneficiary is owed in the hostile quote");
        assertGt(d.ledger.quoteOwed(address(hq), treasury), 0, "and so is the treasury");
    }

    function _expectRawClaimRefused(address account, address to) internal {
        uint256 beforeUnits = d.ledger.quoteOwed(address(hq), account);
        assertGt(beforeUnits, 0);
        vm.prank(account);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(address(hq), to);
        assertEq(d.ledger.quoteOwed(address(hq), account), beforeUnits);
    }

    function _claimEthIgnoringHostileQuote() internal {
        uint256 raw = d.ledger.quoteOwed(address(hq), beneficiary);
        uint256 owedNative = d.ledger.nativeOwed(beneficiary);
        assertGt(owedNative, 0);
        address[] memory both = new address[](2);
        both[0] = address(hq);
        both[1] = address(0);
        uint256 beforeBalance = beneficiary.balance;
        vm.prank(beneficiary);
        uint256[] memory amounts = d.ledger.claimQuotes(both, beneficiary);
        assertEq(amounts[0], 0);
        assertEq(amounts[1], owedNative);
        assertEq(beneficiary.balance - beforeBalance, owedNative);
        assertEq(d.ledger.nativeOwed(beneficiary), 0);
        assertEq(d.ledger.quoteOwed(address(hq), beneficiary), raw);
    }

    function test_aQuoteThatRefusesTransfersCannotBlockEthOrReleaseUnsoldTokens() public {
        _hostileMarket();
        _fundAndTrade(token, beneficiary);
        hq.setMode(HostileQuote.Mode.RevertsTransfers);
        _expectRawClaimRefused(beneficiary, beneficiary);
        _claimEthIgnoringHostileQuote();
        hq.setMode(HostileQuote.Mode.Honest);
        _expectRawClaimRefused(beneficiary, beneficiary);
        assertEq(hq.balanceOf(beneficiary), 0);
    }

    function test_anUnblockedReceiverCannotBypassTheEthOnlyClaimRule() public {
        _hostileMarket();
        hq.setMode(HostileQuote.Mode.Blocklist);
        hq.setBlocked(beneficiary, true);
        _expectRawClaimRefused(beneficiary, beneficiary);
        _expectRawClaimRefused(beneficiary, landing);
        _expectRawClaimRefused(treasury, treasury);
        assertEq(hq.balanceOf(landing), 0);
        assertEq(hq.balanceOf(treasury), 0);
    }

    function test_anEthClaimNeverTriggersAnUnsoldTokenCallback() public {
        _hostileMarket();
        _fundAndTrade(token, beneficiary);
        uint256 treasuryUnits = d.ledger.quoteOwed(address(hq), treasury);
        hq.setMode(HostileQuote.Mode.Callback);
        hq.setCallback(address(d.ledger), abi.encodeCall(KraktFeeVault.claimQuote, (address(0), address(hq))), true);
        _claimEthIgnoringHostileQuote();
        assertTrue(hq.armed(), "no transfer attempted");
        assertFalse(hq.callbackSucceeded());
        assertEq(d.ledger.quoteOwed(address(hq), treasury), treasuryUnits);
    }

    function test_aTransferTaxCannotConsumeUnsoldCreditsThroughAClaim() public {
        _hostileMarket();
        uint256 held = manager.balanceOf(address(d.hook), uint256(uint160(address(hq))));
        uint256 treasuryUnits = d.ledger.quoteOwed(address(hq), treasury);
        hq.setMode(HostileQuote.Mode.FeeOnTransfer);
        _expectRawClaimRefused(beneficiary, beneficiary);
        assertEq(hq.balanceOf(beneficiary), 0);
        assertEq(d.ledger.quoteOwed(address(hq), treasury), treasuryUnits);
        assertEq(manager.balanceOf(address(d.hook), uint256(uint160(address(hq)))), held);
    }

    function test_aBrokenBalanceReadOrFalseReturnCannotBlockEthClaims() public {
        _hostileMarket();
        _fundAndTrade(token, beneficiary);
        hq.setMode(HostileQuote.Mode.BalanceReverts);
        _expectRawClaimRefused(beneficiary, beneficiary);
        _claimEthIgnoringHostileQuote();
        hq.setMode(HostileQuote.Mode.FalseReturn);
        _expectRawClaimRefused(treasury, treasury);
        uint256 treasuryEth = d.ledger.nativeOwed(treasury);
        assertGt(treasuryEth, 0);
        assertEq(d.ledger.payTreasury(address(0)), treasuryEth);
        hq.setMode(HostileQuote.Mode.Honest);
        assertEq(hq.balanceOf(treasury), 0);
    }
}
