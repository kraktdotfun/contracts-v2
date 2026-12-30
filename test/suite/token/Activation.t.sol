// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {stdError} from "forge-std/StdError.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {KraktToken} from "../../../src/tokens/KraktToken.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {TokenBase} from "./TokenBase.sol";

/// @dev Turning rewards on after launch (the one-way convertible switch) and listing earlier holders.
contract TokenActivationTest is TokenBase {
    event RewardsActivated(uint256 eligibleSupply);
    event HolderIndexed(address indexed account, uint256 indexed index);

    KraktToken internal token;

    function _activate() internal {
        vm.prank(tModule);
        token.activateRewards();
    }

    /// @dev A convertible-only token with alice, bob and carol holding UNIT, UNIT and 2 UNIT, rewards off.
    function _convertibleToken() internal {
        token = _market(CONVERTIBLE);
        _give(token, alice, UNIT);
        _give(token, bob, UNIT);
        _give(token, carol, 2 * UNIT);
        _later();
    }

    // ---------------------------------------------------------------- activateRewards

    function test_onlyTheModuleActivates() public {
        _convertibleToken();
        vm.prank(alice);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
        vm.prank(tRouter);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
    }

    function test_nobodyActivatesBeforeAModuleIsSet() public {
        token = _deploy(CONVERTIBLE, tAdapter);
        vm.expectRevert(RewardBase.NotModule.selector);
        token.activateRewards();
    }

    function test_aTokenWithoutTheConvertibleBitCanNeverGetRewards() public {
        token = _market(0);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsNotAvailable.selector);
        token.activateRewards();
        assertFalse(token.rewardsOn());
    }

    function test_aTokenWithRewardsAlreadyRefusesActivation() public {
        token = _market(REWARDS | CONVERTIBLE);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
        token = _market(REWARDS);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
    }

    function test_activationIsOneWay() public {
        _convertibleToken();
        assertFalse(token.rewardsOn());
        assertEq(token.streams(), 0);
        vm.expectEmit(false, false, false, true, address(token));
        emit RewardsActivated(4 * UNIT);
        _activate();
        assertTrue(token.rewardsOn());
        assertEq(token.streams(), 1);
        assertEq(token.features(), CONVERTIBLE, "the launch feature set does not show it");
        vm.prank(tModule);
        vm.expectRevert(RewardBase.RewardsAlreadyOn.selector);
        token.activateRewards();
        assertTrue(token.rewardsOn());
    }

    function test_theEligibleSupplyIsTheSameBeforeAndAfterActivation() public {
        _convertibleToken();
        vm.prank(alice);
        token.transfer(tPoolManager, UNIT / 2);
        uint256 before = token.eligibleSupply();
        assertEq(before, 4 * UNIT - UNIT / 2);
        _activate();
        assertEq(token.eligibleSupply(), before);
        vm.prank(bob);
        token.transfer(tHook, UNIT / 4);
        assertEq(token.eligibleSupply(), before - UNIT / 4, "stored from now on, and kept in step");
    }

    function test_beforeActivationAnOwnerOfTokensIsNotListedAndEarnsNothing() public {
        _convertibleToken();
        assertEq(token.holderCount(), 0);
        vm.prank(tModule);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.distribute(0, 1);
        vm.expectRevert(RewardBase.InvalidStream.selector);
        token.withdrawable(0, alice);
    }

    function test_holdersFromBeforeActivationEarnWithoutBeingListed() public {
        _convertibleToken();
        _activate();
        assertEq(token.holderCount(), 0, "nobody is listed until they move or are indexed");
        assertTrue(_distribute(token, 0, 4_000_000));
        assertEq(token.accumulated(0, alice), 1_000_000);
        assertEq(token.accumulated(0, carol), 2_000_000);
        assertEq(token.withdrawable(0, carol), 2_000_000);
        vm.prank(tModule);
        token.recordPayout(0, carol, 2_000_000);
        assertEq(token.withdrawable(0, carol), 0);
    }

    function test_anEarlyHolderWhoMovesIsListedAndKeepsWhatTheirTokensEarn() public {
        _convertibleToken();
        _activate();
        _distribute(token, 0, 4_000_000);
        _later();
        vm.prank(carol);
        token.transfer(dave, UNIT);
        // Dave joined (UNIT is above the minimum); carol still holds UNIT, so she is listed as a recipient only when she receives.
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), dave);
        assertEq(token.accumulated(0, carol), 2_000_000, "what carol earned before moving stays hers");
        assertEq(token.accumulated(0, dave), 0);
    }

    // ---------------------------------------------------------------- indexHolders

    function test_indexHoldersListsEarlyHoldersOnce() public {
        _convertibleToken();
        _activate();
        address[] memory accounts = new address[](3);
        (accounts[0], accounts[1], accounts[2]) = (alice, bob, carol);
        vm.expectEmit(true, true, false, false, address(token));
        emit HolderIndexed(alice, 0);
        vm.prank(dave);
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 3);
        assertEq(token.holderAt(0), alice);
        assertEq(token.holderAt(1), bob);
        assertEq(token.holderAt(2), carol);
        vm.prank(dave);
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 3, "a second call changes nothing");
    }

    function test_indexHoldersSkipsDuplicatesNonHoldersExcludedAndSmallBalances() public {
        _convertibleToken();
        _give(token, dave, MIN_INDEX - 1);
        _activate();
        address[] memory accounts = new address[](9);
        accounts[0] = alice;
        accounts[1] = alice;
        accounts[2] = makeAddr("never held");
        accounts[3] = tPoolManager;
        accounts[4] = address(token);
        accounts[5] = DEAD;
        accounts[6] = dave;
        accounts[7] = address(0);
        accounts[8] = tModule;
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 1);
        assertEq(token.holderAt(0), alice);
    }

    function test_indexHoldersAcceptsTheMinimumBalanceExactly() public {
        _convertibleToken();
        _give(token, dave, MIN_INDEX);
        _activate();
        address[] memory accounts = new address[](1);
        accounts[0] = dave;
        token.indexHolders(accounts);
        assertEq(token.holderIndexPlusOne(dave), 1);
    }

    function test_indexHoldersDoesNothingWhileRewardsAreOffOrBeforeAModule() public {
        _convertibleToken();
        address[] memory accounts = new address[](1);
        accounts[0] = alice;
        token.indexHolders(accounts);
        assertEq(token.holderCount(), 0, "rewards are off");
        KraktToken noModule = _deploy(REWARDS, alice);
        noModule.indexHolders(accounts);
        assertEq(noModule.holderCount(), 0, "no module yet");
    }

    function test_anEmptyListIsHarmless() public {
        _convertibleToken();
        _activate();
        token.indexHolders(new address[](0));
        assertEq(token.holderCount(), 0);
    }

    // ---------------------------------------------------------------- no vote locks in Krakt

    function test_tokensHaveNoVoteLocksOrTakeover() public {
        _convertibleToken();
        string[4] memory removed = ["lock(address,uint256)", "unlock(address,uint256)", "lockedOf(address)", "takeover()"];
        for (uint256 i; i < removed.length; ++i) {
            (bool ok,) = address(token).call(abi.encodeWithSignature(removed[i], alice, UNIT));
            assertFalse(ok, removed[i]);
        }
        // Every balance stays freely transferable.
        vm.prank(alice);
        token.transfer(bob, UNIT);
        assertEq(token.balanceOf(bob), 2 * UNIT);
    }
}
