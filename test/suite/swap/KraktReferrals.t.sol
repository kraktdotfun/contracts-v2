// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktReferrals} from "../../../src/fees/KraktReferrals.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev The single-hop referral registry: off by default, bind once, no self or reciprocal binding, who may bind for whom,
///      and what `resolve` reports while the program is on or off.
contract KraktReferralsTest is SwapBase {
    KraktReferrals internal registry;
    address internal a;
    address internal b;
    address internal c;

    function setUp() public override {
        super.setUp();
        registry = d.referrals;
        a = makeAddr("a");
        b = makeAddr("b");
        c = makeAddr("c");
    }

    function _on() internal {
        vm.prank(owner);
        registry.setEnabled(true);
    }

    // ---------------------------------------------------------------- the switch

    function test_whileOffTheProgramRefusesBindings() public {
        vm.prank(owner);
        registry.setEnabled(false);
        vm.prank(a);
        vm.expectRevert(KraktReferrals.ReferralUnavailable.selector);
        registry.bind(b);
        assertEq(registry.resolve(a), address(0));
    }

    function test_onlyTheOwnerTurnsItOnOrOff() public {
        vm.prank(owner);
        registry.setEnabled(false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        registry.setEnabled(true);
        vm.expectEmit(false, false, false, true, address(registry));
        emit KraktReferrals.ReferralProgramSet(true);
        _on();
        assertTrue(registry.enabled());
    }

    function test_turningItOffKeepsBindingsButResolvesNobody() public {
        _on();
        vm.prank(a);
        registry.bind(b);
        assertEq(registry.resolve(a), b);
        vm.prank(owner);
        registry.setEnabled(false);
        assertEq(registry.referrerOf(a), b, "the binding stays");
        assertEq(registry.resolve(a), address(0), "resolution is disabled");
        _on();
        assertEq(registry.resolve(a), b, "the original binding resolves again");
    }

    // ---------------------------------------------------------------- bind

    function test_bindOnceAndForGood() public {
        _on();
        vm.expectEmit(true, true, false, true, address(registry));
        emit KraktReferrals.ReferralBound(a, b);
        vm.prank(a);
        registry.bind(b);
        assertEq(registry.referrerOf(a), b);
        vm.prank(a);
        vm.expectRevert(KraktReferrals.AlreadyBound.selector);
        registry.bind(c);
        assertEq(registry.referrerOf(a), b, "nobody can change a binding");
    }

    function test_bindRefusesZeroSelfAndReciprocal() public {
        _on();
        vm.startPrank(a);
        vm.expectRevert(KraktReferrals.InvalidReferral.selector);
        registry.bind(address(0));
        vm.expectRevert(KraktReferrals.InvalidReferral.selector);
        registry.bind(a);
        registry.bind(b);
        vm.stopPrank();
        vm.prank(b);
        vm.expectRevert(KraktReferrals.InvalidReferral.selector);
        registry.bind(a);
        assertEq(registry.referrerOf(b), address(0));
    }

    /// @dev The registry resolves a single link even in a longer ring.
    function test_aLongerRingBindsButResolvesOnlyEachDirectReferrer() public {
        _on();
        vm.prank(a);
        registry.bind(b);
        vm.prank(b);
        registry.bind(c);
        vm.prank(c);
        registry.bind(a);
        assertEq(registry.resolve(a), b);
        assertEq(registry.resolve(b), c);
        assertEq(registry.resolve(c), a);
    }

    // ---------------------------------------------------------------- tryBind

    function test_tryBindIsForAuthorizedBindersOnly() public {
        _on();
        vm.prank(alice);
        assertFalse(registry.tryBind(a, b), "an outsider cannot bind for someone else");
        assertEq(registry.referrerOf(a), address(0));
        vm.prank(address(d.router));
        assertTrue(registry.tryBind(a, b), "the router is an authorized binder");
        assertEq(registry.referrerOf(a), b);
    }

    function test_tryBindReturnsFalseInsteadOfReverting() public {
        vm.prank(owner);
        registry.setEnabled(false);
        vm.prank(address(d.router));
        assertFalse(registry.tryBind(a, b), "off");
        _on();
        vm.startPrank(address(d.router));
        assertFalse(registry.tryBind(address(0), b), "no trader");
        assertFalse(registry.tryBind(a, address(0)), "no referrer");
        assertFalse(registry.tryBind(a, a), "self");
        assertTrue(registry.tryBind(a, b));
        assertFalse(registry.tryBind(a, c), "already bound");
        assertFalse(registry.tryBind(b, a), "reciprocal");
        vm.stopPrank();
    }

    function test_authorizedBindersAreSetByTheOwnerOnly() public {
        assertTrue(registry.authorizedBinder(address(d.router)), "the deploy authorizes the router");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        registry.setAuthorizedBinder(alice, true);
        vm.startPrank(owner);
        vm.expectRevert(KraktReferrals.InvalidReferral.selector);
        registry.setAuthorizedBinder(address(0), true);
        vm.expectEmit(true, false, false, true, address(registry));
        emit KraktReferrals.BinderSet(c, true);
        registry.setAuthorizedBinder(c, true);
        registry.setAuthorizedBinder(c, false);
        vm.stopPrank();
        assertFalse(registry.authorizedBinder(c));
    }

    function test_noMultiLevelOrSignedReferralEntryPoints() public {
        string[4] memory removed = [
            "resolveLevels(address,address)",
            "bindWithPassport(address,address,bytes)",
            "passportDigest(address,address)",
            "bindManyWithPassports(address[],address[],bytes[])"
        ];
        for (uint256 i; i < removed.length; ++i) {
            (bool ok,) = address(registry).call(abi.encodeWithSignature(removed[i], a, b));
            assertFalse(ok, removed[i]);
        }
    }
}
