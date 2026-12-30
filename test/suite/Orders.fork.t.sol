// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktOrders} from "../../src/market/KraktOrders.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev Gas-free signed orders against Ink's real Permit2, USDC and ETH/USDC pool. Needs INK_RPC, otherwise skipped.
contract OrdersForkTest is KraktBase {
    KraktOrders internal orders;
    address internal user;
    uint256 internal userKey;
    address internal relay = makeAddr("krakt v2 relay");

    function setUp() public override {
        super.setUp();
        if (!forked) return;
        orders = d.orders;
        (user, userKey) = makeAddrAndKey("krakt v2 order user");
        vm.prank(INK_POOL_MANAGER);
        ERC20(INK_USDC).transfer(user, 500e6);
        vm.prank(user);
        ERC20(INK_USDC).approve(PERMIT2, type(uint256).max);
    }

    modifier onFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _order(address token, bool isBuy, uint256 amount, uint256 minOut, uint256 maxFee, uint256 nonce)
        internal
        view
        returns (KraktOrders.Order memory)
    {
        return KraktOrders.Order(user, token, INK_USDC, isBuy, amount, minOut, maxFee, 3_000, 60, nonce, vm.getBlockTimestamp() + 600);
    }

    function _sign(KraktOrders.Order memory o, uint256 key) internal view returns (bytes memory) {
        (, bytes memory domain) = PERMIT2.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        bytes32 permitted = keccak256(
            abi.encode(keccak256("TokenPermissions(address token,uint256 amount)"), o.isBuy ? o.cash : o.token, o.amountIn)
        );
        bytes32 typeHash = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,", orders.WITNESS_TYPE()
            )
        );
        bytes32 hash = keccak256(abi.encode(typeHash, permitted, address(orders), o.nonce, o.deadline, orders.orderHash(o)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", abi.decode(domain, (bytes32)), hash)));
        return abi.encodePacked(r, s, v);
    }

    function test_buyAndSellWithoutHoldingAnyGasCoin() public onFork {
        address token = _launchLanes("GFREE", 10_000, 0);
        KraktOrders.Order memory buy = _order(token, true, 100e6, 1, 1e6, 1);
        bytes memory signature = _sign(buy, userKey);
        assertEq(user.balance, 0);
        vm.recordLogs();
        vm.prank(relay);
        uint256 out = orders.fill(buy, 0.2e6, signature);
        assertTrue(_tradedAs(user), "the trade shows the signer");
        assertEq(ERC20(token).balanceOf(user), out);
        assertEq(ERC20(INK_USDC).balanceOf(relay), 0.2e6);
        vm.prank(relay);
        vm.expectRevert();
        orders.fill(buy, 0, signature);

        vm.prank(user);
        ERC20(token).approve(PERMIT2, type(uint256).max);
        _next();
        KraktOrders.Order memory sale = _order(token, false, out, 1e6, 1e6, 2);
        signature = _sign(sale, userKey);
        vm.prank(relay);
        uint256 back = orders.fill(sale, 0.2e6, signature);
        assertEq(ERC20(token).balanceOf(user), 0);
        assertGt(back, 85e6);
        assertEq(ERC20(INK_USDC).balanceOf(address(orders)), 0);
        assertEq(address(orders).balance, 0);
        assertEq(orders.msgSender(), address(0));
    }

    function test_nothingSignedCanBeChanged() public onFork {
        address token = _launchPlain("SIGNED");
        KraktOrders.Order memory o = _order(token, true, 50e6, 1, 1e6, 1);
        bytes memory signature = _sign(o, userKey);
        o.minOut = 2;
        vm.expectRevert();
        orders.fill(o, 0, signature);
        o.minOut = 1;
        o.trader = bob;
        vm.expectRevert();
        orders.fill(o, 0, signature);
        o.trader = user;
        vm.expectRevert(KraktOrders.InvalidOrder.selector);
        orders.fill(o, 1e6 + 1, signature);
        bytes memory wrong = _sign(o, userKey + 1);
        vm.expectRevert();
        orders.fill(o, 0, wrong);
        orders.fill(o, 1e6, signature);
    }

    function test_minimumDeadlineAndDirectCallbackHold() public onFork {
        address token = _launchPlain("LIMIT");
        KraktOrders.Order memory o = _order(token, true, 50e6, 1e27, 0, 1);
        bytes memory signature = _sign(o, userKey);
        vm.expectRevert();
        orders.fill(o, 0, signature);
        assertEq(ERC20(INK_USDC).balanceOf(user), 500e6);
        o.minOut = 1;
        signature = _sign(o, userKey);
        _skip(601);
        vm.expectRevert();
        orders.fill(o, 0, signature);
        vm.prank(INK_POOL_MANAGER);
        vm.expectRevert(KraktOrders.Unauthorized.selector);
        orders.unlockCallback("");
    }

    /// @dev An order signed before Krakt's fee went up fills only while its own minimum still holds, and stays usable after.
    function test_aSignedOrderIsProtectedWhenTheFeeGoesUp() public onFork {
        address token = _launchPlain("RAISE");
        vm.prank(owner);
        d.hook.setPlatformFeeBps(0);
        KraktOrders.Order memory o = _order(token, true, 50e6, 1, 0, 1);
        bytes memory signature = _sign(o, userKey);
        uint256 state = vm.snapshotState();
        uint256 atZero = orders.fill(o, 0, signature);
        vm.revertToState(state);

        o.minOut = atZero;
        signature = _sign(o, userKey);
        vm.prank(owner);
        d.hook.setPlatformFeeBps(100);
        vm.expectRevert();
        orders.fill(o, 0, signature);
        assertEq(ERC20(INK_USDC).balanceOf(user), 500e6, "nothing was taken");

        vm.prank(owner);
        d.hook.setPlatformFeeBps(0);
        assertEq(orders.fill(o, 0, signature), atZero);
        assertEq(ERC20(token).balanceOf(user), atZero);

        // With room in the minimum it fills at the new rate.
        _next();
        o = _order(token, true, 50e6, atZero * 9 / 10, 0, 2);
        signature = _sign(o, userKey);
        vm.prank(owner);
        d.hook.setPlatformFeeBps(100);
        uint256 out = orders.fill(o, 0, signature);
        assertGe(out, o.minOut);
        assertLt(out, atZero);
    }

    /// @dev Whether some event of the hook since `recordLogs` names `who` in its second topic after the signature.
    function _tradedAs(address who) private returns (bool) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            for (uint256 j = 1; j < logs[i].topics.length; ++j) {
                if (logs[i].topics[j] == bytes32(uint256(uint160(who)))) return true;
            }
        }
        return false;
    }
}
