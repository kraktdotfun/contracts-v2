// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {KraktFeeConverter} from "../../../src/fees/KraktFeeConverter.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {Coin, Factory, Pair, Weth} from "../market/KraktSwap.t.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev Transfers round down to whole internal shares. Each share represents 1.5 stock units.
contract RoundedStock is ERC20("Stock", "STOCK") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function balanceOf(address who) public view override returns (uint256) {
        return super.balanceOf(who) * 3 / 2;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount * 2 / 3);
    }
}

contract StockVaultFixture is ERC4626 {
    enum Fault {
        None,
        ShortMint,
        ShortPull
    }

    Fault public fault;

    constructor(RoundedStock stock) ERC4626(stock) ERC20("Stock vault", "wSTOCK") {}

    function setFault(Fault next) external {
        fault = next;
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (fault == Fault.ShortMint) --shares;
        if (fault == Fault.ShortPull) assets -= assets / 1e8;
        super._deposit(caller, receiver, assets, shares);
    }
}

/// @dev Real fee vault, converter, quoter and swap router against one local constant-product venue.
contract ProtectedFeeSalesTest is FeeVaultBase {
    uint128 private constant STEP = 1 ether;
    Factory private venue;
    Weth private weth;
    Pair private pair;
    address private operator;
    address private asset;
    address private input;

    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        if (config.wrappedNative == address(0)) config.wrappedNative = address(new Weth());
        weth = Weth(config.wrappedNative);
        venue = new Factory();
        config.swapVenues = new SwapVenue[](1);
        config.swapVenues[0] = SwapVenue(address(venue), KraktSwap.Kind.Pair, POOL_FEE);
    }

    /// @dev Caller has already funded the router with three units of fee income and seeded the pool input.
    function _prepareSale(ERC20 original, ERC20 sold) private {
        asset = address(original);
        input = address(sold);
        operator = d.converter.operator();
        pair = new Pair(input, address(weth));
        venue.set(input, address(weth), address(pair));
        weth.deposit{value: 1_000 ether}();
        weth.transfer(address(pair), 1_000 ether);
        sold.transfer(address(pair), 1_000 ether);
        pair.sync();
        vm.startPrank(address(d.swap));
        original.approve(address(d.ledger), 3 ether);
        assertEq(d.ledger.depositSwapFee(asset, ETH, alice, 3 ether), 3 ether);
        vm.stopPrank();
        vm.prank(owner);
        d.converter.setLimits(asset, STEP, 120, 100, 1, type(uint160).max);
    }

    function _path() private view returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(venue), input, address(weth), 0, 0, ETH);
    }

    function _convert(uint128 amount, uint256 least) private returns (uint256) {
        vm.prank(operator);
        return d.ledger.convertBatch(asset, 0, amount, least, vm.getBlockTimestamp() + 60, _path());
    }

    function _sample(uint256 units, uint256 expected) private {
        assertEq(d.swapQuoter.quoteFees(input, ETH, units, _path()), expected);
        assertEq(_convert(STEP, expected), 0);
        (uint160 referencePrice,) = d.converter.feeReference(asset);
        assertEq(referencePrice, (expected << 96) / STEP, "price per original unit");
        assertEq(d.ledger.currentBatch(asset), 0);
        assertEq(d.ledger.directReserves(asset), 3 ether);
        _skip(121);
    }

    function _checkSale(uint256 debit, uint256 received) private view {
        (uint256 total,, uint256 sold, uint256 proceeds,,,) = d.ledger.batches(asset, 0);
        assertEq(total, 3 ether);
        assertEq(sold, debit);
        assertEq(d.ledger.pendingSale(asset), total - debit);
        assertEq(proceeds, received);
        assertEq(address(d.ledger).balance, received);
        assertEq(d.ledger.currentBatch(asset), 1);
        assertEq(d.ledger.directReserves(asset), total - debit);
        assertEq(ERC20(asset).balanceOf(address(d.ledger)), total - debit);
        assertEq(ERC20(input).allowance(address(d.ledger), address(d.swap)), 0);
        assertEq(d.ledger.batchClaimable(asset, 0, treasury), received * 7 / 10);
        assertEq(d.ledger.batchClaimable(asset, 0, d.ledger.buybackWallet()), received * 3 / 10);
    }

    function test_approvedWrapperSellsOnlyNewSharesAndRetainsRoundedStock() public {
        RoundedStock stock = new RoundedStock();
        StockVaultFixture wrapper = new StockVaultFixture(stock);
        stock.mint(address(d.swap), 3 ether);
        stock.mint(address(this), 1_500 ether);
        stock.approve(address(wrapper), 1_500 ether);
        wrapper.deposit(1_500 ether, address(this));
        stock.mint(address(wrapper), 1_500 ether);
        _prepareSale(stock, wrapper);
        // Neither existing share balance may subsidize a failed deposit.
        wrapper.transfer(address(d.ledger), 17);
        wrapper.transfer(address(d.swap), 11);
        vm.startPrank(owner);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        d.swap.setFeeWrapper(usd, input);
        d.swap.setFeeWrapper(asset, input);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        d.swap.setFeeTax(input, address(venue), address(pair), 100);
        vm.stopPrank();
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        _convert(STEP + 1, 1);

        uint256 shares = wrapper.previewDeposit(STEP);
        assertEq(shares, STEP / 2);
        uint256 expected = pair.getAmountOut(shares, input);
        _sample(shares, expected);
        for (uint256 i = 1; i <= uint256(StockVaultFixture.Fault.ShortPull); ++i) {
            wrapper.setFault(StockVaultFixture.Fault(i));
            vm.expectRevert(KraktFeeVault.InvalidValue.selector);
            _convert(STEP, expected);
            assertEq(stock.balanceOf(address(d.ledger)), 3 ether);
            assertEq(stock.balanceOf(input), 3_000 ether);
            assertEq(wrapper.totalSupply(), 1_500 ether);
            assertEq(stock.allowance(address(d.ledger), input), 0);
            assertEq(d.ledger.currentBatch(asset), 0);
        }
        wrapper.setFault(StockVaultFixture.Fault.None);
        assertEq(_convert(STEP, expected), expected);
        assertEq(stock.balanceOf(input), 3_000 ether + STEP - 1);
        assertEq(stock.allowance(address(d.ledger), input), 0);
        assertEq(wrapper.balanceOf(address(pair)), 1_000 ether + shares);
        assertEq(wrapper.balanceOf(address(d.ledger)), 17);
        assertEq(wrapper.balanceOf(address(d.swap)), 11);
        _checkSale(STEP - 1, expected);
    }

    function test_pinnedTaxPairRejectsSubstitutionAndExcessLossEvenWithDonations() public {
        Coin coin = new Coin("TAX");
        coin.mint(address(d.swap), 3 ether);
        coin.mint(address(this), 1_000 ether);
        _prepareSale(coin, coin);
        vm.startPrank(owner);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        d.swap.setFeeTax(asset, address(venue), address(pair), 501);
        d.swap.setFeeTax(asset, address(venue), address(pair), 200);
        vm.stopPrank();
        uint256 minimum = pair.getAmountOut(0.98 ether, asset);
        _sample(STEP, minimum);

        Pair substitute = new Pair(asset, address(weth));
        venue.set(asset, address(weth), address(substitute));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        _convert(STEP, minimum);
        venue.set(asset, address(weth), address(pair));

        // Unsynced donations cannot hide a 2.01% tax or increase the output of a later successful swap.
        coin.mint(address(pair), 1 ether);
        coin.setTax(201);
        vm.expectRevert(KraktSwap.PartialFill.selector);
        _convert(STEP, minimum);
        assertEq(coin.balanceOf(address(pair)), 1_001 ether);
        assertEq(coin.balanceOf(address(d.ledger)), 3 ether);
        assertEq(coin.allowance(address(d.ledger), address(d.swap)), 0);
        assertEq(d.ledger.currentBatch(asset), 0);
        coin.setTax(100);
        uint256 expected = pair.getAmountOut(0.99 ether, asset);
        assertGt(expected, minimum);
        assertEq(_convert(STEP, minimum), expected);
        assertEq(coin.balanceOf(address(pair)), 1_001.99 ether);
        assertEq(coin.balanceOf(address(0xdead)), 0.01 ether);
        _checkSale(STEP, expected);
    }
}
