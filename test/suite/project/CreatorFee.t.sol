// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev The creator fee after the launch: up and down at once, within the limit the creator set.
contract CreatorFeeTest is KraktBase {
    /// @dev A coin whose fee goes to the creator's wallet. `project` picks the type.
    function _coin(bool project, uint16 fee, uint16 most) internal returns (address token, KraktRewards module) {
        token = _launch(creator, "FEE", _config(project, fee, most));
        module = KraktRewards(payable(d.marketCore.market(token).module));
        _pastLaunchLimits();
    }

    function _config(bool project, uint16 fee, uint16 most) internal view returns (KraktFactory.LaunchConfig memory config) {
        config = _cfg(fee, _lanes(10_000, 0));
        config.maxProjectFeeBps = most;
        config.typeId = project ? TypeIds.PROJECT : TypeIds.MEMECOIN;
        if (project) {
            address[] memory wallets = new address[](1);
            uint16[] memory shares = new uint16[](1);
            (wallets[0], shares[0]) = (creatorWallet, 10_000);
            config.moduleConfig = abi.encode(
                KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], "")
            );
        }
    }

    /// @dev What a buy adds to the coin's creator fees, in basis points.
    function _charged(address token) internal returns (uint256) {
        uint256 before = d.ledger.projectOwed(token);
        _buy(token, alice, 0.001 ether);
        return (d.ledger.projectOwed(token) - before) * 10_000 / 0.001 ether;
    }

    function testFuzz_theFeeMovesBothWaysAtOnce(bool project, uint16 most, uint16 first, uint16 second) public {
        most = uint16(bound(most, 1, project ? 300 : 100));
        first = uint16(bound(first, 0, most));
        second = uint16(bound(second, 0, most));
        (address token, KraktRewards module) = _coin(project, first, most);
        assertEq(d.hook.maxProjectFeeBps(token), most);
        assertEq(_charged(token), first);
        if (second == first) return;

        vm.expectEmit(address(d.marketCore));
        emit KraktMarket.ProjectFeeChanged(token, first, second);
        vm.prank(creator);
        module.setFee(second);
        assertEq(d.marketCore.market(token).projectFeeBps, second);
        assertEq(_charged(token), second, "the next trade in the same second pays the new fee");

        vm.prank(creator);
        module.setFee(first);
        assertEq(_charged(token), first, "and back");
        assertEq(d.hook.maxProjectFeeBps(token), most, "the limit stays");
    }

    function test_nobodyGetsPastTheLimit() public {
        for (uint256 i; i < 2; ++i) {
            (address token, KraktRewards module) = _coin(i == 1, 30, 80);
            vm.startPrank(creator);
            vm.expectRevert(KraktHook.InvalidConfig.selector);
            module.setFee(81);
            vm.expectRevert(KraktHook.InvalidConfig.selector);
            module.setFee(type(uint16).max);
            vm.expectRevert(KraktHook.InvalidConfig.selector);
            module.setFee(30);
            module.setFee(0);
            module.setFee(80);
            vm.stopPrank();
            assertEq(d.marketCore.market(token).projectFeeBps, 80);
        }
    }

    function test_onlyTheManagerMovesTheFee() public {
        (, KraktRewards module) = _coin(false, 30, 100);
        address[3] memory others = [alice, owner, creatorWallet];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(KraktRewards.NotManager.selector);
            module.setFee(50);
        }
        vm.prank(creator);
        module.setManager(bob);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setFee(50);
        vm.startPrank(bob);
        module.setFee(50);
        module.renounceManager();
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setFee(40);
        vm.stopPrank();
    }

    /// @dev A coin that pays only its holders has no manager, so its fee stays as launched.
    function test_aCoinForHoldersOnlyKeepsItsFee() public {
        KraktFactory.LaunchConfig memory config = _cfg(50, _lanes(0, 10_000));
        config.typeId = TypeIds.MEMECOIN;
        KraktRewards module = KraktRewards(payable(d.marketCore.market(_launch(creator, "HOLD", config)).module));
        vm.prank(creator);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setFee(10);
    }

    function test_aLaunchNeedsALimitItsTypeAllows() public {
        _refused(_config(false, 50, 49), KraktFactory.InvalidProjectFee.selector);
        _refused(_config(false, 50, 101), KraktFactory.InvalidProjectFee.selector);
        _refused(_config(true, 50, 301), KraktFactory.InvalidProjectFee.selector);
        // A limit without a fee module could never be used.
        KraktFactory.LaunchConfig memory config = _config(false, 0, 100);
        config.moduleConfig = "";
        _refused(config, KraktFactory.InvalidLaunch.selector);
    }

    /// @dev Fees earned before a change are paid in full.
    function test_loweringTheFeeKeepsWhatWasEarned() public {
        (address token, KraktRewards module) = _coin(false, 100, 100);
        _buy(token, alice, 1 ether);
        uint256 earned = d.ledger.projectOwed(token) + module.payoutOwed(creatorWallet) + creatorWallet.balance;
        assertEq(earned, 0.01 ether);
        vm.prank(creator);
        module.setFee(0);
        d.ledger.flushProjectFees(token);
        if (module.payoutOwed(creatorWallet) != 0) module.payWallet(creatorWallet);
        assertEq(creatorWallet.balance, earned);
    }

    /// @dev At a fee of zero no later trade adds fees, so what waits must leave the vault with the change. `trades` small buys come
    /// after the first one, too small to start the automatic job.
    function _toZero(bool project, uint256 first, uint256 trades) private returns (address token, KraktRewards module, uint256 waited) {
        (token, module) = _coin(project, 100, 100);
        _buy(token, alice, first);
        for (uint256 i; i < trades; ++i) {
            _next();
            _buy(token, alice, 0.0027 ether);
        }
        waited = d.ledger.projectOwed(token);
        assertFalse(d.hook.moduleBusy(token), "nothing runs yet");
        assertEq(creatorWallet.balance, 0);
        vm.prank(creator);
        module.setFee(0);
        assertEq(d.ledger.projectOwed(token), 0, "nothing is left behind");
    }

    function test_waitingFeesArePaidByTheNextTradeAfterAChangeToZero() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            // 1.09 ETH at 1% is just under the trigger. Five small trades bring it over.
            (address token, KraktRewards module, uint256 waited) = _toZero(i == 1, 1.09 ether, 5);
            assertGe(waited, d.hook.jobThreshold(token));
            _next();
            _buy(token, bob, 0.1 ether);
            assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet), waited, "all of it, once");
            assertLe(module.payoutOwed(creatorWallet), 1, "by itself, but for one base unit");
            _next();
            _buy(token, bob, 0.1 ether);
            assertLe(creatorWallet.balance, waited);
            vm.revertToState(state);
        }
    }

    /// @dev A sum below the smallest automatic payment waits for the creator, who can take it at any time.
    function test_aSmallRestCanBeClaimedAfterAChangeToZero() public {
        (address token, KraktRewards module, uint256 waited) = _toZero(false, 0.1 ether, 0);
        assertLt(waited, module.minPayout());
        _next();
        _buy(token, bob, 1 ether);
        assertEq(creatorWallet.balance, 0);
        vm.prank(creatorWallet);
        assertEq(module.claimAll(creatorWallet), waited);
        assertEq(creatorWallet.balance, waited);
    }

    /// @dev The creator can always change the fee, also when the waiting fees cannot be moved at that moment.
    function test_aFailedMoveDoesNotStopTheChange() public {
        (address token, KraktRewards module) = _coin(false, 100, 100);
        _buy(token, alice, 0.5 ether);
        uint256 waits = d.ledger.projectOwed(token);
        vm.mockCallRevert(address(d.ledger), abi.encodeWithSignature("flushProjectFees(address)", token), "no");
        vm.prank(creator);
        module.setFee(0);
        vm.clearMockedCalls();
        assertEq(d.marketCore.market(token).projectFeeBps, 0);
        assertEq(d.ledger.projectOwed(token), waits, "and nothing is lost");
        assertEq(d.ledger.flushProjectFees(token), waits);
    }

    /// @dev A quote and an exact trade follow the fee of that moment.
    function test_theMinimumProtectsATradeFromARaise() public {
        (address token, KraktRewards module) = _coin(true, 0, 300);
        vm.deal(bob, 1 ether);
        uint256 snapshot = vm.snapshotState();
        uint256 expected = _buy(token, bob, 0.1 ether);
        vm.revertToState(snapshot);
        vm.prank(creator);
        module.setFee(300);
        vm.prank(bob);
        vm.expectRevert();
        d.router.buyExactInput{value: 0.1 ether}(token, 0.1 ether, expected, bob, block.timestamp, address(0));
    }

    function _refused(KraktFactory.LaunchConfig memory config, bytes4 error) private {
        KraktFactory.TokenConfig memory token = _token("NO");
        vm.prank(creator);
        vm.expectRevert(error);
        d.factory.launch(token, config);
    }
}
