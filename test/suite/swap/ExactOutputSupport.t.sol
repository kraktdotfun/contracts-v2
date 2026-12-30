// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SwapBase} from "./SwapBase.sol";

contract ExactOutputSupportTest is SwapBase {
    uint256 internal unit;

    function setUp() public override {
        super.setUp();
        unit = _unitOf(QuoteKind.Native);
    }

    function test_exactOutputIsAllowedOnAPlainMarketAndTheQuoterSaysSo() public {
        address token = _marketOf(QuoteKind.Native, 0, "PLAINX");
        assertTrue(d.quoter.exactOutputAllowed(token));
        vm.prank(alice);
        (uint256 spent, uint256 got) =
            d.router.buyExactOutput{value: unit * 10}(token, 1_000_000 ether, unit * 10, alice, vm.getBlockTimestamp(), address(0));
        assertEq(got, 1_000_000 ether);
        assertGt(spent, 0);
        _next();
        vm.prank(alice);
        (uint256 sold, uint256 quoteGot) = d.router.sellExactOutput(token, unit / 10, got, alice, vm.getBlockTimestamp());
        assertEq(quoteGot, unit / 10);
        assertGt(sold, 0);
        _next();
        _gswap(token, bob, true, int256(1_000_000 ether), unit * 10);
        _next();
        _gswap(token, bob, false, int256(unit / 100), 0);
    }

    function test_exactOutputIsAllowedOnAFeeMarketOfEveryQuoteKind() public {
        for (uint256 k; k < 3; ++k) {
            QuoteKind kind = QuoteKind(k);
            address token = _marketOf(kind, 200, string.concat("PLAINK", vm.toString(k)));
            assertTrue(d.quoter.exactOutputAllowed(token));
            uint256 maxIn = _unitOf(kind) * 10;
            uint256 value = _nativeFor(token, maxIn);
            vm.prank(alice);
            (, uint256 got) =
                d.router.buyExactOutput{value: value}(token, 1_000_000 ether, maxIn, alice, vm.getBlockTimestamp(), address(0));
            assertEq(got, 1_000_000 ether);
        }
    }

    function test_theQuoterReportsFalseForAnUnknownToken() public view {
        assertFalse(d.quoter.exactOutputAllowed(address(0xbeef)));
    }

    function test_existingMarketsKeepSellingThroughBothRoutesWhenLaunchesPause() public {
        address[3] memory tokens;
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i] = _marketOf(QuoteKind(i), 200, string.concat("OPEN", vm.toString(i)));
        }
        vm.prank(owner);
        d.factory.setLaunchesPaused(true);
        for (uint256 i; i < tokens.length; ++i) {
            address token = tokens[i];
            uint256 amount = _unitOf(QuoteKind(i));
            uint256 value = _nativeFor(token, amount);
            vm.prank(alice);
            (, uint256 bought) = d.router.buyExactInput{value: value}(
                token, amount, 1, alice, vm.getBlockTimestamp(), address(0)
            );
            _next();
            vm.prank(alice);
            (, uint256 received) = d.router.sellExactInput(token, bought / 2, 1, alice, vm.getBlockTimestamp());
            assertGt(received, 0);
            _next();
            assertGt(_gswap(token, alice, false, -int256(bought / 2), 0).traderQuote, 0);
        }
    }
}
