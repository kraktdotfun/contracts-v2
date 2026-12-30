// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {Weth} from "../market/KraktSwap.t.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev Use Ink WETH on forks and a local wrapper with the same transfer stipend otherwise.
contract WrappedFeeBatchTest is FeeVaultBase {
    Weth private weth;

    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        if (config.wrappedNative == address(0)) config.wrappedNative = address(new Weth());
        weth = Weth(config.wrappedNative);
    }

    function _hookBacking() private view returns (uint256) {
        return manager.balanceOf(address(d.hook), uint256(uint160(address(weth))));
    }

    function _fundBatch() private {
        assertEq(d.ledger.wrappedNative(), address(weth));
        address token = _launch(creator, "WPAIR", _cfgFor(address(weth), START_CAP, 0, ""));
        _pastLaunchLimits();
        vm.prank(alice);
        weth.deposit{value: 2 ether}();
        assertGt(_buy(token, alice, 1 ether), 0);
        assertEq(_hookBacking(), 0.01 ether);
        assertEq(weth.balanceOf(address(d.ledger)), 0);

        // The external trade unwraps the swap input for the ETH/USD pool but charges its fee in WETH.
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), ETH, usd, POOL_FEE, POOL_SPACING, address(0));
        vm.startPrank(alice);
        weth.approve(address(d.swap), 1 ether);
        uint256 out = d.swap.swap(KraktSwap.Order(address(weth), usd, 1 ether, 1, true, block.timestamp), paths);
        vm.stopPrank();
        assertGt(out, 0);
        assertEq(weth.balanceOf(address(d.ledger)), 0.01 ether);
        assertEq(d.ledger.pendingSale(address(weth)), 0.02 ether);
        assertEq(_treasuryOwed(address(weth)), 0.014 ether);
        assertEq(_buybackOwed(address(weth)), 0.006 ether);
        assertEq(d.ledger.batchClaimable(address(weth), 0, treasury), 0);
    }

    function test_unwrapBothSourcesOnceAndPayOnlyETHToBeneficiaries() public {
        _fundBatch();
        address wallet = d.ledger.buybackWallet();
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.payTreasury(address(weth));
        vm.prank(owner);
        d.converter.setPaused(true);

        uint256 before = address(d.ledger).balance;
        vm.prank(bob);
        assertEq(d.ledger.unwrapBatch(0), 0.02 ether);
        assertEq(address(d.ledger).balance - before, 0.02 ether);
        assertEq(d.ledger.pendingSale(address(weth)), 0);
        assertEq(_hookBacking(), 0);
        assertEq(weth.balanceOf(address(d.ledger)), 0);
        assertEq(d.ledger.currentBatch(address(weth)), 1);
        assertEq(_platformOwed(address(weth)), 0);
        assertEq(d.ledger.batchClaimable(address(weth), 0, treasury), 0.014 ether);
        assertEq(d.ledger.batchClaimable(address(weth), 0, wallet), 0.006 ether);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.unwrapBatch(0);

        KraktFeeVault.BatchKey[] memory keys = new KraktFeeVault.BatchKey[](1);
        keys[0] = KraktFeeVault.BatchKey(address(weth), 0);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        vm.prank(bob);
        d.ledger.claimConverted(keys, bob, false);
        vm.prank(bob);
        assertEq(d.ledger.settleBatches(keys, treasury), 0.014 ether);
        assertEq(d.ledger.settleBatches(keys, treasury), 0);
        uint256 treasuryBefore = treasury.balance;
        assertEq(d.ledger.payTreasury(ETH), 0.014 ether);
        assertEq(treasury.balance - treasuryBefore, 0.014 ether);
        uint256 walletBefore = wallet.balance;
        assertEq(wallet, address(d.burner));
        assertEq(d.ledger.settleBatches(keys, wallet), 0.006 ether);
        assertEq(d.ledger.payBuyback(ETH), 0.006 ether);
        assertEq(wallet.balance - walletBefore, 0.006 ether);
        assertEq(address(d.ledger).balance, before);
        assertEq(d.ledger.batchClaimable(address(weth), 0, wallet), 0);
        assertEq(d.ledger.nativeOwed(treasury), 0);
    }

    function test_missingUnwrapProceedsRollBackHookRedemptionAndBatchRotation() public {
        _fundBatch();
        vm.mockCall(address(weth), abi.encodeCall(Weth.withdraw, (0.02 ether)), bytes(""));
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.unwrapBatch(0);
        vm.clearMockedCalls();
        assertEq(_hookBacking(), 0.01 ether);
        assertEq(weth.balanceOf(address(d.ledger)), 0.01 ether);
        assertEq(d.ledger.currentBatch(address(weth)), 0);
        assertEq(_platformOwed(address(weth)), 0.02 ether);
        assertEq(d.ledger.batchClaimable(address(weth), 0, treasury), 0);
        assertEq(d.ledger.unwrapBatch(0), 0.02 ether);
    }
}
