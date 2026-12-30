// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {console} from "forge-std/console.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {RealKraktForkTest} from "./RealKrakt.fork.t.sol";

/// @dev New coins paired with the real KRAKT coin of the first version. Skipped without `INK_RPC`.
contract KraktPairForkTest is RealKraktForkTest {
    /// @dev About 3,000 dollars of KRAKT.
    uint256 internal constant CAP = 9_650_000e18;

    function _pair(bytes32 typeId, uint16 payout, uint16 reward) internal returns (address token) {
        KraktFactory.LaunchConfig memory config = _cfgFor(KRAKT, CAP, 100, _lanes(payout, reward));
        config.typeId = typeId;
        token = _launch(creator, "PAIR", config);
        _pastLaunchLimits();
    }

    function test_aCoinPairedWithKraktTradesAndSplitsItsFees() public {
        _buyReal(alice, 1 ether);
        _next();
        address token = _pair(TypeIds.MEMECOIN, 5_000, 5_000);
        KraktRewards module = _module(token);
        uint256 amount = ERC20(KRAKT).balanceOf(alice) / 2;
        uint256 bought = _buy(token, alice, amount);
        assertGt(bought, 0);
        // 1% platform fee and 1% creator fee, in KRAKT.
        uint256 platform = _platformOwed(KRAKT) + d.ledger.pendingKraktBurn();
        assertApproxEqAbs(platform, amount / 100, 2);
        _next();
        uint256 back = _sell(token, alice, bought / 2);
        assertGt(back, 0);
        _checkKraktVault(platform);

        // The creator and the holders are paid in KRAKT.
        d.ledger.flushProjectFees(token);
        for (uint256 i; i < 4; ++i) {
            d.hook.poke(token);
        }
        uint256 paid = ERC20(KRAKT).balanceOf(creatorWallet) + module.payoutOwed(creatorWallet);
        assertGt(paid, 0);
        assertGt(RewardBase(token).accumulated(0, alice), 0);
        uint256 before = ERC20(KRAKT).balanceOf(alice);
        vm.prank(alice);
        try module.claimAll(alice) {
            assertGt(ERC20(KRAKT).balanceOf(alice), before);
        } catch {
            assertEq(RewardBase(token).withdrawable(0, alice), 0, "already paid by itself");
        }
        // KRAKT pays its own holders in ETH, also for what waits in the module.
        console.log("ETH the module earned as a KRAKT holder", address(module).balance + RewardBase(KRAKT).withdrawable(0, address(module)));
        console.log("ETH the vault earned as a KRAKT holder", address(d.ledger).balance + RewardBase(KRAKT).withdrawable(0, address(d.ledger)));
    }

    /// @dev Only the non-burn portion can enter the conversion batch. No ETH sale is needed to burn KRAKT.
    function _checkKraktVault(uint256 buyFee) private {
        uint256 burn = d.ledger.pendingKraktBurn();
        uint256 part = _treasuryOwed(KRAKT);
        uint256 fees = part + burn;
        assertGt(fees, buyFee);
        assertApproxEqAbs(part, fees * 7 / 10, 2);
        assertApproxEqAbs(burn, fees * 3 / 10, 2);
        assertEq(_buybackOwed(KRAKT), 0);
        assertEq(d.ledger.quoteOwed(KRAKT, alice), 0);
        (uint256 total, uint256 hookLeft,,,,,) = d.ledger.batches(KRAKT, 0);
        assertEq(total, part);
        assertEq(hookLeft, part);
        assertEq(d.ledger.pendingSale(KRAKT), part);
        assertEq(d.ledger.hookKraktBurn(), burn);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.payBuyback(KRAKT);
        vm.prank(treasury);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(KRAKT, treasury);

        uint256 supply = ERC20(KRAKT).totalSupply();
        uint256 held = manager.balanceOf(address(d.hook), uint256(uint160(KRAKT)));
        vm.prank(bob);
        assertEq(d.ledger.burnKraktFees(), burn);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burn);
        assertEq(manager.balanceOf(address(d.hook), uint256(uint160(KRAKT))), held - burn);
        assertEq(d.ledger.pendingKraktBurn(), 0);
        assertEq(d.ledger.hookKraktBurn(), 0);
        assertEq(_treasuryOwed(KRAKT), part);
        assertEq(d.ledger.pendingSale(KRAKT), part);
        assertEq(_buybackOwed(KRAKT), 0);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.burnKraktFees();
    }

    function test_swapDepositsKeepEarnedDirectBurnAcrossTreasuryEmergency() public {
        uint256 amount = _buyReal(alice, 0.02 ether) / 3;
        _next();
        vm.prank(alice);
        ERC20(KRAKT).transfer(address(d.swap), amount * 2);
        vm.startPrank(address(d.swap));
        ERC20(KRAKT).approve(address(d.ledger), amount * 2);
        d.ledger.depositSwapFee(KRAKT, KRAKT, alice, amount);
        vm.stopPrank();
        uint256 burn = amount * 3 / 10;
        assertGt(burn, 0);
        assertEq(d.ledger.pendingKraktBurn(), burn);
        assertEq(d.ledger.hookKraktBurn(), 0);
        vm.prank(owner);
        d.ledger.routeAllToTreasury();
        vm.prank(address(d.swap));
        d.ledger.depositSwapFee(KRAKT, KRAKT, alice, amount);
        assertEq(d.ledger.directReserves(KRAKT), amount * 2);
        assertEq(_treasuryOwed(KRAKT), amount * 2 - burn);
        vm.prank(owner);
        d.converter.setPaused(true);
        uint256 supply = ERC20(KRAKT).totalSupply();
        assertEq(d.ledger.burnKraktFees(), burn);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burn);
        assertEq(d.ledger.directReserves(KRAKT), amount * 2 - burn);
        assertEq(_treasuryOwed(KRAKT), amount * 2 - burn);
        assertEq(_buybackOwed(KRAKT), 0);
    }

    function _openSignedKraktBatch() private {
        _buyReal(alice, 0.05 ether);
        _next();
        address token = _pair(TypeIds.MEMECOIN, 5_000, 5_000);
        uint256 amount = ERC20(KRAKT).balanceOf(alice) / 2;
        vm.prank(alice);
        ERC20(KRAKT).approve(address(d.router), amount);
        KraktRouter.RewardOrder memory order = KraktRouter.RewardOrder(token, true, amount, 1, alice, block.timestamp, false);
        KraktFeeVault.Attribution memory a = KraktFeeVault.Attribution(bob, carol, address(0), 123, block.timestamp + 5 minutes);
        bytes32 digest = d.ledger.attributionDigest(address(d.router), alice, keccak256(abi.encode(order)), a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("attribution signer")), digest);
        bytes memory proof = bytes.concat(abi.encode(a), abi.encodePacked(r, s, v));
        vm.prank(alice);
        d.router.tradeWithRewards(order, proof);
        assertTrue(d.ledger.usedAttribution(alice, a.nonce));
        _next();
    }

    function _sellKraktSlice(uint128 step) private returns (uint256 received) {
        PoolKey memory pool = KraktLiquidity(d.burner.adapter()).poolKey(KRAKT);
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), KRAKT, ETH, pool.fee, pool.tickSpacing, address(d.hook));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        d.swap.validateFeePaths(KRAKT, ETH, step, paths);
        paths[0].hops[0].hooks = address(pool.hooks);
        paths[0].hops[0].tickSpacing += 1;
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        d.swap.validateFeePaths(KRAKT, ETH, step, paths);
        paths[0].hops[0].tickSpacing = pool.tickSpacing;

        address operator = d.converter.operator();
        uint256 burn = d.ledger.pendingKraktBurn();
        address v1Treasury = FIRST_VAULT.treasury();
        uint256 v1Credit = FIRST_VAULT.quoteOwed(ETH, v1Treasury);
        vm.prank(operator);
        assertEq(d.ledger.convertBatch(KRAKT, 0, step, 1, block.timestamp + 5 minutes, paths), 0);
        assertEq(d.ledger.pendingKraktBurn(), burn);
        assertEq(d.ledger.currentBatch(KRAKT), 0);
        _skip(121);
        uint256 supply = ERC20(KRAKT).totalSupply();
        vm.prank(operator);
        received = d.ledger.convertBatch(KRAKT, 0, step, 1, block.timestamp + 5 minutes, paths);
        assertGt(received, 0);
        assertEq(FIRST_VAULT.treasury(), v1Treasury);
        assertGt(FIRST_VAULT.quoteOwed(ETH, v1Treasury), v1Credit);
        assertEq(d.ledger.pendingKraktBurn(), 0);
        assertEq(d.ledger.currentBatch(KRAKT), 1);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burn);
    }

    function test_signedKraktFeeBurnsOnceAndOnlyTheSaleUnitsShareV1Proceeds() public {
        _openSignedKraktBatch();
        (uint256 total,,,,,,) = d.ledger.batches(KRAKT, 0);
        uint256 burn = d.ledger.pendingKraktBurn();
        uint256 gross = total + burn;
        assertGt(burn, 0);
        assertEq(burn, gross * 3 / 10);
        assertEq(d.ledger.batchUnits(KRAKT, 0, bob), gross / 10);
        assertEq(d.ledger.batchUnits(KRAKT, 0, carol), gross / 10);
        assertEq(d.ledger.batchUnits(KRAKT, 0, treasury), total - 2 * (gross / 10));
        assertEq(d.ledger.batchUnits(KRAKT, 0, address(d.burner)), 0);
        (uint128 cap,,,,) = d.converter.limits(KRAKT);
        uint128 step = uint128(Math.min(total / 2, cap));
        assertGt(step, 0);
        assertEq(d.ledger.pendingSale(KRAKT), total);
        uint256 received = _sellKraktSlice(step);
        assertEq(d.ledger.pendingSale(KRAKT), total - step);
        uint256 reward = Math.mulDiv(gross / 10, received, total);
        assertGt(reward, 0);
        assertEq(d.ledger.batchClaimable(KRAKT, 0, bob), reward);
        assertEq(d.ledger.batchClaimable(KRAKT, 0, carol), reward);
        assertEq(d.ledger.batchClaimable(KRAKT, 0, address(d.burner)), 0);
        KraktFeeVault.BatchKey[] memory keys = new KraktFeeVault.BatchKey[](1);
        keys[0] = KraktFeeVault.BatchKey(KRAKT, 0);
        uint256 before = carol.balance;
        vm.prank(carol);
        assertEq(d.ledger.claimConverted(keys, carol, false), reward);
        assertEq(carol.balance, before + reward);
        assertEq(d.ledger.batchClaimable(KRAKT, 0, carol), 0);
    }

    function test_everyKindOfCoinCanPairWithKrakt() public {
        _buyReal(alice, 1 ether);
        bytes32[2] memory types = [TypeIds.MEMECOIN, TypeIds.UNIFIED];
        for (uint256 i; i < 2; ++i) {
            address token = _pair(types[i], 10_000, 0);
            uint256 left = gasleft();
            uint256 bought = _buy(token, alice, 100_000e18);
            console.log("gas of a buy with KRAKT", left - gasleft());
            _next();
            assertGt(_sell(token, alice, bought), 0);
        }
    }

    /// @dev The room for a coin's own fees and the largest step follow the owner's settings.
    function test_theOwnerMovesTheLimitsOfKraktCoins() public {
        address krakt = d.ledger.krakt();
        (uint128 cap,,, uint160 floor, uint160 ceiling) = d.converter.limits(krakt);
        assertGt(cap, 0);
        assertApproxEqAbs(uint256(floor) * 105, uint256(ceiling) * 92, 1e4);
        vm.startPrank(owner);
        // Let the locked reserve be the smallest of the size limits.
        d.converter.setSalePace(30, 300, 1_000_000, 10_000);
        d.converter.setSaleStep(1, 200);
        (uint128 one,,,,) = d.converter.limits(krakt);
        d.converter.setSaleStep(2, 200);
        (uint128 two,,,,) = d.converter.limits(krakt);
        d.converter.setPriceRange(500, 1_300, 700);
        (,,, uint160 lower, uint160 same) = d.converter.limits(krakt);
        vm.stopPrank();
        assertApproxEqAbs(two, uint256(one) * 2, 1);
        assertApproxEqAbs(uint256(lower) * 105, uint256(ceiling) * 82, 1e4);
        assertEq(same, ceiling);
    }
}
