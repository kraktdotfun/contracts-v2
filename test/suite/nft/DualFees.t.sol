// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktDualProjectModule} from "../../../src/nft/KraktDualProjectModule.sol";
import {KraktDualNft} from "../../../src/nft/KraktDualNft.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {DualLaunchBase} from "./DualLaunch.t.sol";

/// @dev Exercise the actual fee vault, router and manager. No test deposits into the NFT tool.
contract DualFeesTest is DualLaunchBase {
    function _earnedBy(KraktProjectModule project, address quote, address recipient) private view returns (uint256) {
        // Automatic payouts can leave one base unit credited. Count both the paid and unpaid amounts.
        return _quoteBalance(quote, recipient) + project.payoutOwed(recipient);
    }

    function test_exactProjectionIncludesCarryAcrossIdenticalRateUpdates() public {
        (address token, KraktDualNft tool) = _launchDual(address(quote6), 100);
        KraktDualProjectModule project = KraktDualProjectModule(payable(d.marketCore.market(token).module));
        assertEq(project.previewNftPayout(0), 0);
        assertEq(project.previewNftPayout(1), 1);
        uint256 total;
        for (uint256 i; i < 5; ++i) {
            uint256 beforeNfts = _earnedBy(project, address(quote6), address(tool));
            _buy(token, alice, 1_000_001);
            uint256 due = d.ledger.projectOwed(token);
            assertGt(due, 0);
            uint256 predicted = project.previewNftPayout(due);
            total += due;
            // The hook rejects an unchanged rate. The revert must not settle the vault or reset carry.
            vm.startPrank(creator);
            vm.expectRevert(bytes4(keccak256("InvalidConfig()")));
            project.setFee(300);
            vm.stopPrank();
            assertEq(d.ledger.projectOwed(token), due);
            assertEq(project.previewNftPayout(due), predicted);
            d.ledger.flushProjectFees(token);
            uint256 actual = _earnedBy(project, address(quote6), address(tool));
            assertEq(actual - beforeNfts, predicted);
            assertEq(actual, (total + 2) / 3);
            _next();
        }
    }

    function test_nativeNftRateDoesNotMoveWithTheCreatorFee() public {
        _checkRateChanges(address(0), 0.001 ether);
    }

    function test_sixDecimalNftRateDoesNotMoveWithTheCreatorFee() public {
        _checkRateChanges(address(quote6), 1e6);
    }

    function _checkRateChanges(address quote, uint256 volume) private {
        (address token, KraktDualNft tool) = _launchDual(quote, 150);
        KraktProjectModule project = KraktProjectModule(payable(d.marketCore.market(token).module));
        assertEq(project.manager(), creator);
        assertEq(d.hook.maxProjectFeeBps(token), 300);
        uint16[5] memory rates = [uint16(300), 150, 200, 277, 300];
        for (uint256 i; i < rates.length; ++i) {
            if (i != 0) {
                vm.prank(creator);
                project.setFee(rates[i]);
            }
            assertEq(d.marketCore.market(token).projectFeeBps, rates[i]);
            uint256 beforeNfts = _earnedBy(project, quote, address(tool));
            uint256 beforeTeam = _earnedBy(project, quote, creatorWallet);
            assertGt(_buy(token, alice, volume), 0);
            d.ledger.flushProjectFees(token);
            uint256 nfts = _earnedBy(project, quote, address(tool)) - beforeNfts;
            uint256 team = _earnedBy(project, quote, creatorWallet) - beforeTeam;
            // All trades are exact multiples of 10,000 quote units, even the 277 bps case.
            assertEq(nfts, volume * 150 / 10_000, "NFT share of volume must stay fixed");
            assertEq(team, volume * (rates[i] - 150) / 10_000, "only the rest can change");
            assertEq(nfts + team, volume * rates[i] / 10_000, "no extra fee on the trader");
            _next();
        }
    }

    function test_managerCanTransferControlButCannotMoveTheNftFloorOrCap() public {
        (address token,) = _launchDual(address(0), 150);
        KraktProjectModule project = KraktProjectModule(payable(d.marketCore.market(token).module));
        vm.prank(bob);
        vm.expectRevert();
        project.setFee(200);
        vm.startPrank(creator);
        vm.expectRevert();
        project.setFee(0);
        vm.expectRevert();
        project.setFee(149);
        vm.expectRevert();
        project.setFee(301);
        project.setManager(bob);
        vm.expectRevert();
        project.setFee(200);
        vm.stopPrank();
        assertEq(project.manager(), bob);
        assertEq(d.marketCore.market(token).projectFeeBps, 300);
        vm.startPrank(bob);
        project.setFee(150);
        vm.expectRevert();
        project.setFee(149);
        project.setFee(300);
        vm.stopPrank();
        assertEq(d.marketCore.market(token).projectFeeBps, 300);
    }

    function test_failedSettlementLeavesOldRateUntilOldFeesCanBeCredited() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        KraktProjectModule project = KraktProjectModule(payable(d.marketCore.market(token).module));
        uint256 volume = 0.001 ether;
        uint256 tranche = volume * 150 / 10_000;
        _buy(token, alice, volume);
        assertEq(d.ledger.projectOwed(token), 2 * tranche, "small trade should still be in the vault");
        vm.mockCallRevert(address(d.ledger), abi.encodeWithSignature("flushProjectFees(address)", token), "offline");
        vm.prank(creator);
        vm.expectRevert();
        project.setFee(150);
        vm.clearMockedCalls();
        assertEq(d.marketCore.market(token).projectFeeBps, 300);
        assertEq(d.ledger.projectOwed(token), 2 * tranche);

        vm.prank(creator);
        project.setFee(150);
        assertEq(d.ledger.projectOwed(token), 0);
        assertEq(_earnedBy(project, address(0), address(tool)), tranche);
        assertEq(_earnedBy(project, address(0), creatorWallet), tranche);
        _next();
        _buy(token, bob, volume);
        vm.prank(creator);
        project.setFee(300);
        assertEq(d.ledger.projectOwed(token), 0);
        assertEq(_earnedBy(project, address(0), address(tool)), 2 * tranche);
        assertEq(_earnedBy(project, address(0), creatorWallet), tranche);
        if (project.payoutOwed(address(tool)) != 0) project.payWallet(address(tool));
        if (project.payoutOwed(creatorWallet) != 0) project.payWallet(creatorWallet);
        assertEq(address(tool).balance, 2 * tranche);
        assertEq(creatorWallet.balance, tranche);
        assertEq(d.ledger.flushProjectFees(token), 0);
    }
}
