// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {KraktBurner, buybackPriceLimit} from "../../../src/fees/KraktBurner.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

contract BuybackPriceLimitTest is Test {
    /// @dev Compare the actual squared prices with no decimal rounding, even above 128 bits.
    function _within(uint160 start, uint160 end, uint16 bps) private pure returns (bool) {
        (uint256 leftHi, uint256 leftLo) = Math.mul512(start, uint256(start) * 10_000);
        (uint256 rightHi, uint256 rightLo) = Math.mul512(end, uint256(end) * (10_000 + bps));
        return leftHi < rightHi || (leftHi == rightHi && leftLo <= rightLo);
    }

    function _checkLimit(uint160 start, uint16 bps) private pure {
        uint160 limit = buybackPriceLimit(start, bps);
        assertLt(limit, start);
        assertTrue(_within(start, limit, bps));
        // A smaller limit beyond the ceiling and the divisor's rounding margin must breach the cap.
        uint160 lower = limit - 1 - uint160(Math.ceilDiv(start, 1e36));
        assertFalse(_within(start, lower, bps));
    }

    function test_limitsAtBothEndsOfThePoolPriceRange() public pure {
        uint16[3] memory impacts = [uint16(1), 200, 2_000];
        for (uint256 i; i < impacts.length; ++i) {
            _checkLimit(TickMath.MIN_SQRT_PRICE + 1, impacts[i]);
            _checkLimit(1 << 96, impacts[i]);
            _checkLimit(TickMath.MAX_SQRT_PRICE - 1, impacts[i]);
        }
    }

    function testFuzz_priceLimitNeverExceedsConfiguredImpact(uint160 start, uint16 bps) public pure {
        start = uint160(bound(start, TickMath.MIN_SQRT_PRICE + 1, TickMath.MAX_SQRT_PRICE - 1));
        bps = uint16(bound(bps, 1, 2_000));
        _checkLimit(start, bps);
    }
}

contract DynamicBuybackTest is FeeVaultBase {
    uint256 private constant RATE = 0.001 ether;

    function test_onlyOwnerCanReturnFundedEthToTheCurrentTreasuryImmediately() public {
        KraktBurner burner = d.burner;
        vm.deal(address(burner), 3 ether);
        uint48 next = burner.nextBuyAt();
        uint256 oldBalance = treasury.balance;
        address operator = d.converter.operator();
        vm.expectRevert(KraktBurner.Unauthorized.selector);
        vm.prank(operator);
        burner.withdrawBuybackEth(1 ether);
        vm.prank(owner);
        burner.withdrawBuybackEth(1 ether);
        assertEq(treasury.balance, oldBalance + 1 ether);
        assertEq(address(burner).balance, 2 ether);
        uint256 before = bob.balance;
        vm.startPrank(owner);
        d.ledger.setTreasury(bob);
        burner.setPaused(true);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.withdrawBuybackEth(3 ether);
        burner.withdrawBuybackEth(2 ether);
        vm.stopPrank();
        assertEq(bob.balance, before + 2 ether);
        assertEq(burner.nextBuyAt(), next);
        assertEq(address(burner).balance, 0);
    }

    function test_fundedBudgetScalesPastBothOldCeilingsAndCanBeCapped() public {
        KraktBurner burner = d.burner;
        vm.deal(address(burner), 0);
        assertEq(burner.fundedBudget(RATE), 0);
        vm.deal(address(burner), 5 * RATE);
        assertEq(burner.fundedBudget(RATE), 5 * RATE);
        vm.deal(address(burner), 100 * RATE);
        assertEq(burner.fundedBudget(RATE), 20 * RATE);
        vm.deal(address(burner), 10_000 * RATE);
        assertEq(burner.fundedBudget(RATE), 1_000 * RATE);
        // Without a dollar rate only the funded percentage and the ETH cap size a buy.
        assertEq(burner.fundedBudget(0), 1_000 * RATE);
        vm.prank(owner);
        burner.setBuybackPolicy(1 ether, 10, 500, 80, 120);
        assertEq(burner.fundedBudget(RATE), 500 * RATE);
        vm.prank(owner);
        burner.setPace(0.1 ether, 90);
        assertEq(burner.fundedBudget(RATE), 0.1 ether);
        vm.prank(owner);
        burner.setPace(0, 90);
        assertEq(burner.fundedBudget(RATE), 0);
    }

    function test_onlyOwnerSetsBoundedPolicyWithoutRedrawingTheTimer() public {
        KraktBurner burner = d.burner;
        uint256 initial = burner.steppedAt();
        uint256 scheduled = burner.nextBuyAt();
        assertEq(scheduled, initial + 30);
        address operator = d.converter.operator();
        vm.expectRevert(KraktBurner.Unauthorized.selector);
        vm.prank(operator);
        burner.setBuybackPolicy(1 ether, 10, 500, 90, 120);
        vm.startPrank(owner);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setBuybackPolicy(1 ether, 0, 500, 90, 120);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setBuybackPolicy(1 ether, 10, 10_001, 90, 120);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setBuybackPolicy(1 ether, 10, 500, 0, 120);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setBuybackPolicy(1 ether, 10, 500, 120, 119);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setBuybackPolicy(1 ether, 10, 500, 90, 30 days + 1);
        burner.setPaused(true);
        burner.setBuybackPolicy(1 ether, 10, 500, 600, 900);
        burner.setPaused(false);
        vm.stopPrank();
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(burner).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(burner.interval(), 600);
        assertEq(burner.maxInterval(), 900);
        assertEq(burner.steppedAt(), initial);
        assertEq(burner.nextBuyAt(), scheduled);
    }

    function test_thePaceIsASteadyThirtySecondsAndCanBeOneSecond() public {
        KraktBurner burner = d.burner;
        assertEq(burner.interval(), 30);
        assertEq(burner.maxInterval(), 30);
        assertEq(burner.nextBuyAt(), burner.steppedAt() + 30);
        uint32[2][3] memory accepted = [[uint32(120), 120], [uint32(1), 1], [uint32(1), 30 days]];
        for (uint256 i; i < accepted.length; ++i) {
            vm.prank(owner);
            burner.setBuybackPolicy(1 ether, 20, 1_000, accepted[i][0], accepted[i][1]);
            assertEq(burner.interval(), accepted[i][0]);
            assertEq(burner.maxInterval(), accepted[i][1]);
        }
    }

    function test_onlyTheOwnerSetsABoundedPriceImpact() public {
        KraktBurner burner = d.burner;
        assertEq(burner.maxImpactBps(), 200);
        address operator = d.converter.operator();
        vm.expectRevert(KraktBurner.Unauthorized.selector);
        vm.prank(operator);
        burner.setMaxImpact(300);
        vm.startPrank(owner);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setMaxImpact(0);
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        burner.setMaxImpact(2_001);
        burner.setMaxImpact(1);
        assertEq(burner.maxImpactBps(), 1);
        vm.expectEmit(address(burner));
        emit KraktBurner.MaxImpactSet(2_000);
        burner.setMaxImpact(2_000);
        vm.stopPrank();
        assertEq(burner.maxImpactBps(), 2_000);
    }
}
