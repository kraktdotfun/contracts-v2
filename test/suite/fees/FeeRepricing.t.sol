// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeePrice} from "../../../src/fees/FeePrice.sol";

/// @dev The reference a fee sale is held to after an ETH move.
contract FeeRepricingTest is Test {
    uint160 private constant Q96 = 1 << 96;

    function test_saleReferencesTrackTheCorrectDirection() public pure {
        assertEq(FeePrice.sale(Q96, Q96 * 4, 1 ether, 4 ether), Q96 * 4);
        assertEq(FeePrice.sale(Q96, Q96 / 4, 1 ether, 0.25 ether), Q96 / 4);
        assertEq(FeePrice.sale(Q96, Q96, 1 ether, 4 ether), Q96);
    }

    function test_tokenOnlyChangesCannotMoveTheReferenceByThemselves() public pure {
        assertEq(FeePrice.sale(Q96, Q96 / 4, 1 ether, 1 ether), Q96);
        assertEq(FeePrice.sale(Q96, Q96 / 4, 0, 1 ether), Q96);
        assertEq(FeePrice.sale(Q96, Q96 / 4, 1 ether, 0), Q96);
        uint160 mid = Q96 * 2;
        uint160 basis = FeePrice.sale(Q96, mid, 1 ether, 4 ether);
        assertTrue(basis == Q96 || basis == Q96 * 4);
        assertNotEq(basis, mid);
    }
}
