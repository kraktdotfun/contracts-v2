// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {KraktBurner, buybackPriceLimit} from "../../../src/fees/KraktBurner.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {PoolDiscoveryValuation} from "../../../src/launch/PoolDiscoveryValuation.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev Simulates a reviewed external lock source. Its capacity can never exceed actual in-range liquidity.
contract BuybackSourceFixture {
    IPoolManager public immutable poolManager;
    PoolKey private _pool;

    constructor(IPoolManager manager, PoolKey memory key) {
        poolManager = manager;
        _pool = key;
    }

    function poolKey(address) external view returns (PoolKey memory) {
        return _pool;
    }

    function lockedLiquidityAt(address, uint160) external pure returns (uint128) {
        return type(uint128).max;
    }
}

/// @dev V1 fee collection and contract-funded KRAKT purchases on a fork of Ink. Skipped without INK_RPC.
contract RealKraktForkTest is FeeVaultBase {
    using StateLibrary for IPoolManager;

    address internal constant KRAKT = 0xeBAdB0eC09651afc67dB9038393fC7d3FCbA9668;
    KraktRouter internal constant FIRST_ROUTER = KraktRouter(payable(0xB68A4ba9c58656E7d442309eb24aE471Cb4607f7));
    KraktFeeVault internal constant FIRST_VAULT = KraktFeeVault(payable(0x95f8227c06157cC136B573f3827e6b340EE1dD77));

    function setUp() public override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
        for (uint256 i; i < 3; ++i) {
            address who = [alice, bob, carol][i];
            // Plain accounts, whatever the names are used for on Ink.
            vm.etch(who, "");
        }
    }

    function _buyReal(address who, uint256 amount) internal returns (uint256 bought) {
        uint256 before = ERC20(KRAKT).balanceOf(who);
        vm.prank(who);
        FIRST_ROUTER.buyExactInput{value: amount}(KRAKT, amount, 1, who, block.timestamp, address(0));
        bought = ERC20(KRAKT).balanceOf(who) - before;
    }

    function test_v1FeesRemainInTheirOwnVault() public {
        address wallet = FIRST_VAULT.treasury();
        uint256 before = FIRST_VAULT.quoteOwed(ETH, wallet);
        uint256 current = _platformOwed(ETH);
        _buyReal(alice, 0.2 ether);
        uint256 first = FIRST_VAULT.quoteOwed(ETH, wallet);
        assertGt(first, before);
        assertEq(_platformOwed(ETH), current);
        address token = _launchPlain("NEW");
        _buy(token, alice, 10 ether);
        assertEq(_platformOwed(ETH) - current, 0.1 ether);
        assertEq(FIRST_VAULT.quoteOwed(ETH, wallet), first);
    }

    function test_switchBuybackPoolAndBackWithoutChangingV1CollectionOrTheClock() public {
        KraktBurner burner = d.burner;
        uint48 next = burner.nextBuyAt();
        address v1 = burner.v1Market();
        address original = burner.adapter();
        BuybackSourceFixture wrong = new BuybackSourceFixture(manager, usdKey);
        vm.expectRevert(KraktBurner.Unauthorized.selector);
        vm.prank(alice);
        burner.setBuybackRoute(address(0), address(wrong));
        vm.expectRevert(KraktBurner.InvalidValue.selector);
        vm.prank(owner);
        burner.setBuybackRoute(address(0), address(wrong));
        PoolKey memory other = PoolKey(Currency.wrap(ETH), Currency.wrap(KRAKT), 2_700, 60, IHooks(address(0)));
        manager.initialize(other, uint160(1 << 96));
        BuybackSourceFixture source = new BuybackSourceFixture(manager, other);
        vm.expectRevert(KraktBurner.InsufficientLiquidity.selector);
        vm.prank(owner);
        burner.setBuybackRoute(address(0), address(source));
        PoolModifyLiquidityTest lp = new PoolModifyLiquidityTest(manager);
        _buyReal(alice, 0.1 ether);
        vm.startPrank(alice);
        ERC20(KRAKT).approve(address(lp), type(uint256).max);
        lp.modifyLiquidity{value: 0.01 ether}(other, ModifyLiquidityParams(-887_220, 887_220, 0.01 ether, 0), "");
        vm.stopPrank();
        vm.prank(owner);
        burner.setBuybackRoute(address(0), address(source));
        assertEq(burner.nextBuyAt(), next);
        assertEq(burner.adapter(), original);
        assertEq(burner.v1Market(), v1);
        vm.deal(address(burner), 1 ether);
        uint128 amount = uint128(burner.suggestedBuy() / 2);
        assertGt(amount, 0);
        assertLt(amount, 0.001 ether);
        uint256 supply = ERC20(KRAKT).totalSupply();
        address operator = d.converter.operator();
        vm.prank(operator);
        uint256 burned = burner.buyAndBurn(amount, 1, block.timestamp + 60);
        assertGt(burned, 0);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burned);
        vm.prank(owner);
        burner.setBuybackRoute(v1, original);
        assertEq(burner.nextBuyAt(), block.timestamp + 30);
        assertEq(burner.buybackAdapter(), original);
    }

    /// @dev Anyone may fund the burner. Only the operator can trigger its protected V1 purchase.
    function test_fixedBurnerBuysAndBurnsTheRealCoinWithoutTouchingTreasury() public {
        address token = _launchPlain("NEW");
        _buy(token, alice, 100 ether);
        uint256 part = _treasuryOwed(ETH);
        uint256 buyback = _buybackOwed(ETH);
        assertEq(part, 0.7 ether);
        assertEq(buyback, 0.3 ether);
        address burner = address(d.burner);
        assertEq(d.ledger.buybackWallet(), burner);
        assertEq(d.burner.krakt(), KRAKT);
        uint256 before = burner.balance;
        vm.prank(bob);
        assertEq(d.ledger.payBuyback(ETH), buyback);
        assertEq(burner.balance - before, buyback);

        uint256 limit = d.burner.largestBuy();
        uint256 fundedCap = d.converter.maxBuyWei();
        if (limit > fundedCap) limit = fundedCap;
        assertEq(d.burner.suggestedBuy(), limit);
        uint128 amount = uint128(limit < 0.001 ether ? limit : 0.001 ether);
        assertGt(amount, 0);
        uint256 deadline = block.timestamp + 60;
        address operator = d.converter.operator();
        vm.prank(bob);
        vm.expectRevert(KraktBurner.Unauthorized.selector);
        d.burner.buyAndBurn(amount, 1, deadline);

        uint256 supply = ERC20(KRAKT).totalSupply();
        uint256 held = ERC20(KRAKT).balanceOf(burner);
        vm.prank(operator);
        uint256 burned = d.burner.buyAndBurn(amount, 1, deadline);
        assertGt(burned, 0);
        assertEq(d.burner.steppedAt(), block.timestamp);
        assertEq(d.burner.nextBuyAt(), block.timestamp + 30);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burned);
        assertEq(ERC20(KRAKT).balanceOf(burner), held);
        assertGe(burner.balance, before + buyback - amount, "a V1 holder payment may add ETH");
        vm.prank(operator);
        vm.expectRevert(KraktBurner.TooSoon.selector);
        d.burner.buyAndBurn(amount, 1, deadline);
        assertEq(_treasuryOwed(ETH), part);
        assertEq(_buybackOwed(ETH), 0);
    }

    /// @dev The square root price of KRAKT's pool. It falls when KRAKT gets dearer in ETH.
    function _sqrtPrice() private view returns (uint160 price) {
        PoolKey memory key = KraktLiquidity(d.burner.adapter()).poolKey(KRAKT);
        (price,,,) = d.burner.poolManager().getSlot0(PoolIdLibrary.toId(key));
    }

    /// @dev The price of KRAKT now over its price at `start`, times 1e18.
    function _rise(uint160 start) private view returns (uint256) {
        uint256 ratio = Math.mulDiv(start, 1e18, _sqrtPrice());
        return ratio * ratio / 1e18;
    }

    /// @dev The largest buy the burner offers now, made by the operator.
    function _buyback() private returns (uint256 burned) {
        uint256 amount = d.burner.suggestedBuy();
        assertGt(amount, 0);
        uint160 limit = buybackPriceLimit(_sqrtPrice(), d.burner.maxImpactBps());
        address operator = d.converter.operator();
        uint256 supply = ERC20(KRAKT).totalSupply();
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.prank(operator);
        burned = d.burner.buyAndBurn(uint128(amount), 1, deadline);
        assertGt(burned, 0);
        assertGe(_sqrtPrice(), limit);
        assertEq(ERC20(KRAKT).totalSupply(), supply - burned);
    }

    function test_aLargerImpactAllowsALargerBuy() public {
        uint256 usual = d.burner.largestBuy();
        assertGt(usual, 0);
        vm.prank(owner);
        d.burner.setMaxImpact(2_000);
        assertGt(d.burner.largestBuy(), usual);
        vm.prank(owner);
        d.burner.setMaxImpact(200);
        assertEq(d.burner.largestBuy(), usual);
    }

    function test_largestBuyAtBothImpactExtremesRespectsTheSpotLimit() public {
        vm.deal(address(d.burner), 1_000 ether);
        vm.prank(owner);
        d.burner.setMaxImpact(1);
        uint160 start = _sqrtPrice();
        _buyback();
        assertLe(_rise(start), 1.0001e18);
        _skip(30);
        vm.prank(owner);
        d.burner.setMaxImpact(2_000);
        start = _sqrtPrice();
        _buyback();
        assertLe(_rise(start), 1.2e18);
    }

    function test_theBuybackStillBuysRightAfterALargePriceRise() public {
        vm.deal(address(d.burner), 10 ether);
        uint160 start = _sqrtPrice();
        // Buys sized for a 20% move, until the price is more than 15% up.
        vm.prank(owner);
        d.burner.setMaxImpact(2_000);
        for (uint256 i; i < 10 && _rise(start) <= 1.15e18; ++i) {
            _buyReal(alice, d.burner.largestBuy());
        }
        vm.prank(owner);
        d.burner.setMaxImpact(200);
        assertGt(_rise(start), 1.15e18);
        _buyback();
    }

    function test_buysRepeatEveryThirtySecondsAndEachRaisesThePriceByAtMostTwoPercent() public {
        vm.deal(address(d.burner), 1_000 ether);
        for (uint256 i; i < 3; ++i) {
            uint160 start = _sqrtPrice();
            _buyback();
            assertGt(_rise(start), 1e18);
            assertLe(_rise(start), 1.02e18);
            uint128 amount = uint128(d.burner.suggestedBuy());
            address operator = d.converter.operator();
            _skip(29);
            uint256 deadline = vm.getBlockTimestamp() + 60;
            vm.expectRevert(KraktBurner.TooSoon.selector);
            vm.prank(operator);
            d.burner.buyAndBurn(amount, 1, deadline);
            _skip(1);
        }
    }

    function test_anUnusableDollarRateStopsSalesAndNotTheBuyback() public {
        vm.mockCall(
            address(d.valuation),
            abi.encodeCall(PoolDiscoveryValuation.feePriceInfoDetailed, (address(0), 1 ether)),
            abi.encode(uint256(0), PoolDiscoveryValuation.Source.Pool, uint256(100 ether), true)
        );
        vm.deal(address(d.burner), 10 ether);
        assertEq(d.converter.maxBuyWei(), 1 ether, "10% of the ETH held");
        (uint128 sale,,,,) = d.converter.limits(INK_USDC);
        assertEq(sale, 0);
        _buyback();
    }

    /// @dev Buying ahead of the burner and selling after it costs the pool fee twice, more than one buy moves the price.
    function test_tradingAroundTheLargestBuybackLosesEth() public {
        vm.deal(address(d.burner), 1_000 ether);
        uint256 before = alice.balance;
        uint256 bought = _buyReal(alice, d.burner.largestBuy());
        _buyback();
        vm.prank(alice);
        ERC20(KRAKT).approve(address(FIRST_ROUTER), bought);
        vm.prank(alice);
        FIRST_ROUTER.sellExactInput(KRAKT, bought, 1, alice, block.timestamp);
        assertLt(alice.balance, before);
    }
}
