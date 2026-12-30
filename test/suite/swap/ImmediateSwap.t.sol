// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SwapBase} from "./SwapBase.sol";

contract ImmediateSwapTest is SwapBase {
    /// @dev The launch transaction can buy once in the launch second. Everyone sells at once and buys from the next second.
    function test_publicTradingOpensOneSecondAfterTheLaunch() public {
        address token = _launch(creator, "OPEN", _cfg(0, ""));
        _approveAll(token);
        uint256 unit = _unitOf(QuoteKind.Native);
        uint256 launchedAt = vm.getBlockTimestamp();
        vm.prank(alice);
        (, uint256 got) = d.router.buyExactInput{value: unit}(token, unit, 1, alice, launchedAt, address(0));
        assertGt(got, 0);
        assertGt(_gswap(token, alice, false, -int256(got / 2), 0).traderQuote, 0);
        vm.prank(alice);
        (, uint256 paid) = d.router.sellExactInput(token, got / 2, 1, alice, launchedAt);
        assertGt(paid, 0);
        // A later block of the same second is still closed.
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(bob);
        vm.expectRevert();
        d.router.buyExactInput{value: unit}(token, unit, 1, bob, launchedAt, address(0));
        vm.warp(launchedAt + 1);
        assertGt(_gswap(token, bob, true, -int256(unit), unit).traderTokens, 0);
        assertGt(_buy(token, bob, unit), 0);
    }

    function test_theLaunchTransactionMayBuyLaterWhenItLaunchedWithoutABuy() public {
        vm.prank(creator);
        (address token,, uint256 bought) =
            d.router.launchAndBuy(_token("ZERO"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        assertEq(bought, 0);
        assertGt(_buy(token, alice, 0.01 ether), 0);
    }
}
