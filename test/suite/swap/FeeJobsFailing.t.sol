// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev A receiver that refuses any native coin.
contract RefusingReceiver {
    receive() external payable {
        revert("no coin");
    }

    function claim(KraktFeeVault ledger, address to) external returns (uint256) {
        return ledger.claimQuote(address(0), to);
    }
}

/// @dev A receiver that needs more than the 2,300 gas a plain transfer gives.
contract GreedyReceiver {
    uint256 public hits;

    receive() external payable {
        hits += 1;
        hits += 1;
    }

    function claim(KraktFeeVault ledger, address to) external returns (uint256) {
        return ledger.claimQuote(address(0), to);
    }
}

/// @dev Jobs that run out of their gas allowance: the hook is built with a job gas far below what a job needs.
contract TinyJobGasTest is SwapBase {
    address internal token;
    uint256 internal unit;

    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        config.jobGas = 60_000;
    }

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 200, "TINYGAS");
        unit = _unitOf(QuoteKind.Native);
    }

    function _failedJobs(Vm.Log[] memory logs) internal view returns (uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.hook) && logs[i].topics[0] == KraktHook.JobFailed.selector) ++count;
        }
    }

    function test_aJobThatRunsOutOfGasLeavesTheTradeIntact() public {
        assertEq(d.hook.JOB_GAS(), 60_000);
        uint256 volume = unit * 1_000;
        vm.recordLogs();
        vm.prank(alice);
        (uint256 spent, uint256 got) = d.router.buyExactInput{value: volume}(token, volume, 1, alice, vm.getBlockTimestamp(), address(0));
        assertEq(_failedJobs(vm.getRecordedLogs()), 1, "the job failed and said so");
        assertEq(spent, volume);
        assertEq(got, ERC20Like(token).balanceOf(alice));
        assertGt(got, 0);
        assertGt(d.ledger.projectOwed(token), 0, "the failed job paid nothing");
    }

    function test_aFailingJobNeverBlocksLaterTradesOrPokes() public {
        uint256 volume = unit * 1_000;
        uint256 failed;
        vm.recordLogs();
        for (uint256 i; i < 6; ++i) {
            vm.prank(alice);
            (uint256 spent,) = d.router.buyExactInput{value: volume}(token, volume, 1, alice, vm.getBlockTimestamp(), address(0));
            assertEq(spent, volume, "every trade goes through");
            _next();
        }
        failed = _failedJobs(vm.getRecordedLogs());
        assertGe(failed, 2);
        // Sells work as well.
        uint256 tokens = ERC20Like(token).balanceOf(alice);
        _gswap(token, alice, false, -int256(tokens / 3), 0);
        // A poke is not held to the trade's job allowance, so it does the work the trades could not.
        assertGt(d.ledger.projectOwed(token), 0);
        // Each poke runs one job step, starting from a rotating one; the step that pays the module comes within two pokes.
        for (uint256 i; i < 3 && d.ledger.projectOwed(token) != 0; ++i) {
            d.hook.poke(token);
        }
        assertEq(d.ledger.projectOwed(token), 0, "the pokes sent the waiting fees to the module");
    }

    function test_aSmallTradeStillCarriesNoJobEvenWhenJobsFail() public {
        uint256 volume = unit * 1_000;
        vm.prank(alice);
        d.router.buyExactInput{value: volume}(token, volume, 1, alice, vm.getBlockTimestamp(), address(0));
        _next();
        vm.recordLogs();
        vm.prank(bob);
        d.router.buyExactInput{value: unit}(token, unit, 1, bob, vm.getBlockTimestamp(), address(0));
        assertEq(_failedJobs(vm.getRecordedLogs()), 0);
    }
}

interface ERC20Like {
    function balanceOf(address) external view returns (uint256);
}

/// @dev The claim-only ledger with receivers that refuse or cannot take the coin: nothing is paid inside a trade, so a bad
///      receiver can never hurt a trade; its own claim reverts whole and leaves its balance, and it claims to another address.
contract ClaimFailuresTest is SwapBase, RewardTradeFixture {
    address internal token;
    address internal trader;
    // 5 coins of volume: well above any minimum, so every beneficiary is owed something.
    uint256 internal constant BIG = 5 ether;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 0, "PAYFAIL");
        trader = makeAddr("trader");
        vm.deal(trader, 1_000 ether);
    }

    function _buyBig(address who, uint256 amount) internal returns (Vm.Log[] memory) {
        vm.recordLogs();
        if (rewardRecipient != address(0)) {
            _rewardTrade(d, token, who, amount, true);
        } else {
            vm.prank(who);
            d.router.buyExactInput{value: amount}(token, amount, 1, who, vm.getBlockTimestamp(), address(0));
        }
        return vm.getRecordedLogs();
    }

    function test_theTreasuryIsNotPaidInsideALargeTradeAndClaimsItsWholeBalance() public {
        address treasury_ = d.ledger.treasury();
        uint256 before = treasury_.balance;
        Vm.Log[] memory logs = _buyBig(trader, BIG);
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != KraktFeeVault.QuoteClaimed.selector, "no claim event inside a trade");
        }
        assertEq(treasury_.balance, before, "nothing was paid to the treasury");
        // Every market pays the 1% platform fee, creator fee or not.
        uint256 owed = _feeWithin(BIG, 100);
        assertEq(d.ledger.quoteOwed(address(0), treasury_), owed);
        address to = makeAddr("treasury target");
        vm.prank(treasury_);
        assertEq(d.ledger.claimQuote(address(0), to), owed);
        assertEq(to.balance, owed);
        assertEq(d.ledger.quoteOwed(address(0), treasury_), 0);
    }

    function test_aReceiverThatRefusesTheCoinDoesNotBlockTheTradeAndKeepsItsBalance() public {
        RefusingReceiver refuser = new RefusingReceiver();
        _enableRewards(d, address(refuser));
        _buyBig(trader, BIG);
        uint256 owed = d.ledger.quoteOwed(address(0), address(refuser));
        assertGt(owed, 0, "the beneficiary's share waits in the ledger");
        assertEq(address(refuser).balance, 0, "nothing was paid and nothing was lost");
        // The claim to itself fails whole and changes nothing.
        vm.expectRevert();
        refuser.claim(d.ledger, address(refuser));
        assertEq(d.ledger.quoteOwed(address(0), address(refuser)), owed, "the balance is still owed");
    }

    function test_theBeneficiaryClaimsToAnyAddressAfterARefusedClaim() public {
        RefusingReceiver refuser = new RefusingReceiver();
        _enableRewards(d, address(refuser));
        for (uint256 i; i < 4; ++i) {
            _buyBig(trader, BIG);
            _next();
        }
        uint256 owed = d.ledger.quoteOwed(address(0), address(refuser));
        assertGt(owed, 0);
        vm.expectRevert();
        refuser.claim(d.ledger, address(refuser));
        address to = makeAddr("claim target");
        assertEq(refuser.claim(d.ledger, to), owed);
        assertEq(to.balance, owed);
        assertEq(d.ledger.quoteOwed(address(0), address(refuser)), 0);
    }

    function test_aReceiverThatNeedsMoreThanTheStipendIsPaidWithFullGas() public {
        GreedyReceiver greedy = new GreedyReceiver();
        _enableRewards(d, address(greedy));
        _buyBig(trader, BIG);
        uint256 owed = d.ledger.quoteOwed(address(0), address(greedy));
        assertGt(owed, 0);
        assertEq(greedy.hits(), 0, "not called inside the trade");
        assertEq(greedy.claim(d.ledger, address(greedy)), owed);
        assertEq(address(greedy).balance, owed);
        assertEq(greedy.hits(), 2);
    }

    function test_theTreasuryMayNeedMoreGasThanAStipend() public {
        GreedyReceiver greedy = new GreedyReceiver();
        vm.prank(owner);
        d.ledger.setTreasury(address(greedy));
        _buyBig(trader, BIG);
        assertEq(address(greedy).balance, 0, "not paid inside the trade");
        // Every market pays the 1% platform fee, creator fee or not.
        assertEq(greedy.claim(d.ledger, address(greedy)), _feeWithin(BIG, 100));
        assertEq(address(greedy).balance, _feeWithin(BIG, 100));
        assertEq(greedy.hits(), 2);
    }

    function test_theHookStillHoldsWhatTheLedgerOwes() public {
        RefusingReceiver refuser = new RefusingReceiver();
        _enableRewards(d, address(refuser));
        for (uint256 i; i < 5; ++i) {
            _buyBig(trader, BIG);
            _next();
        }
        uint256 owed = d.ledger.quoteOwed(address(0), address(refuser)) + d.ledger.quoteOwed(address(0), d.ledger.treasury());
        assertGe(manager.balanceOf(address(d.hook), 0), owed);
    }
}
