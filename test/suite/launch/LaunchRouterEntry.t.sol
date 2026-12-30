// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktLockBox} from "../../../src/market/KraktLock.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev The router's launch entry point `launchAndBuy`. Krakt has no relayed (signed-order) launch path.
contract LaunchRouterEntryTest is LaunchBase {
    // ---------------------------------------------------------------- launchAndBuy

    function test_launchAndBuyLaunchesAndBuysForTheCaller() public {
        uint256 before = creator.balance;
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy{value: 2 ether}(_token("LB1"), _cfg(0, ""), 2 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 2 ether);
        assertEq(before - creator.balance, 2 ether, "the creator pays the whole amount");
        assertEq(ERC20(token).balanceOf(creator), bought);
        assertEq(d.marketCore.market(token).creator, creator);
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY);
    }

    function test_launchAndBuyWithNoBuyOnlyLaunches() public {
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy(_token("LB2"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 0);
        assertEq(bought, 0);
        assertEq(ERC20(token).balanceOf(creator), 0);
        assertEq(d.marketCore.market(token).creator, creator);
    }

    function test_aLaunchWithNoBuyRefusesStrayValueMinimumsAndDurations() public {
        KraktFactory.TokenConfig memory tc = _token("LB3");
        vm.startPrank(creator);
        vm.expectRevert(KraktRouter.InvalidAmount.selector);
        d.router.launchAndBuy{value: 1 wei}(tc, _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(KraktRouter.InvalidAmount.selector);
        d.router.launchAndBuy(tc, _cfg(0, ""), 0, 1, vm.getBlockTimestamp(), address(0));
        vm.stopPrank();
    }

    function test_launchAndBuyRefusesAnExpiredDeadline() public {
        vm.prank(creator);
        vm.expectRevert(KraktRouter.Expired.selector);
        d.router.launchAndBuy{value: 1 ether}(_token("LB4"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp() - 1, address(0));
        vm.prank(creator);
        d.router.launchAndBuy{value: 1 ether}(_token("LB4"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
    }

    function test_launchAndBuyChecksTheValueSentAgainstTheQuote() public {
        vm.startPrank(creator);
        vm.expectRevert(KraktRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 0.5 ether}(_token("LB5"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        vm.expectRevert(KraktRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 2 ether}(_token("LB5"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        // An ERC-20 quote takes no native coin.
        quote18.approve(address(d.router), type(uint256).max);
        vm.expectRevert(KraktRouter.InvalidValue.selector);
        d.router.launchAndBuy{value: 1 wei}(
            _token("LB6"), _cfgFor(address(quote18), 5_000 ether, 0, ""), 100 ether, 1, vm.getBlockTimestamp(), address(0)
        );
        vm.stopPrank();
    }

    function test_launchAndBuyPullsAnErc20QuoteFromTheCaller() public {
        vm.startPrank(creator);
        quote6.approve(address(d.router), type(uint256).max);
        uint256 before = quote6.balanceOf(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy(_token("LB7"), _cfgFor(address(quote6), 5_000e6, 0, ""), 50e6, 1, vm.getBlockTimestamp(), address(0));
        vm.stopPrank();
        assertEq(spent, 50e6);
        assertEq(before - quote6.balanceOf(creator), 50e6);
        assertEq(ERC20(token).balanceOf(creator), bought);
    }

    function test_launchAndBuyWithATooHighMinimumRevertsTheWholeLaunch() public {
        uint256 markets = d.marketCore.marketCount();
        vm.prank(creator);
        vm.expectPartialRevert(KraktRouter.MinimumOutput.selector);
        d.router.launchAndBuy{value: 1 ether}(_token("LB8"), _cfg(0, ""), 1 ether, type(uint256).max, vm.getBlockTimestamp(), address(0));
        assertEq(d.marketCore.marketCount(), markets, "no market was left behind");
    }

    function test_launchAndBuyBindsTheReferrerToTheCreatorWithOrWithoutABuy() public {
        vm.prank(creator);
        d.router.launchAndBuy(_token("LB9"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), alice);
        assertEq(d.referrals.referrerOf(creator), alice);
        vm.prank(carol);
        d.router.launchAndBuy{value: 1 ether}(_token("LBA"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), alice);
        assertEq(d.referrals.referrerOf(carol), alice);
        // A referrer that cannot be bound (the creator themself) never blocks the launch.
        vm.prank(bob);
        d.router.launchAndBuy(_token("LBB"), _cfg(0, ""), 0, 0, vm.getBlockTimestamp(), bob);
        assertEq(d.referrals.referrerOf(bob), address(0));
    }

    function test_theRouterKeepsNothingAfterALaunchBuy() public {
        vm.prank(creator);
        (address token,,) =
            d.router.launchAndBuy{value: 1 ether}(_token("LBC"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(address(d.router).balance, 0);
        assertEq(ERC20(token).balanceOf(address(d.router)), 0);
        assertEq(d.router.msgSender(), address(0));
        assertEq(d.router.holder(), address(0));
    }
}
