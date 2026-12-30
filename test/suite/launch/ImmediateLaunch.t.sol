// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {LaunchBase} from "./LaunchBase.sol";

contract ImmediateLaunchTest is LaunchBase {
    function test_publicBuysOneSecondAfterLaunchWithAndWithoutRewards() public {
        KraktFactory.LaunchConfig[3] memory configs = [_cfg(0, ""), _cfg(200, _lanes(10_000, 0)), _cfg(200, _lanes(0, 10_000))];
        for (uint256 i; i < configs.length; ++i) {
            address token = _launch(creator, string.concat("OPEN", vm.toString(i)), configs[i]);
            vm.warp(vm.getBlockTimestamp() + 1);
            assertGt(_buy(token, alice, 0.01 ether), 0);
            assertGt(_buy(token, bob, 0.01 ether), 0);
        }
    }

    function test_bundledPurchaseDelaysPublicBuysByOneSecondOnly() public {
        vm.prank(creator);
        (address token, uint256 spent, uint256 bought) =
            d.router.launchAndBuy{value: 1 ether}(_token("FIRST"), _cfg(0, ""), 1 ether, 1, vm.getBlockTimestamp(), address(0));
        assertEq(spent, 1 ether);
        assertGt(bought, 0);
        assertEq(ERC20(token).balanceOf(creator), bought);
        uint256 opensAt = vm.getBlockTimestamp() + 1;
        vm.prank(bob);
        vm.expectRevert();
        d.router.buyExactInput{value: 0.01 ether}(token, 0.01 ether, 1, bob, opensAt, address(0));
        vm.warp(opensAt);
        assertGt(_buy(token, bob, 0.01 ether), 0);
    }

    function test_launchForAcceptsOnlyTheRouter() public {
        address[4] memory callers = [creator, alice, address(d.hook), owner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(KraktFactory.InvalidLaunch.selector);
            d.factory.launchFor(creator, _token("LF"), _cfg(0, ""));
        }
        vm.prank(address(d.router));
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launchFor(address(0), _token("LF"), _cfg(0, ""));
        vm.prank(address(d.router));
        (address token,) = d.factory.launchFor(alice, _token("LFR"), _cfg(0, ""));
        assertEq(d.marketCore.market(token).creator, alice);
    }

    function test_directLaunchRefusesLockAndVestDurations() public {
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.lockDuration = 1 days;
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("LKD"), config);
        config.lockDuration = 0;
        config.vestDuration = 1 days;
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("LKD"), config);
    }

}
