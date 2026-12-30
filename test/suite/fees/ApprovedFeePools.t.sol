// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolDiscoveryValuation} from "../../../src/launch/PoolDiscoveryValuation.sol";

contract FeeMockToken {
    uint8 public immutable decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }
}

contract FeeMockStateView {
    mapping(bytes32 => uint160) private prices;
    mapping(bytes32 => uint128) private liquidities;

    function set(PoolId id, uint160 price, uint128 liquidity) external {
        prices[PoolId.unwrap(id)] = price;
        liquidities[PoolId.unwrap(id)] = liquidity;
    }

    function getSlot0(PoolId id) external view returns (uint160, int24, uint24, uint24) {
        return (prices[PoolId.unwrap(id)], 0, 0, 0);
    }

    function getLiquidity(PoolId id) external view returns (uint128) {
        return liquidities[PoolId.unwrap(id)];
    }
}

/// @dev A v3-style pool whose slot0 answers with a chosen number of words, and can be switched to revert.
contract FeeMockV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint256 private immutable words;
    uint160 private price;
    uint128 private inRange;
    bool private broken;

    constructor(address token0_, address token1_, uint256 words_) {
        token0 = token0_;
        token1 = token1_;
        words = words_;
    }

    function set(uint160 price_, uint128 liquidity_) external {
        price = price_;
        inRange = liquidity_;
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function liquidity() external view returns (uint128) {
        require(!broken);
        return inRange;
    }

    function slot0() external view {
        require(!broken);
        uint256 first = price;
        uint256 size = words * 32;
        assembly {
            let ptr := mload(0x40)
            calldatacopy(ptr, calldatasize(), size)
            mstore(ptr, first)
            mstore(add(ptr, sub(size, 32)), 1)
            return(ptr, size)
        }
    }
}

/// @dev A factory with no pools, so launch discovery only finds v4 pools.
contract FeeMockFactory {
    function getPool(address, address, uint24) external pure returns (address) {
        return address(0);
    }
}

/// @dev Prices are set through virtual reserves: the price is their ratio, and the depth in USD is the other side's reserve
/// value divided by 200.
contract ApprovedFeePoolsTest is Test {
    address private constant ETH = address(0);
    address private constant WETH = address(0x1000);
    address private constant COIN = address(0x2000);
    address private constant USD = address(0x3000);
    address private constant USD2 = address(0x4000);
    address private constant USD18 = address(0x5000);
    address private constant COIN2 = address(0x6000);
    address private constant COIN3 = address(0x7000);
    address private constant COIN4 = address(0x8000);
    uint256 private constant TOLERANCE = 1e9;

    FeeMockStateView private stateView;
    PoolDiscoveryValuation private valuation;

    function setUp() public {
        _token(WETH, 18);
        _token(COIN, 18);
        _token(USD, 6);
        _token(USD2, 6);
        _token(USD18, 18);
        _token(COIN2, 18);
        _token(COIN3, 18);
        _token(COIN4, 18);
        stateView = new FeeMockStateView();
        valuation = new PoolDiscoveryValuation(address(this), address(stateView), USD);
        valuation.configureV3(address(new FeeMockFactory()), WETH);
    }

    // Unapproved pools

    function test_unapprovedPoolNeverChangesTheFeePrice() public {
        // 100 times the honest price and far deeper, in a tier that launch discovery searches.
        _v4Spaced(COIN, 1e27, USD, 200_000_000_000e6, 3000, 60);
        _checkNone(COIN);
        assertEq(valuation.feeAssets().length, 0);
        _set(COIN, _one(_coin(1, 200)));
        _checkPrice(COIN, 0.5 ether);
        // Now 100 times under it.
        _v4Spaced(COIN, 1e28, USD, 200_000_000e6, 3000, 60);
        _checkPrice(COIN, 0.5 ether);
    }

    // Middle price

    function testFuzz_fivePoolsIgnoreTwoFalsePrices(uint8 first, uint8 second, uint256 m, uint256 n, bool up, bool alsoUp) public {
        _set(COIN, _honest(5));
        _falsify(bound(first, 0, 4), bound(m, 2, 1e6), up);
        _falsify(bound(second, 0, 4), bound(n, 2, 1e6), alsoUp);
        _checkHonestRange();
    }

    function testFuzz_threePoolsIgnoreOneFalsePrice(uint8 which, uint256 m, bool up) public {
        _set(COIN, _honest(3));
        _falsify(bound(which, 0, 2), bound(m, 2, 1e6), up);
        _checkHonestRange();
    }

    function test_evenCountNeedsTheMiddlePricesToAgree() public {
        PoolDiscoveryValuation.FeePool[] memory list = _two(_coin(1, 200), _coin(2, 208));
        _set(COIN, list);
        uint256 average = (0.5 ether + uint256(100 ether) / 208) / 2;
        _checkPrice(COIN, average);
        _coin(2, 212);
        _checkNone(COIN);
        _coin(2, 188);
        _checkNone(COIN);
        _coin(2, 208);
        _checkPrice(COIN, average);
    }

    // Pools left out

    function test_emptyAndShallowPoolsAreLeftOut() public {
        _set(COIN, _honest(3));
        _coin(1, 200);
        // No liquidity at a false price.
        stateView.set(PoolIdLibrary.toId(_key(COIN, USD, 2, 1)), _sqrtPrice(COIN, 1 ether, USD, 200e6), 0);
        // 99 USD of depth at a false price.
        _v4(COIN, 99 ether, USD, 19_800e6, 3);
        _checkPrice(COIN, 0.5 ether);
        (,, uint256 depth,) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(depth, 1000 ether, TOLERANCE);
        // 101 USD of depth counts. The middle depth of an even count is the lower one.
        _v4(COIN, uint256(20_200 ether) * 100 / 208, USD, 20_200e6, 3);
        _checkPrice(COIN, (0.5 ether + uint256(100 ether) / 208) / 2);
        (,, depth,) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(depth, 101 ether, TOLERANCE);
        _v4(COIN, 99 ether, USD, 19_800e6, 1);
        _v4(COIN, 99 ether, USD, 19_800e6, 3);
        _checkNone(COIN);
    }

    function test_revertingV3PoolDoesNotBlockTheOthers() public {
        PoolDiscoveryValuation.FeePool[] memory list = new PoolDiscoveryValuation.FeePool[](2);
        list[0] = _v3(COIN, 100_000 ether, USD, 200_000e6, 7);
        list[1] = _v3(COIN, uint256(200_000 ether) * 100 / 208, USD, 200_000e6, 6);
        _set(COIN, list);
        _checkPrice(COIN, (0.5 ether + uint256(100 ether) / 208) / 2);
        FeeMockV3Pool(list[0].pool).setBroken(true);
        _checkPrice(COIN, uint256(100 ether) / 208);
        FeeMockV3Pool(list[0].pool).setBroken(false);
        FeeMockV3Pool(list[1].pool).setBroken(true);
        _checkPrice(COIN, 0.5 ether);
        FeeMockV3Pool(list[0].pool).setBroken(true);
        _checkNone(COIN);
    }

    // Direction, decimals and native ETH

    function test_priceFollowsTheCurrencyOrder() public {
        // COIN is currency0 against USD, COIN2 is currency1.
        _set(COIN, _one(_v4(COIN, 100_000 ether, USD, 200_000e6, 1)));
        _set(COIN2, _one(_v4(COIN2, 100_000 ether, USD, 200_000e6, 1)));
        _checkPrice(COIN, 0.5 ether);
        _checkPrice(COIN2, 0.5 ether);
        (uint256 amount,,,) = valuation.feePriceInfoDetailed(COIN2, 10 ether);
        assertApproxEqRel(amount, 5 ether, TOLERANCE);
    }

    function test_dollarCoinsKeepTheirDecimals() public {
        valuation.setFeeDollar(USD2, true);
        valuation.setFeeDollar(USD18, true);
        _checkDollar(USD, 3e6);
        _checkDollar(USD2, 3e6);
        _checkDollar(USD18, 3 ether);
        _set(COIN, _one(_v4(COIN, 100_000 ether, USD18, 200_000 ether, 1)));
        _set(COIN2, _one(_v4(COIN2, 100_000 ether, USD18, 200_000 ether, 1)));
        _checkPrice(COIN, 0.5 ether);
        _checkPrice(COIN2, 0.5 ether);
        (,, uint256 depth,) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(depth, 1000 ether, TOLERANCE);
    }

    function test_wrappedEthPoolsCountForNativeEth() public {
        PoolDiscoveryValuation.FeePool[] memory list = _two(_v4(WETH, 100 ether, USD, 200_000e6, 1), _v4(ETH, 100 ether, USD, 200_000e6, 1));
        _set(WETH, list);
        assertEq(valuation.feePools(ETH).length, 2);
        assertEq(valuation.feePools(WETH).length, 0);
        assertEq(valuation.feeAssets().length, 1);
        assertEq(valuation.feeAssets()[0], ETH);
        _checkPrice(ETH, 0.0005 ether);
        _checkPrice(WETH, 0.0005 ether);
    }

    // Priced through other approved assets

    function test_pricedThroughEthWithTheSmallerDepth() public {
        _set(ETH, _one(_v4(WETH, 20 ether, USD, 40_000e6, 1)));
        _set(COIN, _one(_v4(COIN, 1_000_000 ether, ETH, 1000 ether, 1)));
        _checkPrice(COIN, 0.5 ether);
        (,, uint256 depth,) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(depth, 200 ether, TOLERANCE);
        _v4(WETH, 1000 ether, USD, 2_000_000e6, 1);
        _v4(COIN, 30_000 ether, ETH, 30 ether, 1);
        (,, depth,) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(depth, 300 ether, TOLERANCE);
    }

    function test_pricedThroughAnotherCoin() public {
        _set(COIN2, _one(_v4(COIN2, 50_000 ether, USD, 200_000e6, 1)));
        _set(COIN, _one(_v4(COIN, 100_000 ether, COIN2, 50_000 ether, 1)));
        _checkPrice(COIN2, 0.25 ether);
        _checkPrice(COIN, 0.5 ether);
    }

    function test_moreThanThreePoolsDeepGivesNoPrice() public {
        _set(COIN3, _one(_link(COIN3, USD)));
        _set(COIN2, _one(_link(COIN2, COIN3)));
        _set(COIN, _one(_link(COIN, COIN2)));
        _checkPrice(COIN, 0.5 ether);
        _rejects(COIN4, _one(_link(COIN4, COIN)));
        // Moving COIN3 one pool further from the dollar leaves COIN four pools away.
        _set(COIN4, _one(_link(COIN4, USD)));
        _set(COIN3, _one(_link(COIN3, COIN4)));
        _checkPrice(COIN2, 0.5 ether);
        _checkNone(COIN);
    }

    function test_cycleEndsWithoutAPrice() public {
        valuation.setFeeDollar(USD2, true);
        PoolDiscoveryValuation.FeePool memory direct = _link(COIN, USD2);
        PoolDiscoveryValuation.FeePool memory across = _v4(COIN, 100_000 ether, COIN2, 100_000 ether, 1);
        _set(COIN, _one(direct));
        _set(COIN2, _one(across));
        _set(COIN, _two(direct, across));
        _checkPrice(COIN, 0.5 ether);
        _checkPrice(COIN2, 0.5 ether);
        valuation.setFeeDollar(USD2, false);
        _checkNone(COIN);
        _checkNone(COIN2);
    }

    // setFeePools checks

    function test_theOwnerMovesThePoolRules() public {
        assertEq(valuation.feePoolDepthUsd(), 100 ether);
        assertEq(valuation.feePoolSpreadBps(), 500);
        // About 6% apart: no price at 5%, a price at 10%.
        _set(COIN, _two(_coin(1, 200), _coin(2, 208)));
        _coin(2, 212);
        _checkNone(COIN);
        vm.expectEmit(address(valuation));
        emit PoolDiscoveryValuation.FeePoolRulesSet(100 ether, 1_000);
        valuation.setFeePoolRules(100 ether, 1_000);
        _checkPrice(COIN, (0.5 ether + uint256(100 ether) / 212) / 2);
        // 1,000 USD of depth each: too little once 2,000 is asked for.
        valuation.setFeePoolRules(2_000 ether, 1_000);
        _checkNone(COIN);
        // A 200 USD coin with 99 USD of depth counts once 50 is enough.
        _v4(COIN, 99 ether, USD, 19_800e6, 1);
        _v4(COIN, 99 ether, USD, 19_800e6, 2);
        _checkNone(COIN);
        valuation.setFeePoolRules(50 ether, 1_000);
        _checkPrice(COIN, 0.005 ether);
    }

    function test_thePoolRulesAreTheOwnersAndHaveBounds() public {
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        valuation.setFeePoolRules(100 ether, 500);
        vm.expectRevert(PoolDiscoveryValuation.InvalidValuation.selector);
        valuation.setFeePoolRules(1 ether - 1, 500);
        vm.expectRevert(PoolDiscoveryValuation.InvalidValuation.selector);
        valuation.setFeePoolRules(100 ether, 5_001);
        valuation.setFeePoolRules(1 ether, 5_000);
        assertEq(valuation.feePoolDepthUsd(), 1 ether);
        assertEq(valuation.feePoolSpreadBps(), 5_000);
    }

    function test_onlyTheOwnerSetsPools() public {
        PoolDiscoveryValuation.FeePool[] memory list = _one(_coin(1, 200));
        address[2] memory others = [makeAddr("operator"), makeAddr("stranger")];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, others[i]));
            vm.prank(others[i]);
            valuation.setFeePools(COIN, list);
        }
        assertEq(valuation.feePools(COIN).length, 0);
    }

    function test_rejectsBadLists() public {
        PoolDiscoveryValuation.FeePool memory good = _coin(1, 200);
        _rejects(COIN, _honest(9));
        _rejects(COIN, _two(good, good));
        PoolDiscoveryValuation.FeePool memory unsorted = _coin(2, 200);
        (unsorted.key.currency0, unsorted.key.currency1) = (unsorted.key.currency1, unsorted.key.currency0);
        _rejects(COIN, _one(unsorted));
        _rejects(COIN2, _one(good));
        _rejects(ETH, _one(_v4(ETH, 100 ether, WETH, 100 ether, 1)));
        _rejects(COIN, _one(PoolDiscoveryValuation.FeePool(address(0), _key(COIN, USD, 9999, 1))));
        _rejects(USD, _one(good));
        valuation.setFeeDollar(USD2, true);
        _rejects(USD2, _one(_link(USD2, USD)));
        // COIN2 has no pools, so this list gives no price.
        _rejects(COIN, _one(_link(COIN, COIN2)));
        _set(COIN, _honest(8));
        assertEq(valuation.feePools(COIN).length, 8);
    }

    function test_rejectsBadV3Entries() public {
        PoolDiscoveryValuation.FeePool memory item = _v3(COIN, 100_000 ether, USD, 200_000e6, 7);
        item.key.fee = 500;
        _rejects(COIN, _one(item));
        item.key.fee = 0;
        item.key.tickSpacing = 10;
        _rejects(COIN, _one(item));
        item.key.tickSpacing = 0;
        item.key.hooks = IHooks(address(1));
        _rejects(COIN, _one(item));
        item.key.hooks = IHooks(address(0));
        item.key.currency1 = Currency.wrap(USD2);
        _rejects(COIN, _one(item));
        item.key.currency1 = Currency.wrap(USD);
        item.key.currency0 = Currency.wrap(WETH);
        _rejects(ETH, _one(item));
        item.key.currency0 = Currency.wrap(COIN);
        FeeMockV3Pool(item.pool).set(0, 1);
        _rejects(COIN, _one(item));
    }

    function test_replacingAndRemovingKeepTheAssetList() public {
        PoolDiscoveryValuation.FeePool[] memory list = _one(_coin(1, 200));
        vm.expectEmit(true, true, true, true, address(valuation));
        emit PoolDiscoveryValuation.FeePoolsSet(COIN, list);
        valuation.setFeePools(COIN, list);
        _set(COIN, _two(_coin(2, 200), _coin(3, 200)));
        assertEq(valuation.feeAssets().length, 1);
        assertEq(valuation.feePools(COIN).length, 2);
        assertEq(valuation.feePools(COIN)[0].key.fee, 2);
        _set(COIN2, _one(_link(COIN2, USD)));
        _set(ETH, _one(_v4(ETH, 100 ether, USD, 200_000e6, 1)));
        assertEq(valuation.feeAssets().length, 3);

        PoolDiscoveryValuation.FeePool[] memory none = new PoolDiscoveryValuation.FeePool[](0);
        vm.expectEmit(true, true, true, true, address(valuation));
        emit PoolDiscoveryValuation.FeePoolsSet(COIN, none);
        valuation.setFeePools(COIN, none);
        _checkNone(COIN);
        assertEq(valuation.feePools(COIN).length, 0);
        address[] memory assets = valuation.feeAssets();
        assertEq(assets.length, 2);
        assertTrue((assets[0] == COIN2 && assets[1] == ETH) || (assets[0] == ETH && assets[1] == COIN2));
        // Removing an asset that is not listed changes nothing.
        _set(COIN, none);
        assertEq(valuation.feeAssets().length, 2);
        _set(WETH, none);
        assertEq(valuation.feeAssets().length, 1);
        assertEq(valuation.feeAssets()[0], COIN2);
        _set(COIN2, none);
        assertEq(valuation.feeAssets().length, 0);
    }

    // Dollar coins

    function test_onlyTheOwnerSetsDollars() public {
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        valuation.setFeeDollar(USD2, true);
        assertEq(valuation.feeDollars(USD2), 0);
    }

    function test_rejectsBadDollars() public {
        _rejectsDollar(USD, false);
        _rejectsDollar(USD, true);
        _rejectsDollar(ETH, true);
        _rejectsDollar(WETH, true);
        _rejectsDollar(address(0x9999), true);
        _set(COIN, _one(_coin(1, 200)));
        _rejectsDollar(COIN, true);
        assertEq(valuation.feeDollars(USD), 1e6);
        assertEq(valuation.feeDollars(COIN), 0);
    }

    function test_removingADollarStopsItsPrices() public {
        vm.expectEmit(true, true, true, true, address(valuation));
        emit PoolDiscoveryValuation.FeeDollarSet(USD2, true);
        valuation.setFeeDollar(USD2, true);
        _set(COIN, _one(_link(COIN, USD2)));
        _set(COIN2, _one(_link(COIN2, COIN)));
        _checkPrice(COIN2, 0.5 ether);
        vm.expectEmit(true, true, true, true, address(valuation));
        emit PoolDiscoveryValuation.FeeDollarSet(USD2, false);
        valuation.setFeeDollar(USD2, false);
        assertEq(valuation.feeDollars(USD2), 0);
        _checkNone(USD2);
        _checkNone(COIN);
        _checkNone(COIN2);
    }

    // Launch pricing and the depth floor

    function test_approvalsDoNotAffectLaunchPricing() public {
        _v4Spaced(COIN, 100_000 ether, USD, 200_000e6, 3000, 60);
        _checkLaunchPrice();
        _set(COIN, _one(_coin(1, 400)));
        valuation.setFeeDollar(USD2, true);
        _checkPrice(COIN, 0.25 ether);
        _checkLaunchPrice();
    }

    function test_depthFloorOnlyClearsQualified() public {
        _set(COIN, _one(_coin(1, 200)));
        valuation.setMinDepthUsd(5000 ether);
        (uint256 amount, PoolDiscoveryValuation.Source source, uint256 depth, bool qualified) =
            valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(amount, 0.5 ether, TOLERANCE);
        assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.Pool));
        assertApproxEqRel(depth, 1000 ether, TOLERANCE);
        assertFalse(qualified);
        valuation.setMinDepthUsd(500 ether);
        _checkPrice(COIN, 0.5 ether);
    }

    // Helpers

    function _token(address at, uint8 decimals_) private {
        vm.etch(at, address(new FeeMockToken(decimals_)).code);
    }

    function _key(address a, address b, uint24 fee, int24 spacing) private pure returns (PoolKey memory) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, spacing, IHooks(address(0)));
    }

    function _sqrtPrice(address a, uint256 reserveA, address b, uint256 reserveB) private pure returns (uint160) {
        (uint256 r0, uint256 r1) = a < b ? (reserveA, reserveB) : (reserveB, reserveA);
        return uint160(Math.sqrt(FullMath.mulDiv(r1, 1 << 96, r0) << 96));
    }

    function _v4(address a, uint256 reserveA, address b, uint256 reserveB, uint24 fee)
        private
        returns (PoolDiscoveryValuation.FeePool memory)
    {
        return _v4Spaced(a, reserveA, b, reserveB, fee, 1);
    }

    /// @dev Creates or updates a v4 pool with these virtual reserves.
    function _v4Spaced(address a, uint256 reserveA, address b, uint256 reserveB, uint24 fee, int24 spacing)
        private
        returns (PoolDiscoveryValuation.FeePool memory)
    {
        PoolKey memory key = _key(a, b, fee, spacing);
        stateView.set(PoolIdLibrary.toId(key), _sqrtPrice(a, reserveA, b, reserveB), uint128(Math.sqrt(reserveA * reserveB)));
        return PoolDiscoveryValuation.FeePool(address(0), key);
    }

    function _v3(address a, uint256 reserveA, address b, uint256 reserveB, uint256 words)
        private
        returns (PoolDiscoveryValuation.FeePool memory)
    {
        PoolKey memory key = _key(a, b, 0, 0);
        FeeMockV3Pool pool = new FeeMockV3Pool(Currency.unwrap(key.currency0), Currency.unwrap(key.currency1), words);
        pool.set(_sqrtPrice(a, reserveA, b, reserveB), uint128(Math.sqrt(reserveA * reserveB)));
        return PoolDiscoveryValuation.FeePool(address(pool), key);
    }

    /// @dev A COIN pool against USD at a price in cents, with 1000 USD of depth.
    function _coin(uint24 fee, uint256 cents) private returns (PoolDiscoveryValuation.FeePool memory) {
        return _v4(COIN, uint256(200_000 ether) * 100 / cents, USD, 200_000e6, fee);
    }

    /// @dev A deep pool between an 18-decimal coin and either a dollar coin or another coin. Coins are worth 2 USD.
    function _link(address coin, address other) private returns (PoolDiscoveryValuation.FeePool memory) {
        uint256 reserve = other == USD || other == USD2 ? 200_000e6 : 100_000 ether;
        return _v4(coin, 100_000 ether, other, reserve, 1);
    }

    /// @dev COIN pools priced from 1.98 to 2.02 USD, with fees 1 to `count`.
    function _honest(uint256 count) private returns (PoolDiscoveryValuation.FeePool[] memory list) {
        uint256[5] memory cents = [uint256(200), 198, 202, 199, 201];
        list = new PoolDiscoveryValuation.FeePool[](count);
        for (uint256 i; i < count; ++i) {
            list[i] = _coin(uint24(i + 1), cents[i % 5]);
        }
    }

    /// @dev Moves one pool's price `factor` times away from 2 USD, at the same depth.
    function _falsify(uint256 index, uint256 factor, bool up) private {
        uint256 reserve = up ? 100_000 ether / factor : 100_000 ether * factor;
        _v4(COIN, reserve, USD, 200_000e6, uint24(index + 1));
    }

    function _one(PoolDiscoveryValuation.FeePool memory a) private pure returns (PoolDiscoveryValuation.FeePool[] memory list) {
        list = new PoolDiscoveryValuation.FeePool[](1);
        list[0] = a;
    }

    function _two(PoolDiscoveryValuation.FeePool memory a, PoolDiscoveryValuation.FeePool memory b)
        private
        pure
        returns (PoolDiscoveryValuation.FeePool[] memory list)
    {
        list = new PoolDiscoveryValuation.FeePool[](2);
        list[0] = a;
        list[1] = b;
    }

    function _set(address asset, PoolDiscoveryValuation.FeePool[] memory list) private {
        valuation.setFeePools(asset, list);
    }

    function _rejects(address asset, PoolDiscoveryValuation.FeePool[] memory list) private {
        vm.expectRevert(PoolDiscoveryValuation.InvalidFeePool.selector);
        valuation.setFeePools(asset, list);
    }

    function _rejectsDollar(address coin, bool approved) private {
        vm.expectRevert(PoolDiscoveryValuation.InvalidFeePool.selector);
        valuation.setFeeDollar(coin, approved);
    }

    /// @dev One USD of the asset from its pools, qualified.
    function _checkPrice(address asset, uint256 expected) private view {
        (uint256 amount, PoolDiscoveryValuation.Source source,, bool qualified) = valuation.feePriceInfoDetailed(asset, 1 ether);
        assertApproxEqRel(amount, expected, TOLERANCE);
        assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.Pool));
        assertTrue(qualified);
    }

    function _checkDollar(address coin, uint256 expected) private view {
        (uint256 amount, PoolDiscoveryValuation.Source source, uint256 depth, bool qualified) =
            valuation.feePriceInfoDetailed(coin, 3 ether);
        assertEq(amount, expected);
        assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.Stable));
        assertEq(depth, type(uint256).max);
        assertTrue(qualified);
    }

    function _checkNone(address asset) private view {
        (uint256 amount, PoolDiscoveryValuation.Source source, uint256 depth, bool qualified) =
            valuation.feePriceInfoDetailed(asset, 1 ether);
        assertEq(amount, 0);
        assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.None));
        assertEq(depth, 0);
        assertFalse(qualified);
    }

    function _checkHonestRange() private view {
        (uint256 amount,,, bool qualified) = valuation.feePriceInfoDetailed(COIN, 1 ether);
        assertTrue(qualified);
        assertGe(amount, uint256(100 ether) / 202 - 1e6);
        assertLe(amount, uint256(100 ether) / 198 + 1e6);
    }

    function _checkLaunchPrice() private view {
        (uint256 amount, PoolDiscoveryValuation.Source source,, bool qualified) = valuation.priceInfoDetailed(COIN, 1 ether);
        assertApproxEqRel(amount, 0.5 ether, TOLERANCE);
        assertEq(uint256(source), uint256(PoolDiscoveryValuation.Source.Pool));
        assertTrue(qualified);
        assertEq(valuation.amountForUsd(COIN, 1 ether), amount);
    }
}
