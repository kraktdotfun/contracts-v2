// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktReferrals} from "../../../src/fees/KraktReferrals.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {RealKraktForkTest} from "./RealKrakt.fork.t.sol";

interface IV1ReferralConfig {
    function setReferralShare(uint16 shareBps) external;
}

/// @dev The V1 owner actions in these tests are confined to Foundry's local Ink fork.
contract UnifiedV1FeesForkTest is RealKraktForkTest {
    enum Proof {
        None,
        Valid,
        BadSignature
    }

    uint256 private nonce;

    function _activateOnFork(uint16 oldReferralShare) private {
        assertTrue(forked);
        vm.startPrank(FIRST_VAULT.owner());
        IV1ReferralConfig(address(FIRST_VAULT)).setReferralShare(oldReferralShare);
        FIRST_VAULT.setTreasury(address(d.ledger));
        vm.stopPrank();
        assertEq(d.converter.v1RewardsActive(), oldReferralShare == 0);
    }

    function _proof(KraktSwap.Order memory order, KraktSwap.Path[] memory paths, Proof mode) private returns (bytes memory proof) {
        if (mode == Proof.None) return "";
        KraktFeeVault.Attribution memory a = KraktFeeVault.Attribution(bob, carol, address(0), ++nonce, block.timestamp + 5 minutes);
        bytes32 digest = d.ledger.attributionDigest(address(d.swap), alice, keccak256(abi.encode(order, paths)), a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("attribution signer")), digest);
        proof = bytes.concat(abi.encode(a), abi.encodePacked(r, s, v));
        if (mode == Proof.BadSignature) proof[224] = 0xff;
    }

    /// @dev Compare attribution against the first Hook event, independently of any fees its background jobs accrue.
    function _hopFee(Vm.Log[] memory logs, address hook, address token, bool buy) private pure returns (uint256) {
        bytes32 sig = buy ? KraktHook.Buy.selector : KraktHook.Sell.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != hook || logs[i].topics.length != 4 || logs[i].topics[0] != sig) continue;
            if (address(uint160(uint256(logs[i].topics[1]))) != token) continue;
            (,,, uint256 fee,,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            assertGt(fee, 0);
            return fee;
        }
        revert("missing Hook trade");
    }

    function _tradeV1(bool buy, uint256 amount, Proof mode) private returns (uint256 out, uint256 fee) {
        PoolKey memory pool = KraktLiquidity(d.burner.adapter()).poolKey(KRAKT);
        KraktSwap.Order memory order = KraktSwap.Order(buy ? ETH : KRAKT, buy ? KRAKT : ETH, amount, 1, buy, block.timestamp);
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), order.from, order.to, pool.fee, pool.tickSpacing, address(pool.hooks));
        bytes memory proof = _proof(order, paths, mode);
        if (!buy) {
            vm.prank(alice);
            ERC20(KRAKT).approve(address(d.swap), amount);
        }
        vm.recordLogs();
        vm.prank(alice);
        if (mode == Proof.None) out = d.swap.swap{value: buy ? amount : 0}(order, paths);
        else out = d.swap.swapWithRewards{value: buy ? amount : 0}(order, paths, proof);
        assertGt(out, 0);
        fee = _hopFee(vm.getRecordedLogs(), INK_V1_HOOK, KRAKT, buy);
        if (mode != Proof.None) assertEq(d.ledger.usedAttribution(alice, nonce), mode == Proof.Valid);
        _next();
    }

    function _assertFallback() private view {
        uint256 received = address(d.ledger).balance;
        assertGt(received, 0);
        assertEq(_platformOwed(ETH), received);
        assertApproxEqAbs(_buybackOwed(ETH), received * 3 / 10, 3);
        assertEq(d.ledger.nativeOwed(bob), 0);
        assertEq(d.ledger.nativeOwed(carol), 0);
        assertEq(FIRST_VAULT.quoteOwed(ETH, address(d.ledger)), 0);
    }

    function test_v1KraktSwapBeforeActivationOnlyCreditsTheOldTreasury() public {
        address old = FIRST_VAULT.treasury();
        uint256 before = FIRST_VAULT.quoteOwed(ETH, old);
        assertFalse(d.converter.v1RewardsActive());
        _tradeV1(true, 0.02 ether, Proof.Valid);
        assertGt(FIRST_VAULT.quoteOwed(ETH, old), before);
        assertEq(FIRST_VAULT.treasury(), old);
        assertEq(address(d.ledger).balance, 0);
        assertEq(_platformOwed(ETH), 0);
        assertEq(d.ledger.nativeOwed(bob), 0);
        assertEq(d.ledger.nativeOwed(carol), 0);
    }

    function test_v1SignedBuyIsolatesUnrelatedFeesAndPreservesOldTreasuryCredit() public {
        address old = FIRST_VAULT.treasury();
        _buyReal(alice, 0.02 ether);
        uint256 oldCredit = FIRST_VAULT.quoteOwed(ETH, old);
        assertGt(oldCredit, 0);
        _activateOnFork(0);
        _next();
        _buyReal(alice, 0.04 ether);
        uint256 unrelated = FIRST_VAULT.quoteOwed(ETH, address(d.ledger));
        assertGt(unrelated, 0);
        _next();
        (, uint256 fee) = _tradeV1(true, 0.01 ether, Proof.Valid);
        assertEq(FIRST_VAULT.quoteOwed(ETH, old), oldCredit);
        assertEq(FIRST_VAULT.quoteOwed(ETH, address(d.ledger)), 0);
        uint256 received = address(d.ledger).balance;
        assertGe(received, unrelated + fee);
        uint256 reward = fee / 10;
        assertEq(d.ledger.nativeOwed(bob), reward);
        assertEq(d.ledger.nativeOwed(carol), reward);
        assertEq(_platformOwed(ETH) + 2 * reward, received);
        assertApproxEqAbs(_buybackOwed(ETH), received * 3 / 10, 1);

        uint256 before = bob.balance;
        vm.prank(bob);
        assertEq(d.ledger.claimQuote(ETH, bob), reward);
        assertEq(bob.balance - before, reward);
        assertEq(d.ledger.nativeOwed(bob), 0);
        assertEq(d.ledger.nativeOwed(carol), reward);
        uint256 burn = _buybackOwed(ETH);
        uint256 funded = address(d.burner).balance;
        vm.prank(alice);
        assertEq(d.ledger.payBuyback(ETH), burn);
        assertEq(address(d.burner).balance - funded, burn);
    }

    function test_v1SignedSellRewardsOnlyThatHopAfterAnUnsignedBuy() public {
        _activateOnFork(0);
        (uint256 bought,) = _tradeV1(true, 0.03 ether, Proof.None);
        _assertFallback();
        (, uint256 fee) = _tradeV1(false, bought / 2, Proof.Valid);
        uint256 reward = d.ledger.nativeOwed(bob);
        assertGt(reward, 0);
        // Net sell output can correspond to two adjacent gross amounts. Round ambiguous units toward treasury.
        assertLe(reward, fee / 10);
        assertApproxEqAbs(reward, fee / 10, 1);
        assertEq(d.ledger.nativeOwed(carol), reward);
        assertEq(_platformOwed(ETH) + reward * 2, address(d.ledger).balance);
        assertEq(FIRST_VAULT.quoteOwed(ETH, address(d.ledger)), 0);
    }

    function test_earlierHookCannotChargeBothThePoolFeeAndARouterSurcharge() public {
        _activateOnFork(0);
        vm.prank(owner);
        d.swap.setChargesPlatformFee(INK_V1_HOOK, false);
        uint256 before = alice.balance;
        (, uint256 fee) = _tradeV1(true, 0.02 ether, Proof.Valid);
        assertEq(before - alice.balance, 0.02 ether);
        assertEq(d.ledger.nativeOwed(bob), fee / 10);
        assertEq(d.ledger.nativeOwed(carol), fee / 10);
    }

    function test_v1BadProofAndPlainSaleStillSettleWithFallback() public {
        _activateOnFork(0);
        (uint256 bought,) = _tradeV1(true, 0.02 ether, Proof.BadSignature);
        _assertFallback();
        uint256 before = address(d.ledger).balance;
        _tradeV1(false, bought / 2, Proof.None);
        assertGt(address(d.ledger).balance, before);
        _assertFallback();
    }

    function test_mixedV1AndV2HopsSettleIntoOneNativeClaim() public {
        uint256 amount = _buyReal(alice, 0.02 ether) / 2;
        address token = _launchPlain("MIXED");
        _activateOnFork(0);
        PoolKey memory first = KraktLiquidity(d.burner.adapter()).poolKey(KRAKT);
        PoolKey memory second = d.adapter.poolKey(token);
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](2);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), KRAKT, ETH, first.fee, first.tickSpacing, address(first.hooks));
        paths[0].hops[1] = KraktSwap.Hop(address(manager), ETH, token, second.fee, second.tickSpacing, address(second.hooks));
        KraktSwap.Order memory order = KraktSwap.Order(KRAKT, token, amount, 1, false, block.timestamp);
        bytes memory proof = _proof(order, paths, Proof.Valid);
        vm.prank(alice);
        ERC20(KRAKT).approve(address(d.swap), amount);
        vm.recordLogs();
        vm.prank(alice);
        assertGt(d.swap.swapWithRewards(order, paths, proof), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fee1 = _hopFee(logs, INK_V1_HOOK, KRAKT, false);
        uint256 fee2 = _hopFee(logs, address(d.hook), token, true);
        uint256 reward = d.ledger.nativeOwed(carol);
        assertApproxEqAbs(reward, fee1 / 10 + fee2 / 10, 1);
        assertEq(d.ledger.nativeOwed(bob), reward);
        assertEq(_platformOwed(ETH) + reward * 2, address(d.ledger).balance + fee2);
        uint256 before = carol.balance;
        vm.prank(carol);
        assertEq(d.ledger.claimQuote(ETH, carol), reward);
        assertEq(carol.balance - before, reward);
        assertEq(d.ledger.nativeOwed(carol), 0);
    }

    function test_unsolicitedV1AttributionCannotConsumeOutstandingFeesAfterRotation() public {
        address old = FIRST_VAULT.treasury();
        _activateOnFork(0);
        _buyReal(alice, 0.02 ether);
        uint256 accrued = FIRST_VAULT.quoteOwed(ETH, address(d.ledger));
        assertGt(accrued, 0);
        vm.prank(FIRST_VAULT.owner());
        FIRST_VAULT.setTreasury(old);
        assertFalse(d.converter.v1RewardsActive());
        vm.expectRevert(KraktFeeVault.NotRouter.selector);
        vm.prank(alice);
        d.ledger.recordV1(KRAKT, ETH, alice, accrued);
        vm.prank(bob);
        assertEq(d.ledger.collectV1(ETH), accrued);
        _assertFallback();
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.collectV1(ETH);
    }

    function test_legacyReferralSharePreventsDoubleAttributionAndAnyoneCanSweepNetFees() public {
        _activateOnFork(1_000);
        KraktReferrals registry = FIRST_VAULT.referrals();
        vm.prank(registry.owner());
        registry.setEnabled(true);
        vm.prank(alice);
        registry.bind(bob);
        KraktHook first = KraktHook(payable(INK_V1_HOOK));
        vm.prank(first.owner());
        first.setTrustedRouter(address(d.swap), true);
        uint256 old = FIRST_VAULT.quoteOwed(ETH, bob);
        (, uint256 fee) = _tradeV1(true, 0.02 ether, Proof.Valid);
        assertEq(FIRST_VAULT.quoteOwed(ETH, bob), old + fee / 10);
        uint256 net = FIRST_VAULT.quoteOwed(ETH, address(d.ledger));
        assertGe(net, fee - fee / 10);
        vm.prank(carol);
        assertEq(d.ledger.collectV1(ETH), net);
        assertEq(FIRST_VAULT.quoteOwed(ETH, bob), old + fee / 10);
        _assertFallback();
    }
}
