// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFeeConverter} from "../../../src/fees/KraktFeeConverter.sol";
import {PoolDiscoveryValuation} from "../../../src/launch/PoolDiscoveryValuation.sol";
import {KraktSwapQuoter} from "../../../src/lens/KraktSwapQuoter.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev Keep the Ink configuration and control the valuation and route quotes independently.
contract AutomaticFeeLimitsForkTest is KraktBase {
    uint256 private base;

    function setUp() public override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
        assertEq(address(d.converter.valuation()), address(d.valuation));
        // The rate stored by the deployment.
        (uint208 initial,) = d.converter.ethRate();
        base = initial;
        assertGt(base, 0);
        // The shared setup lets time pass after the deployment. Start every test from a rate stored right now.
        _price(base, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        vm.prank(address(d.burner));
        d.converter.syncRate();
    }

    function _price(uint256 price, PoolDiscoveryValuation.Source source, uint256 depth, bool qualified) private {
        vm.mockCall(
            address(d.valuation),
            abi.encodeCall(PoolDiscoveryValuation.feePriceInfoDetailed, (address(0), 1 ether)),
            abi.encode(price, source, depth, qualified)
        );
    }

    function _cap(address asset) private view returns (uint128 amount) {
        (amount,,,,) = d.converter.limits(asset);
    }

    function test_removingAnInkDollarStopsItsDirectAndPairedAutomaticSales() public {
        address[3] memory dollars = _inkFeeBridges();
        address operator = d.converter.operator();
        KraktSwap.Path[] memory empty = new KraktSwap.Path[](0);
        for (uint256 i = 1; i < dollars.length; ++i) {
            address dollar = dollars[i];
            address token = _launch(creator, i == 1 ? "GPAIR" : "TPAIR", _cfgFor(dollar, 5_000e6, 0, ""));
            assertEq(_cap(dollar), 20e6);
            uint128 paired = _cap(token);
            assertGt(paired, 0);
            vm.prank(owner);
            d.valuation.setFeeDollar(dollar, false);
            assertTrue(d.swap.feeBridges(dollar));
            assertEq(_cap(dollar), 0);
            assertEq(_cap(token), 0);
            assertEq(_cap(INK_USDC), 20e6);
            vm.expectRevert(KraktFeeConverter.Disabled.selector);
            vm.prank(address(d.ledger));
            d.converter.planSale(operator, dollar, 20e6, 1, block.timestamp + 60, empty);
            vm.prank(owner);
            d.valuation.setFeeDollar(dollar, true);
            assertEq(_cap(dollar), 20e6);
            assertEq(_cap(token), paired);
        }
    }

    function test_newDollarUsesItsOwnDecimalsAndNeedsSeparateBridgeApprovalForPairs() public {
        address dollar = address(quote18);
        address token = _launch(creator, "PAIR", _cfgFor(dollar, 5_000 ether, 0, ""));
        assertEq(_cap(dollar), 0);
        vm.prank(owner);
        d.valuation.setFeeDollar(dollar, true);
        (uint128 amount,,, uint160 floor, uint160 ceiling) = d.converter.limits(dollar);
        assertEq(amount, 20 ether);
        uint256 price = (base << 96) / 1 ether;
        assertEq(floor, price * 95 / 100);
        assertEq(ceiling, price * 105 / 100);
        assertEq(_cap(token), 0);
        vm.prank(owner);
        d.swap.setFeeBridge(dollar, true);
        assertGt(_cap(token), 1 ether);
        vm.prank(owner);
        d.valuation.setFeeDollar(dollar, false);
        assertEq(_cap(dollar), 0);
        assertEq(_cap(token), 0);
    }

    function _assertLiveLimits(uint256 live, uint256 rate) private {
        _price(live, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        vm.deal(address(d.burner), rate * 100);
        assertEq(d.converter.maxBuyWei(), rate * 20);
        address[3] memory stables = _inkFeeBridges();
        for (uint256 i; i < stables.length; ++i) {
            (uint128 amount, uint32 interval, uint16 impact, uint160 floor, uint160 ceiling) = d.converter.limits(stables[i]);
            assertEq(amount, 20e6);
            assertEq(interval, 30);
            assertEq(impact, 100);
            uint256 price = (rate << 96) / 1e6;
            assertEq(floor, price * 95 / 100);
            assertEq(ceiling, price * 105 / 100);
        }
        assertEq(_cap(INK_WETH), 0);
    }

    function test_ethRateFollowsThePoolsAtABoundedPaceInBothDirections() public {
        (uint208 stored, uint48 updated) = d.converter.ethRate();
        assertEq(stored, base);
        assertEq(updated, vm.getBlockTimestamp());
        // Nothing moves in the same block, whatever the pools say.
        _assertLiveLimits(base, base);
        _assertLiveLimits(base / 4, base);
        _assertLiveLimits(base * 4, base);
        _skip(60);
        uint256 minute = base * (60 * 42) / 1e6;
        _assertLiveLimits(base / 4, base - minute);
        _assertLiveLimits(base * 4, base + minute);
        // A move inside the allowance is followed exactly.
        _assertLiveLimits(base + minute / 2, base + minute / 2);
        // A long quiet period never allows more than 5%.
        _skip(30 days);
        uint256 most = base * 50_000 / 1e6;
        _assertLiveLimits(base / 4, base - most);
        _assertLiveLimits(base * 4, base + most);
    }

    function test_firstSampleCannotUseAFalseEthPrice() public {
        // With no earlier price for the asset, the shared rate alone has to refuse the quote.
        assertEq(_saleMinimum(base / 100, base / 100), 0);
        (uint160 price,) = d.converter.feeReference(INK_USDC);
        assertEq(price, 0);
        _skip(30);
        assertEq(_saleMinimum(base / 100, base / 100), 0);
        (price,) = d.converter.feeReference(INK_USDC);
        assertEq(price, 0);
    }

    function test_salesResumeByThemselvesAfterALargeRealEthMove() public {
        assertEq(_saleMinimum(base, base), 0);
        uint256 rate = base * 130 / 100;
        uint256 start = vm.getBlockTimestamp();
        uint256 minimum;
        while (minimum == 0) {
            _skip(60);
            minimum = _saleMinimum(rate, rate);
            assertLt(vm.getBlockTimestamp() - start, 3 hours);
        }
        assertGt(vm.getBlockTimestamp() - start, 1 hours);
        assertGe(minimum, rate * 20 * 9900 / 10_000);
    }

    function test_onlyTheBurnerCanSyncTheRateOutsideASale() public {
        _skip(60);
        _price(base * 4, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        address operator = d.converter.operator();
        address[3] memory callers = [operator, owner, alice];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
            vm.prank(callers[i]);
            d.converter.syncRate();
        }
        vm.prank(address(d.burner));
        d.converter.syncRate();
        (uint208 stored,) = d.converter.ethRate();
        assertEq(stored, base + base * (60 * 42) / 1e6);
        // An unusable price leaves the stored rate alone.
        _skip(60);
        _price(0, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        vm.prank(address(d.burner));
        d.converter.syncRate();
        (uint208 kept,) = d.converter.ethRate();
        assertEq(kept, stored);
    }

    function test_theBuybackBudgetScalesWithFundedEthIndependentlyOfSaleLimits() public {
        _price(base, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        vm.deal(address(d.burner), 0);
        assertEq(d.converter.maxBuyWei(), 0);
        assertEq(_cap(INK_USDC), 20e6);
        vm.deal(address(d.burner), base * 3);
        assertEq(d.converter.maxBuyWei(), base * 3);
        vm.deal(address(d.burner), base * 1_000);
        assertEq(d.converter.maxBuyWei(), base * 100);
        assertEq(_cap(INK_USDC), 20e6);
    }

    function _backlog(uint256 units) private {
        vm.mockCall(address(d.ledger), abi.encodeWithSignature("pendingSale(address)", INK_USDC), abi.encode(units));
    }

    function test_backlogAndObservedDepthBothBoundSalesWithoutMovingThePriceFloor() public {
        _price(base, PoolDiscoveryValuation.Source.Pool, 10_000 ether, true);
        _backlog(100e6);
        (uint128 small,,, uint160 floor, uint160 ceiling) = d.converter.limits(INK_USDC);
        assertEq(small, 20e6);
        _backlog(1_000e6);
        (uint128 large,,, uint160 newFloor, uint160 newCeiling) = d.converter.limits(INK_USDC);
        assertEq(large, 100e6);
        assertEq(newFloor, floor);
        assertEq(newCeiling, ceiling);
        _backlog(1_000e6 + 1);
        assertEq(_cap(INK_USDC), 100e6 + 1);
        _price(base, PoolDiscoveryValuation.Source.Pool, 200 ether, true);
        assertEq(_cap(INK_USDC), 40e6);
        _price(base, PoolDiscoveryValuation.Source.Pool, 99 ether, true);
        assertEq(_cap(INK_USDC), 0);
    }

    function test_onlyOwnerCanTuneSalePaceWithinSafetyBounds() public {
        _backlog(1_000e6);
        _price(base, PoolDiscoveryValuation.Source.Pool, 10_000 ether, true);
        address operator = d.converter.operator();
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        vm.prank(operator);
        d.converter.setSalePace(15, 300, 10, 1_000);
        vm.startPrank(owner);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSalePace(0, 300, 10, 1_000);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSalePace(30, 20, 10, 1_000);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSalePace(30, 300, 10, 10_001);
        d.converter.setSalePace(1, 300, 10, 10_000);
        d.converter.setSalePace(15, 300, 10, 1_000);
        vm.stopPrank();
        (uint128 size, uint32 interval,,,) = d.converter.limits(INK_USDC);
        assertEq(interval, 15);
        assertEq(size, 50e6);
        _price(base, PoolDiscoveryValuation.Source.Pool, 250 ether, true);
        assertEq(_cap(INK_USDC), 25e6);
        _backlog(20e6);
        assertEq(_cap(INK_USDC), 10e6);
    }

    function test_liveRepricingPreservesOwnerQuarantine() public {
        vm.prank(owner);
        d.converter.setLimits(INK_USDC, 0, 0, 0, 0, 0);
        _price(base * 4, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        vm.deal(address(d.burner), base * 100);
        assertEq(d.converter.maxBuyWei(), base * 20);
        assertEq(_cap(INK_USDC), 0);
        address operator = d.converter.operator();
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        vm.prank(operator);
        d.converter.restoreAutomatic(INK_USDC);
        vm.prank(owner);
        d.converter.restoreAutomatic(INK_USDC);
        assertEq(_cap(INK_USDC), 20e6);
    }

    function _mockRoute(uint256 full, uint256 probe) private returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(INK_POOL_MANAGER, INK_USDC, address(0), 500, 10, address(0));
        vm.mockCall(
            address(d.swapQuoter),
            abi.encodeCall(KraktSwapQuoter.quoteFees, (INK_USDC, address(0), 20e6, paths)),
            abi.encode(full)
        );
        vm.mockCall(
            address(d.swapQuoter),
            abi.encodeCall(KraktSwapQuoter.quoteFees, (INK_USDC, address(0), 2e6, paths)),
            abi.encode(probe)
        );
    }

    function _saleMinimum(uint256 rate, uint256 quotedRate) private returns (uint256) {
        _price(rate, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        KraktSwap.Path[] memory paths = _mockRoute(quotedRate * 20, quotedRate * 2);
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.prank(address(d.ledger));
        return d.converter.planSale(operator, INK_USDC, 20e6, 1, deadline, paths).minimum;
    }

    function test_dollarStableSaleExecutesAtOnceAfterAnEthMoveWithinTheStep() public {
        assertEq(_saleMinimum(base, base), 0);
        uint256[2] memory rates = [base * 96 / 100, base];
        for (uint256 i; i < rates.length; ++i) {
            _skip(20 minutes);
            uint256 rate = rates[i];
            uint256 minimum = _saleMinimum(rate, rate);
            assertGe(minimum, rate * 20 * 9900 / 10_000);
            assertLe(minimum, rate * 20);
            (uint160 price, uint48 updated) = d.converter.feeReference(INK_USDC);
            assertEq(price, (rate << 96) / 1e6);
            assertEq(updated, vm.getBlockTimestamp());
            assertEq(d.converter.feeReferenceWeiPerUsd(INK_USDC), rate);
        }
    }

    /// @dev Pools drift apart by a few percent in a fast market. Fees still sell up to 5% away and wait beyond that.
    function test_automaticLimitsSellUpToFivePercentAwayAndWaitBeyond() public {
        assertEq(_saleMinimum(base, base), 0);
        uint256[2] memory near = [uint256(955), 1_045];
        for (uint256 i; i < near.length; ++i) {
            _skip(30);
            _saleMinimum(base, base);
            _skip(30);
            uint256 rate = base * near[i] / 1_000;
            assertGe(_saleMinimum(base, rate), rate * 20 * 9_800 / 10_000 - 1);
            _skip(30);
            _saleMinimum(base, base);
        }
        uint256[2] memory far = [uint256(945), 1_055];
        address operator = d.converter.operator();
        for (uint256 i; i < far.length; ++i) {
            _skip(30);
            uint256 rate = base * far[i] / 1_000;
            KraktSwap.Path[] memory paths = _mockRoute(rate * 20, rate * 2);
            uint256 deadline = vm.getBlockTimestamp() + 60;
            vm.expectRevert(KraktFeeConverter.PriceOutOfBounds.selector);
            vm.prank(address(d.ledger));
            d.converter.planSale(operator, INK_USDC, 20e6, 1, deadline, paths);
        }
    }

    function test_ethRepricingStillChecksTokenDeviationAndPriceImpact() public {
        assertEq(_saleMinimum(base, base), 0);
        _skip(20 minutes);
        uint256 rate = base * 104 / 100;
        _price(rate, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        // A 2% loss versus the probe exceeds the 100 bps impact limit.
        KraktSwap.Path[] memory paths = _mockRoute(rate * 20 * 98 / 100, rate * 2);
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.expectRevert(KraktFeeConverter.InsufficientLiquidity.selector);
        vm.prank(address(d.ledger));
        d.converter.planSale(operator, INK_USDC, 20e6, 1, deadline, paths);
        assertEq(d.converter.feeReferenceWeiPerUsd(INK_USDC), base);
        // A uniform 2% token move passes the probe but exceeds a 100 bps reference step.
        vm.prank(owner);
        d.converter.setSaleGuard(100, 100);
        assertEq(_saleMinimum(rate, rate * 98 / 100), 0);
    }

    /// @dev The band is one step for each sample, however much time passed since the sample before it.
    function test_thePriceStepIsTheSameWhateverTimePassedAndAPaceChangeKeepsTheClock() public {
        vm.prank(owner);
        d.converter.setSaleGuard(100, 100);
        assertEq(_saleMinimum(base, base), 0);
        (uint160 beforePrice, uint48 sampled) = d.converter.feeReference(INK_USDC);
        vm.prank(owner);
        d.converter.setSalePace(30, 180, 20, 2_000);
        (uint160 afterPrice, uint48 unchanged) = d.converter.feeReference(INK_USDC);
        assertEq(afterPrice, beforePrice);
        assertEq(unchanged, sampled);
        uint256 expected = beforePrice;
        uint256[2] memory waits = [uint256(30), 30 days];
        for (uint256 i; i < waits.length; ++i) {
            _skip(waits[i]);
            // A 250 bps drop is inside the price range and more than two steps away.
            assertEq(_saleMinimum(base, base * 975 / 1_000), 0);
            expected = (expected * 9_900 + 9_999) / 10_000;
            (uint160 stepped,) = d.converter.feeReference(INK_USDC);
            assertEq(stepped, expected);
        }
        _skip(30);
        assertGt(_saleMinimum(base, base * 975 / 1_000), 0, "the reference has caught up");
    }

    function test_onlyOwnerSetsABoundedSaleGuard() public {
        (uint16 impact, uint16 move) = d.converter.saleGuard();
        assertEq(impact, 100);
        assertEq(move, 500);
        address operator = d.converter.operator();
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        vm.prank(operator);
        d.converter.setSaleGuard(200, 500);
        vm.startPrank(owner);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSaleGuard(0, 500);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSaleGuard(1_001, 500);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setSaleGuard(100, 10_000);
        d.converter.setSaleGuard(1, 0);
        d.converter.setSaleGuard(1_000, 9_999);
        vm.expectEmit(address(d.converter));
        emit KraktFeeConverter.SaleGuardSet(250, 500);
        d.converter.setSaleGuard(250, 500);
        vm.stopPrank();
        (,, uint16 live,,) = d.converter.limits(INK_USDC);
        assertEq(live, 250);
    }

    /// @dev Fixed limits with a wide price range, so that only the step between two samples can hold a sale back.
    function _wideLimits(uint256 lowestRate) private {
        uint160 lowest = uint160((lowestRate << 96) / 1e6);
        vm.prank(owner);
        d.converter.setLimits(INK_USDC, 20e6, 30, 100, lowest, type(uint160).max);
    }

    function test_aSmallCoinMoveSellsAtOnceWithTheDefaultStep() public {
        _wideLimits(base / 2);
        assertEq(_saleMinimum(base, base), 0);
        _skip(30);
        uint256 rate = base * 96 / 100;
        assertGe(_saleMinimum(base, rate), rate * 20 * 9900 / 10_000);
    }

    function test_afterALargeCoinDropSalesResumeByThemselves() public {
        _wideLimits(base / 2);
        assertEq(_saleMinimum(base, base), 0);
        uint256 rate = base * 80 / 100;
        uint256 refused;
        uint256 minimum;
        while (minimum == 0) {
            _skip(30);
            minimum = _saleMinimum(base, rate);
            if (minimum == 0) ++refused;
            assertLt(refused, 6);
        }
        assertEq(refused, 4, "four steps of 5% reach a 20% drop");
        assertGe(minimum, rate * 20 * 9900 / 10_000);
        assertLe(minimum, rate * 20);
    }

    function test_withoutAStepLimitAnyMoveInsideThePriceRangeSells() public {
        vm.prank(owner);
        d.converter.setSaleGuard(100, 0);
        _wideLimits(base * 70 / 100);
        assertEq(_saleMinimum(base, base), 0);
        _skip(30);
        uint256 rate = base * 80 / 100;
        assertGe(_saleMinimum(base, rate), rate * 20 * 9900 / 10_000);
        _skip(30);
        KraktSwap.Path[] memory paths = _mockRoute(base * 10, base);
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.expectRevert(KraktFeeConverter.PriceOutOfBounds.selector);
        vm.prank(address(d.ledger));
        d.converter.planSale(operator, INK_USDC, 20e6, 1, deadline, paths);
    }

    function test_fixedLimitsAllowAOneSecondWaitAndUpToTenPercentImpact() public {
        vm.startPrank(owner);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setLimits(INK_USDC, 20e6, 0, 100, 1, type(uint160).max);
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        d.converter.setLimits(INK_USDC, 20e6, 1, 1_001, 1, type(uint160).max);
        d.converter.setLimits(INK_USDC, 20e6, 1, 1_000, 1, type(uint160).max);
        vm.stopPrank();
        (, uint32 interval, uint16 impact,,) = d.converter.limits(INK_USDC);
        assertEq(interval, 1);
        assertEq(impact, 1_000);
    }

    /// @dev Sales are off. The buyback keeps its part of the held ETH.
    function _assertDisabled() private view {
        assertEq(d.converter.maxBuyWei(), base * 10);
        assertEq(_cap(INK_USDC), 0);
    }

    function test_unqualifiedShallowFallbackOrMissingPriceStopsSalesAndNotTheBuyback() public {
        vm.deal(address(d.burner), base * 100);
        _price(base, PoolDiscoveryValuation.Source.Pool, 100 ether, false);
        _assertDisabled();
        _price(base, PoolDiscoveryValuation.Source.Pool, 100 ether - 1, true);
        _assertDisabled();
        _price(base, PoolDiscoveryValuation.Source.Fallback, 100 ether, true);
        _assertDisabled();
        _price(0, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        _assertDisabled();
        _price(base, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        assertEq(_cap(INK_USDC), 20e6);
    }

    function test_theOwnerMovesThePriceRange() public {
        (uint16 deviation, uint16 marketExtra, uint16 kraktExtra) = d.converter.priceRange();
        assertEq(deviation, 500);
        assertEq(marketExtra, 300);
        assertEq(kraktExtra, 700);
        vm.startPrank(owner);
        vm.expectEmit(address(d.converter));
        emit KraktFeeConverter.PriceRangeSet(1_000, 300, 700);
        d.converter.setPriceRange(1_000, 300, 700);
        d.converter.setSaleGuard(100, 0);
        vm.stopPrank();
        uint256 price = (base << 96) / 1e6;
        (,,, uint160 floor, uint160 ceiling) = d.converter.limits(INK_USDC);
        assertEq(floor, price * 90 / 100);
        assertEq(ceiling, price * 110 / 100);
        // 8% away waited before and sells now.
        assertEq(_saleMinimum(base, base), 0);
        _skip(30);
        uint256 rate = base * 92 / 100;
        assertGe(_saleMinimum(base, rate), rate * 20 * 98 / 100 - 1);
        // A tighter range makes the same offer wait.
        vm.prank(owner);
        d.converter.setPriceRange(200, 300, 700);
        _skip(30);
        KraktSwap.Path[] memory paths = _mockRoute(rate * 20, rate * 2);
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.expectRevert(KraktFeeConverter.PriceOutOfBounds.selector);
        vm.prank(address(d.ledger));
        d.converter.planSale(operator, INK_USDC, 20e6, 1, deadline, paths);
    }

    function test_theOwnerMovesTheSlippage() public {
        vm.startPrank(owner);
        d.converter.setSaleGuard(1_000, 0);
        d.converter.setSaleStep(20, 500);
        vm.stopPrank();
        assertEq(_saleMinimum(base, base), 0);
        _skip(30);
        // The price range has the higher floor of the two here, 95% as well.
        assertEq(_saleMinimum(base, base), _ceil(base * 20, 95));
        vm.prank(owner);
        d.converter.setSaleStep(20, 0);
        _skip(30);
        assertEq(_saleMinimum(base, base), base * 20);
    }

    function _ceil(uint256 amount, uint256 percent) private pure returns (uint256) {
        return (amount * percent + 99) / 100;
    }

    function test_theOwnerMovesTheRatePace() public {
        vm.prank(owner);
        d.converter.setRatePace(1_000, 200_000);
        _price(base * 2, PoolDiscoveryValuation.Source.Pool, 100 ether, true);
        _skip(100);
        vm.prank(address(d.burner));
        d.converter.syncRate();
        (uint208 rate,) = d.converter.ethRate();
        assertEq(rate, base + base * 100_000 / 1e6);
        _skip(1 days);
        vm.prank(address(d.burner));
        d.converter.syncRate();
        (uint208 next,) = d.converter.ethRate();
        assertEq(next, uint256(rate) + uint256(rate) * 200_000 / 1e6);
    }

    function test_theDepthFloorComesFromThePriceSource() public {
        _price(base, PoolDiscoveryValuation.Source.Pool, 60 ether, true);
        assertEq(_cap(INK_USDC), 0);
        vm.prank(owner);
        d.valuation.setFeePoolRules(50 ether, 500);
        assertGt(_cap(INK_USDC), 0);
    }

    function test_onlyTheOwnerSetsTheNewLimitsAndOnlyWithinBounds() public {
        address operator = d.converter.operator();
        vm.startPrank(operator);
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        d.converter.setPriceRange(500, 300, 700);
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        d.converter.setSaleStep(20, 200);
        vm.expectRevert(KraktFeeConverter.Unauthorized.selector);
        d.converter.setRatePace(42, 50_000);
        vm.stopPrank();
        vm.startPrank(owner);
        uint16[3][4] memory ranges = [[uint16(0), 300, 700], [uint16(5_001), 0, 0], [uint16(500), 9_500, 0], [uint16(500), 0, 9_500]];
        for (uint256 i; i < ranges.length; ++i) {
            vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
            d.converter.setPriceRange(ranges[i][0], ranges[i][1], ranges[i][2]);
        }
        uint16[2][3] memory steps = [[uint16(0), 200], [uint16(10_001), 200], [uint16(20), 5_001]];
        for (uint256 i; i < steps.length; ++i) {
            vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
            d.converter.setSaleStep(steps[i][0], steps[i][1]);
        }
        uint32[2][4] memory paces = [[uint32(0), 50_000], [uint32(1_000_001), 50_000], [uint32(42), 0], [uint32(42), 500_001]];
        for (uint256 i; i < paces.length; ++i) {
            vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
            d.converter.setRatePace(paces[i][0], paces[i][1]);
        }
        d.converter.setPriceRange(5_000, 4_999, 4_999);
        d.converter.setSaleStep(10_000, 5_000);
        d.converter.setRatePace(1_000_000, 500_000);
        vm.stopPrank();
    }
}
