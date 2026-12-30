// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFeeConverter} from "../../../src/fees/KraktFeeConverter.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev An external pool is the ETH exit for the same asset collected on Krakt and non-Krakt markets.
contract BatchConversionTest is FeeVaultBase {
    address private operator;
    address private wallet;

    function setUp() public override {
        super.setUp();
        operator = d.converter.operator();
        wallet = d.ledger.buybackWallet();
        assertEq(wallet, address(d.burner));
        vm.prank(alice);
        quote6.approve(address(d.swap), type(uint256).max);
    }

    function _paths() private view returns (KraktSwap.Path[] memory p) {
        p = new KraktSwap.Path[](1);
        p[0].hops = new KraktSwap.Hop[](1);
        p[0].hops[0] = KraktSwap.Hop(address(manager), usd, ETH, usdKey.fee, usdKey.tickSpacing, address(0));
    }

    function _depositOutside(uint256 amount) private {
        KraktSwap.Order memory order = KraktSwap.Order(usd, ETH, amount, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _paths();
        vm.prank(alice);
        d.swap.swap(order, paths);
    }

    function _limits(uint128 maxIn, uint16 impact) private {
        vm.prank(owner);
        d.converter.setLimits(usd, maxIn, 120, impact, 1, type(uint160).max);
    }

    function _convert(uint256 id, uint128 amount) private returns (uint256) {
        KraktSwap.Path[] memory p = _paths();
        vm.prank(operator);
        return d.ledger.convertBatch(usd, id, amount, 1, vm.getBlockTimestamp() + 60, p);
    }

    function _keys(uint256 id) private view returns (KraktFeeVault.BatchKey[] memory keys) {
        keys = new KraktFeeVault.BatchKey[](2);
        keys[0] = KraktFeeVault.BatchKey(usd, id);
        keys[1] = keys[0];
    }

    /// @dev Feed 1,000 measured router receipts into the real vault, split across a treasury rotation.
    function test_thousandReceiptsUseOneDenominatorAndHistoricalWallets() public {
        uint128 fee = 10e6;
        uint128 total = 1_000 * fee;
        quote6.mint(address(d.swap), total);
        vm.prank(address(d.swap));
        quote6.approve(address(d.ledger), total);
        for (uint256 i; i < 1_000; ++i) {
            if (i == 300) {
                vm.prank(owner);
                d.ledger.setTreasury(bob);
            }
            vm.prank(address(d.swap));
            d.ledger.depositSwapFee(usd, ETH, alice, fee);
        }
        assertEq(d.ledger.batchUnits(usd, 0, treasury), 2_100e6);
        assertEq(d.ledger.batchUnits(usd, 0, bob), 4_900e6);
        assertEq(d.ledger.batchUnits(usd, 0, wallet), 3_000e6);
        assertEq(d.ledger.directReserves(usd), total);
        assertEq(d.ledger.pendingSale(usd), total);
        _limits(total, 100);
        assertEq(_convert(0, total), 0);
        assertEq(d.ledger.pendingSale(usd), total);
        _skip(121);
        uint256 proceeds = _convert(0, total);
        assertGt(proceeds, 0);
        assertEq(d.ledger.directReserves(usd), 0);
        assertEq(d.ledger.pendingSale(usd), 0);
        assertEq(d.ledger.batchClaimable(usd, 0, treasury), proceeds * 21 / 100);
        assertEq(d.ledger.batchClaimable(usd, 0, bob), proceeds * 49 / 100);
        assertEq(d.ledger.batchClaimable(usd, 0, wallet), proceeds * 30 / 100);
        KraktFeeVault.BatchKey[] memory keys = _keys(0);
        d.ledger.settleBatches(keys, bob);
        d.ledger.settleBatches(keys, wallet);
        d.ledger.settleBatches(keys, treasury);
        uint256 paid = d.ledger.payTreasury(ETH);
        paid += d.ledger.payBuyback(ETH);
        vm.prank(treasury);
        paid += d.ledger.claimQuote(ETH, treasury);
        assertEq(paid, proceeds);
        assertEq(address(d.ledger).balance, 0);
    }

    function test_combinedBackingAndPartialSalesDoNotDiluteOrDuplicateClaims() public {
        address market = _launch(creator, "USD", _cfgFor(usd, 3_000e6, 0, ""));
        _pastLaunchLimits();
        _buy(market, alice, 100e6);
        _depositOutside(100e6);
        (uint256 total, uint256 hookLeft,,,,,) = d.ledger.batches(usd, 0);
        assertEq(total, 2e6);
        assertEq(hookLeft, 1e6);
        assertEq(d.ledger.pendingSale(usd), total);
        assertEq(quote6.balanceOf(address(d.ledger)), 1e6);
        _limits(2e6, 100);
        assertEq(_convert(0, 1e6), 0);
        assertEq(d.ledger.currentBatch(usd), 0);
        _skip(121);
        uint256 first = _convert(0, 1e6);
        assertGt(first, 0);
        assertEq(d.ledger.currentBatch(usd), 1);
        assertEq(quote6.balanceOf(address(d.ledger)), 0);
        // The remaining amount in the frozen batch is backed by the Hook.
        assertEq(d.ledger.pendingSale(usd), 1e6);
        assertEq(d.ledger.batchUnits(usd, 0, wallet), 600_000);
        KraktFeeVault.BatchKey[] memory keys = _keys(0);
        uint256 due = first * 3 / 10;
        assertEq(d.ledger.settleBatches(keys, wallet), due);
        assertEq(d.ledger.payBuyback(ETH), due);
        assertEq(d.ledger.batchClaimable(usd, 0, wallet), 0);
        assertEq(d.ledger.settleBatches(keys, wallet), 0);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.payBuyback(ETH);

        vm.prank(owner);
        d.ledger.routeAllToTreasury();
        _depositOutside(100e6);
        assertEq(d.ledger.batchUnits(usd, 1, treasury), 1e6);
        assertEq(d.ledger.batchUnits(usd, 1, wallet), 0);
        assertEq(d.ledger.pendingSale(usd), 2e6);
        _skip(121);
        uint256 second = _convert(0, 1e6);
        uint256 proceeds = first + second;
        assertGt(second, 0);
        assertEq(d.ledger.pendingSale(usd), 1e6);
        assertEq(quote6.balanceOf(address(d.ledger)), 1e6);
        assertEq(quote6.allowance(address(d.ledger), address(d.swap)), 0);
        assertEq(d.ledger.batchClaimable(usd, 0, wallet), proceeds * 3 / 10 - due);
        // Anyone can settle a fixed recipient, even with duplicate batch keys.
        vm.prank(bob);
        d.ledger.settleBatches(keys, wallet);
        d.ledger.settleBatches(keys, treasury);
        assertEq(d.ledger.payBuyback(ETH) + due, proceeds * 3 / 10);
        assertEq(d.ledger.payTreasury(ETH), proceeds - proceeds * 3 / 10);
        assertEq(address(d.ledger).balance, 0);
        (total, hookLeft,,,,,) = d.ledger.batches(usd, 0);
        assertEq(total, 2e6);
        assertEq(hookLeft, 0);
        assertEq(_treasuryOwed(usd), 1e6);
    }

    function test_suggestedSaleCapsEachBatchAndSharesTheAssetClock() public {
        _depositOutside(1_000e6);
        _limits(6e6, 50);
        (uint128 amount, uint256 nextAt) = d.converter.suggestedSale(usd, 0);
        assertEq(amount, 6e6);
        assertEq(nextAt, 0);
        assertEq(_convert(0, amount), 0);
        (amount, nextAt) = d.converter.suggestedSale(usd, 0);
        assertEq(nextAt, vm.getBlockTimestamp() + 120);
        _skip(121);
        assertGt(_convert(0, amount), 0);
        _depositOutside(100e6);
        (amount, nextAt) = d.converter.suggestedSale(usd, 0);
        assertEq(amount, 4e6);
        assertEq(nextAt, vm.getBlockTimestamp() + 120);
        (uint128 second, uint256 sameClock) = d.converter.suggestedSale(usd, 1);
        assertEq(second, 1e6);
        assertEq(sameClock, nextAt);
        assertEq(d.ledger.pendingSale(usd), 5e6);
        vm.prank(owner);
        d.converter.setPaused(true);
        (amount,) = d.converter.suggestedSale(usd, 0);
        assertEq(amount, 0);
    }

    function test_disabledAssetLimitsCooldownAndPauseProtectTheOpenBatch() public {
        _depositOutside(1_000e6);
        // Quarantine explicitly even where Ink pool discovery could supply automatic limits.
        _limits(0, 0);
        vm.expectRevert(KraktFeeConverter.Disabled.selector);
        _convert(0, 1e6);
        _limits(1e6, 50);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        _convert(0, 2e6);
        assertEq(_convert(0, 1e6), 0);
        _limits(2e6, 50);
        vm.expectRevert(KraktFeeConverter.TooSoon.selector);
        _convert(0, 1e6);
        _skip(121);
        vm.prank(owner);
        d.converter.setPaused(true);
        vm.expectRevert(KraktFeeConverter.Disabled.selector);
        _convert(0, 1e6);
        assertEq(d.ledger.currentBatch(usd), 0);
        assertEq(quote6.balanceOf(address(d.ledger)), 10e6);
        assertEq(d.ledger.batchClaimable(usd, 0, treasury), 0);
        assertEq(d.ledger.pendingSale(usd), 10e6);
        assertEq(_platformOwed(usd), 10e6);
    }

    function test_ownerBoundsAndImpactFloorHoldEvenWithOperatorMinimumOne() public {
        _depositOutside(100_000e6);
        _limits(1_000e6, 1);
        vm.expectRevert(KraktFeeConverter.InsufficientLiquidity.selector);
        _convert(0, 1_000e6);
        vm.prank(owner);
        d.converter.setLimits(usd, 1_000e6, 120, 100, 1, 2);
        vm.expectRevert(KraktFeeConverter.PriceOutOfBounds.selector);
        _convert(0, 1_000e6);
        assertEq(_platformOwed(usd), 1_000e6);
        assertEq(d.ledger.currentBatch(usd), 0);
        assertEq(quote6.allowance(address(d.ledger), address(d.swap)), 0);
    }

    function test_unsignedTradeCannotAuthorizeAConversionAndSaleCannotPayElsewhere() public {
        _depositOutside(100e6);
        _limits(1e6, 50);
        KraktSwap.Path[] memory paths = _paths();
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        vm.prank(alice);
        d.ledger.convertBatch(usd, 0, 1e6, 1, block.timestamp, paths);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        vm.prank(operator);
        d.ledger.convertBatch(usd, 0, 1e6, 1, block.timestamp + 601, paths);
        vm.expectRevert(KraktSwap.Unauthorized.selector);
        vm.prank(operator);
        d.swap.swapFees(usd, ETH, 1e6, 1, block.timestamp, paths);
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        vm.prank(operator);
        d.converter.setLimits(usd, 100e6, 120, 100, 1, type(uint160).max);
        assertEq(_platformOwed(usd), 1e6);
    }
}
