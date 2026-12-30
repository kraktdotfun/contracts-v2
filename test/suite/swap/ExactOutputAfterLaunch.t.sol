// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Measured, SwapBase} from "./SwapBase.sol";

contract ExactOutputAfterLaunchTest is SwapBase {
    function test_nativeQuoteFee0() public {
        _run(QuoteKind.Native, 0);
    }

    function test_nativeQuoteFee1() public {
        _run(QuoteKind.Native, 100);
    }

    function test_nativeQuoteFee2() public {
        _run(QuoteKind.Native, 200);
    }

    function test_nativeQuoteFee3() public {
        _run(QuoteKind.Native, 300);
    }

    function test_18DecimalQuoteFee0() public {
        _run(QuoteKind.Dec18, 0);
    }

    function test_18DecimalQuoteFee1() public {
        _run(QuoteKind.Dec18, 100);
    }

    function test_18DecimalQuoteFee2() public {
        _run(QuoteKind.Dec18, 200);
    }

    function test_18DecimalQuoteFee3() public {
        _run(QuoteKind.Dec18, 300);
    }

    function test_6DecimalQuoteFee0() public {
        _run(QuoteKind.Dec6, 0);
    }

    function test_6DecimalQuoteFee1() public {
        _run(QuoteKind.Dec6, 100);
    }

    function test_6DecimalQuoteFee2() public {
        _run(QuoteKind.Dec6, 200);
    }

    function test_6DecimalQuoteFee3() public {
        _run(QuoteKind.Dec6, 300);
    }

    function _run(QuoteKind kind, uint16 feeBps) internal {
        uint256 unit = _unitOf(kind);
        (address token, uint256 got) = _launchWithBuy(kind, feeBps, unit * 20);
        uint256 launchedAt = d.marketCore.market(token).launchTimestamp;
        assertEq(launchedAt, vm.getBlockTimestamp(), "still in the launch second");

        // Nobody else buys in the launch second.
        uint256 value = _nativeFor(token, unit * 10);
        vm.prank(alice);
        vm.expectRevert();
        d.router.buyExactOutput{value: value}(token, got / 10, unit * 10, alice, launchedAt, address(0));
        // Same second: exact-output sells work, through the router and through the generic swap contract.
        _sellExactOut(token, creator, unit * 2, got, true);
        _sellExactOut(token, creator, unit, got, false);

        // The next second: all four exact-output paths work.
        vm.warp(launchedAt + 1);
        vm.roll(vm.getBlockNumber() + 1);
        _buyExactOut(token, alice, got / 10, unit * 10, true);
        _buyExactOut(token, bob, got / 10, unit * 10, false);
        // Each buyer holds about two units' worth of tokens, so a sell of one unit and of half a unit fit.
        _sellExactOut(token, alice, unit, ERC20(token).balanceOf(alice), true);
        _sellExactOut(token, bob, unit / 2, ERC20(token).balanceOf(bob), false);
    }

    function _launchWithBuy(QuoteKind kind, uint16 feeBps, uint256 amountIn) internal returns (address token, uint256 got) {
        address quote = _quoteAddress(kind);
        bytes memory moduleConfig = feeBps == 0 ? bytes("") : _lanes(10_000, 0);
        if (quote != address(0)) {
            vm.prank(creator);
            ERC20(quote).approve(address(d.router), type(uint256).max);
        }
        uint256 value = quote == address(0) ? amountIn : 0;
        uint256 deadline = vm.getBlockTimestamp();
        vm.prank(creator);
        (token,, got) = d.router.launchAndBuy{value: value}(
            _token(string.concat("EXO", vm.toString(uint256(kind)), vm.toString(feeBps))),
            _cfgFor(quote, _startCapOf(kind), feeBps, moduleConfig),
            amountIn,
            1,
            deadline,
            address(0)
        );
        _approveAll(token);
    }

    // ---------------------------------------------------------------- one exact-output buy, checked to the wei

    function _buyExactOut(address token, address who, uint256 tokensOut, uint256 maxIn, bool viaRouter) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 value = _nativeFor(token, maxIn);
        Before memory b = _snapshot(token, who);
        vm.recordLogs();
        uint256 spent;
        if (viaRouter) {
            vm.prank(who);
            uint256 received;
            (spent, received) = d.router.buyExactOutput{value: value}(token, tokensOut, maxIn, who, vm.getBlockTimestamp(), address(0));
            assertEq(received, tokensOut, "the router returns the asked tokens");
        } else {
            _rawSwap(token, who, true, int256(tokensOut), 0, value);
        }
        Measured memory m = _measure(token, who, true, b);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        uint256 poolIn = uint256(m.poolQuote);
        uint256 fee = _feeOnTop(poolIn, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        assertEq(m.traderTokens, int256(tokensOut), "the buyer receives exactly the asked tokens");
        assertEq(m.traderQuote, -int256(poolIn + fee), "the buyer pays the pool's input plus the fee on top, nothing more");
        assertEq(m.managerQuote, int256(poolIn + fee));
        assertEq(m.hookClaim, int256(fee), "the hook claim is ceil(X*1e4/(1e4-bps)) - X");
        assertEq(m.treasuryCredit, int256(platform), "the platform part rounds down");
        assertEq(m.projectCredit, int256(fee - platform), "the creator part is the rest");
        if (viaRouter) assertEq(spent, poolIn + fee, "the router reports what was spent");
        assertLe(poolIn + fee, maxIn);

        assertTrue(e.found && e.isBuy, "Buy event");
        assertEq(e.quote, poolIn + fee);
        assertEq(e.tokens, tokensOut);
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
    }

    // ---------------------------------------------------------------- one exact-output sell, checked to the wei

    function _sellExactOut(address token, address who, uint256 quoteOut, uint256 maxTokensIn, bool viaRouter) internal {
        (uint256 bps, uint256 protocolBps) = _bps(token);
        uint256 fee = _feeOnTop(quoteOut, bps);
        uint256 platform = _platformPart(fee, protocolBps, bps);
        Before memory b = _snapshot(token, who);
        vm.recordLogs();
        if (viaRouter) {
            vm.prank(who);
            (uint256 sold, uint256 received) = d.router.sellExactOutput(token, quoteOut, maxTokensIn, who, vm.getBlockTimestamp());
            assertEq(received, quoteOut, "the router returns the asked quote");
            assertGt(sold, 0);
        } else {
            _rawSwap(token, who, false, int256(quoteOut), 0, 0);
        }
        Measured memory m = _measure(token, who, false, b);
        TradeEvent memory e = _lastTradeEvent(vm.getRecordedLogs());

        assertEq(m.traderQuote, int256(quoteOut), "the seller receives exactly the asked quote");
        assertEq(m.managerQuote, -int256(quoteOut), "the pool manager pays out the asked amount");
        assertEq(m.hookClaim, int256(fee), "the hook claim is ceil(N*1e4/(1e4-bps)) - N");
        assertEq(m.treasuryCredit, int256(platform));
        assertEq(m.projectCredit, int256(fee - platform));
        assertLt(m.traderTokens, 0, "the seller gave tokens");
        assertLe(uint256(-m.traderTokens), maxTokensIn);
        assertGe(uint256(-m.poolQuote), quoteOut + fee, "the pool pays out the net amount plus the fee");
        assertLe(uint256(-m.poolQuote), quoteOut + fee + 1);

        assertTrue(e.found && !e.isBuy, "Sell event");
        assertEq(e.quote, quoteOut + fee, "Sell.quoteOut is the pool output before fees");
        assertEq(e.tokens, uint256(-m.traderTokens));
        assertEq(e.platformFee, platform);
        assertEq(e.projectFee, fee - platform);
    }
}
