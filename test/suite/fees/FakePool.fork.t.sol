// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolDiscoveryValuation} from "../../../src/launch/PoolDiscoveryValuation.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev A stranger's pool with a false ETH price must neither stop fee sales nor let a stolen operator key sell fees into it.
contract FakePoolForkTest is KraktBase {
    function setUp() public override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
    }

    function _path(uint24 fee, int24 spacing) private pure returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(INK_POOL_MANAGER, INK_USDC, address(0), fee, spacing, address(0));
    }

    function _convert(uint128 amount, KraktSwap.Path[] memory paths) private returns (uint256 got) {
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.prank(operator);
        got = d.ledger.convertBatch(INK_USDC, 0, amount, 1, deadline, paths);
    }

    function setUpFees() private {
        deal(INK_USDC, address(d.swap), 1_000e6);
        vm.startPrank(address(d.swap));
        ERC20(INK_USDC).approve(address(d.ledger), 1_000e6);
        d.ledger.depositSwapFee(INK_USDC, INK_USDC, alice, 1_000e6);
        vm.stopPrank();
    }

    /// @dev Open an unused tier with ETH priced 100 times too high and a very narrow position.
    function _openFakePool() private {
        PoolKey memory real = PoolKey(Currency.wrap(address(0)), Currency.wrap(INK_USDC), 3000, 60, IHooks(address(0)));
        PoolKey memory fake = PoolKey(Currency.wrap(address(0)), Currency.wrap(INK_USDC), 100, 10, IHooks(address(0)));
        (uint160 price,,,) = IStateView(INK_STATE_VIEW).getSlot0(PoolIdLibrary.toId(real));
        int24 tick = TickMath.getTickAtSqrtPrice(price * 10);
        int24 lower = tick / 10 * 10;
        if (tick < 0 && tick % 10 != 0) lower -= 10;
        manager.initialize(fake, TickMath.getSqrtPriceAtTick(lower) + 1);
        PoolModifyLiquidityTest lp = new PoolModifyLiquidityTest(manager);
        vm.deal(address(this), 10 ether);
        deal(INK_USDC, address(this), 1e6);
        ERC20(INK_USDC).approve(address(lp), type(uint256).max);
        lp.modifyLiquidity{value: 10 ether}(fake, ModifyLiquidityParams(lower, lower + 10, 3e16, 0), "");
        // The position costs well under 0.1 ETH, yet a search for the deepest pool picks it. Fee pricing does not search.
        assertGt(address(this).balance, 9.9 ether);
        (uint208 stored,) = d.converter.ethRate();
        (uint256 searched,,,) = d.valuation.priceInfoDetailed(address(0), 1 ether);
        assertLt(searched, uint256(stored) / 50);
        (uint256 seen,,, bool qualified) = d.valuation.feePriceInfoDetailed(address(0), 1 ether);
        assertTrue(qualified);
        assertApproxEqRel(seen, stored, 0.02e18);
    }

    function _attack(uint256 tries) private {
        for (uint256 i; i < tries; ++i) {
            (uint128 amount,) = d.converter.suggestedSale(INK_USDC, 0);
            try this.sell(amount, _path(100, 10)) returns (uint256 out) {
                assertEq(out, 0);
            } catch {}
            _skip(30);
        }
        assertEq(d.ledger.pendingSale(INK_USDC), 1_000e6);
    }

    function test_fakePoolCannotBuyFeesAfterAnHonestSample() public {
        setUpFees();
        assertEq(_convert(20e6, _path(3000, 60)), 0);
        _skip(121);
        (uint208 before,) = d.converter.ethRate();
        _openFakePool();
        _attack(20);
        (uint208 later,) = d.converter.ethRate();
        assertGt(later, uint256(before) * 95 / 100);
    }

    function test_fakePoolCannotSeedTheFirstSampleAfterAQuietMonth() public {
        setUpFees();
        _skip(30 days);
        _openFakePool();
        _attack(20);
        (uint160 price,) = d.converter.feeReference(INK_USDC);
        assertEq(price, 0);
    }

    /// @dev Thirty hours of tries with a stolen key. Before the approved pools this sold every dollar for almost nothing.
    function test_aStolenKeyCannotWalkThePriceDownWithAFakePool() public {
        setUpFees();
        _openFakePool();
        for (uint256 i; i < 360; ++i) {
            _skip(5 minutes);
            (uint128 amount,) = d.converter.suggestedSale(INK_USDC, 0);
            assertGt(amount, 0, "the honest price is gone");
            try this.sell(amount, _path(100, 10)) returns (uint256 out) {
                assertEq(out, 0);
            } catch {}
        }
        assertEq(d.ledger.pendingSale(INK_USDC), 1_000e6);
    }

    function test_honestSalesGoOnNextToAFakePool() public {
        setUpFees();
        _openFakePool();
        (uint208 before,) = d.converter.ethRate();
        assertEq(_convert(20e6, _path(3000, 60)), 0);
        for (uint256 i; i < 40 && d.ledger.pendingSale(INK_USDC) != 0; ++i) {
            _skip(30);
            (uint128 amount,) = d.converter.suggestedSale(INK_USDC, 0);
            uint256 got = _convert(amount, _path(3000, 60));
            assertGt(got, uint256(amount) * before / 1e6 * 97 / 100);
        }
        assertEq(d.ledger.pendingSale(INK_USDC), 0);
    }

    /// @dev Push the approved hookless pool far away. The other approved pools outvote it.
    function test_pushingOneRealPoolDoesNotMoveThePrice() public {
        (uint256 before,,,) = d.valuation.feePriceInfoDetailed(address(0), 1 ether);
        PoolKey memory real = PoolKey(Currency.wrap(address(0)), Currency.wrap(INK_USDC), 3000, 60, IHooks(address(0)));
        PoolSwapTest swapper = new PoolSwapTest(manager);
        vm.deal(address(this), 100_000 ether);
        (uint160 start,,,) = IStateView(INK_STATE_VIEW).getSlot0(PoolIdLibrary.toId(real));
        swapper.swap{value: 100_000 ether}(real, SwapParams(true, -100_000 ether, start / 2), PoolSwapTest.TestSettings(false, false), "");
        (uint160 pushed,,,) = IStateView(INK_STATE_VIEW).getSlot0(PoolIdLibrary.toId(real));
        assertLt(pushed, uint256(start) * 6 / 10);
        (uint256 later,,, bool qualified) = d.valuation.feePriceInfoDetailed(address(0), 1 ether);
        assertTrue(qualified);
        assertApproxEqRel(later, before, 0.01e18);
    }

    /// @dev Every reviewed list gives a price on the live chain, close to the price a search finds for the same asset.
    function test_theReviewedPoolsPriceEveryAsset() public view {
        (address[] memory assets, PoolDiscoveryValuation.FeePool[][] memory pools) = _inkFeePools();
        assertEq(d.valuation.feeAssets(), assets);
        for (uint256 i; i < assets.length; ++i) {
            assertEq(abi.encode(d.valuation.feePools(assets[i])), abi.encode(pools[i]));
            (uint256 amount, PoolDiscoveryValuation.Source source, uint256 depth, bool qualified) =
                d.valuation.feePriceInfoDetailed(assets[i], 1 ether);
            assertGt(amount, 0);
            assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.Pool));
            assertTrue(qualified);
            assertGe(depth, 100 ether);
            // Dollars per whole coin, in cents.
            uint256 unit = 10 ** (assets[i] == address(0) ? 18 : ERC20(assets[i]).decimals());
            console2.log(assets[i] == address(0) ? "ETH" : ERC20(assets[i]).symbol(), unit * 100 / amount, depth / 1 ether);
        }
        address[2][6] memory stocks = _inkFeeWrappers();
        for (uint256 i; i < 6; ++i) {
            (uint128 cap,,,,) = d.converter.limits(stocks[i][0]);
            assertGt(cap, 0, "a stock coin cannot be sold");
            (cap,,,,) = d.converter.limits(stocks[i][1]);
            assertGt(cap, 0, "a wrapped stock cannot be sold");
        }
        (uint128 btc,,,,) = d.converter.limits(INK_KBTC);
        assertGt(btc, 0);
    }

    // These pools have active liquidity together on Ink at block 65_096_324.
    function _stockRoute() private pure returns (KraktSwap.Path[] memory paths) {
        address[2][6] memory stocks = _inkFeeWrappers();
        address[3] memory dollars = _inkFeeBridges();
        address[5] memory coins = [stocks[2][1], stocks[4][1], dollars[1], INK_USDC, INK_WETH];
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](4);
        for (uint256 i; i < 4; ++i) {
            paths[0].hops[i] = KraktSwap.Hop(INK_POOL_MANAGER, coins[i], coins[i + 1], 0x800000, 1, INK_DYNAMIC_FEE_HOOK);
        }
    }

    function test_wrappedNvdaFeesSellThroughSpyAndBothDollarsForNativeEth() public {
        KraktSwap.Path[] memory paths = _stockRoute();
        address nvda = paths[0].hops[0].from;
        (uint128 cap, uint32 interval,,,) = d.converter.limits(nvda);
        assertGt(cap, 0);
        vm.prank(owner);
        d.ledger.setShares(5_000, 1_000, 1_000, 3_000);
        deal(nvda, address(this), cap);
        ERC20(nvda).approve(address(d.ledger), cap);
        assertEq(d.ledger.depositFee(nvda, cap), cap);
        address operator = d.converter.operator();
        uint256 deadline = vm.getBlockTimestamp() + 300;
        vm.prank(operator);
        assertEq(d.ledger.convertBatch(nvda, 0, cap, 1, deadline, paths), 0);
        _skip(interval);
        uint256 before = address(d.ledger).balance;
        vm.prank(operator);
        uint256 received = d.ledger.convertBatch(nvda, 0, cap, 1, deadline, paths);
        assertGt(received, 0);
        assertEq(address(d.ledger).balance - before, received);
        assertEq(d.ledger.pendingSale(nvda), 0);
        assertEq(d.ledger.batchClaimable(nvda, 0, address(d.burner)), received * (uint256(cap) * 3 / 10) / cap);
    }

    function test_fourPoolSaleRequiresRegisteredWrappersAndAnEnabledBridge() public {
        KraktSwap.Path[] memory paths = _stockRoute();
        address nvda = paths[0].hops[0].from;
        address spy = paths[0].hops[0].to;
        assertEq(d.swap.validateFeePaths(nvda, address(0), 100, paths), 100);
        paths[0].hops[0].from = INK_KBTC;
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        d.swap.validateFeePaths(INK_KBTC, address(0), 100, paths);
        paths[0].hops[0].from = nvda;
        vm.prank(owner);
        d.swap.setFeeBridge(spy, false);
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        d.swap.validateFeePaths(nvda, address(0), 100, paths);
    }

    function sell(uint128 amount, KraktSwap.Path[] memory paths) external returns (uint256) {
        return _convert(amount, paths);
    }
}
