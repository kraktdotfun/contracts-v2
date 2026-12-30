// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, stdError} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHookFee} from "../../../src/core/KraktMarket.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwapQuoter} from "../../../src/lens/KraktSwapQuoter.sol";
import {ISignedTransfer, KraktSwap} from "../../../src/market/KraktSwap.sol";

contract Coin is ERC20 {
    uint256 public tax;
    address public target;
    bytes public data;
    bool public called;
    bool public succeeded;
    bytes4 public reason;

    constructor(string memory name_) ERC20(name_, name_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @dev Takes a part of each transfer, in basis points.
    function setTax(uint256 bps) external {
        tax = bps;
    }

    /// @dev Makes one call during the next transfer.
    function setCall(address target_, bytes calldata data_) external {
        (target, data) = (target_, data_);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (target != address(0) && !called) {
            called = true;
            bytes memory answer;
            (succeeded, answer) = target.call(data);
            if (answer.length >= 4) reason = bytes4(answer);
        }
        if (tax != 0 && from != address(0) && to != address(0)) {
            super._update(from, address(0xdead), amount * tax / 10_000);
            amount -= amount * tax / 10_000;
        }
        super._update(from, to, amount);
    }
}

contract Weth is ERC20("Wrapped", "WETH") {
    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    /// @dev Like the real one, sends little gas.
    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        payable(msg.sender).transfer(amount);
    }
}

contract HookFee {
    uint16 public platformFeeBps = 100;

    function set(uint16 bps) external {
        platformFeeBps = bps;
    }
}

/// @dev A Uniswap v2 pair with a fee of 0.3%, or a pair that prices a sale itself.
contract Pair {
    address public token0;
    address public token1;
    uint256 internal reserve0;
    uint256 internal reserve1;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function sync() public {
        reserve0 = ERC20(token0).balanceOf(address(this));
        reserve1 = ERC20(token1).balanceOf(address(this));
    }

    function getReserves() external view returns (uint256, uint256, uint256) {
        return (reserve0, reserve1, block.timestamp);
    }

    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256) {
        (uint256 a, uint256 b) = tokenIn == token0 ? (reserve0, reserve1) : (reserve1, reserve0);
        return amountIn * 997 * b / (a * 1_000 + amountIn * 997);
    }

    function swap(uint256 out0, uint256 out1, address to, bytes calldata) external {
        if (out0 != 0) ERC20(token0).transfer(to, out0);
        if (out1 != 0) ERC20(token1).transfer(to, out1);
        uint256 now0 = ERC20(token0).balanceOf(address(this));
        uint256 now1 = ERC20(token1).balanceOf(address(this));
        uint256 in0 = now0 + out0 - reserve0;
        uint256 in1 = now1 + out1 - reserve1;
        require((now0 * 1_000 - in0 * 3) * (now1 * 1_000 - in1 * 3) >= reserve0 * reserve1 * 1e6, "K");
        sync();
    }
}

interface IV3Payer {
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external;
    function otherNameSwapCallback(int256 amount0, int256 amount1, bytes calldata data) external;
}

/// @dev Trades one for one and asks to be paid like a Uniswap v3 pool. Can misbehave.
contract V3Pool {
    address public token0;
    address public token1;
    /// @dev Part of the sale it takes, in percent.
    uint256 public part = 100;
    bool public twice;
    bool public otherName;

    function setOtherName() external {
        otherName = true;
    }

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function set(uint256 part_, bool twice_) external {
        (part, twice) = (part_, twice_);
    }

    function swap(address to, bool zeroForOne, int256 amount, uint160, bytes calldata data) external returns (int256 a, int256 b) {
        int256 paid = amount * int256(part) / 100;
        ERC20(zeroForOne ? token1 : token0).transfer(to, uint256(paid));
        (a, b) = zeroForOne ? (paid, -paid) : (-paid, paid);
        if (otherName) IV3Payer(msg.sender).otherNameSwapCallback(a, b, data);
        else IV3Payer(msg.sender).uniswapV3SwapCallback(a, b, data);
        if (twice) IV3Payer(msg.sender).uniswapV3SwapCallback(a, b, data);
    }
}

contract Factory {
    mapping(bytes32 => address) internal pools;

    function set(address a, address b, address pool) external {
        pools[_id(a, b)] = pool;
    }

    function getPair(address a, address b) external view returns (address) {
        return pools[_id(a, b)];
    }

    function getPool(address a, address b, uint24) external view returns (address) {
        return pools[_id(a, b)];
    }

    function getPool(address a, address b, int24) external view returns (address) {
        return pools[_id(a, b)];
    }

    function getPool(address a, address b, bool) external view returns (address) {
        return pools[_id(a, b)];
    }

    function getPool(address a, address b) external view returns (address) {
        return pools[_id(a, b)];
    }

    function _id(address a, address b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }
}

/// @dev Stands in for Permit2: a signature is the hash of what the owner allowed.
contract SignedTransfers {
    mapping(bytes32 => bool) public used;

    function permitTransferFrom(
        ISignedTransfer.PermitTransferFrom calldata permit,
        ISignedTransfer.SignatureTransferDetails calldata details,
        address owner,
        bytes calldata signature
    ) external {
        bytes32 hash = keccak256(abi.encode(permit, msg.sender, owner));
        require(!used[hash] && abi.decode(signature, (bytes32)) == hash && block.timestamp <= permit.deadline, "signature");
        require(details.requestedAmount <= permit.permitted.amount, "amount");
        used[hash] = true;
        ERC20(permit.permitted.token).transferFrom(owner, details.to, details.requestedAmount);
    }
}

/// @dev Tries to trade again while it is being paid.
contract Greedy {
    KraktSwap internal immutable router;
    bytes internal again;
    bytes4 public reason;

    constructor(KraktSwap router_) {
        router = router_;
    }

    function go(KraktSwap.Order calldata order, KraktSwap.Path[] calldata paths) external {
        again = abi.encodeCall(KraktSwap.swap, (order, paths));
        ERC20(order.from).approve(address(router), type(uint256).max);
        router.swap(order, paths);
    }

    receive() external payable {
        (, bytes memory answer) = address(router).call(again);
        reason = bytes4(answer);
    }
}

contract KraktSwapTest is Test {
    address internal constant ETH = address(0);

    KraktSwap internal router;
    KraktSwapQuoter internal quoter;
    HookFee internal hook;
    Weth internal weth;
    SignedTransfers internal signed;
    PoolManager internal manager;
    Factory internal pairs;
    Factory internal priced;
    Factory internal v3;
    V3Pool internal v3Pool;
    Coin internal usd;
    Coin internal coin;
    Coin internal meme;

    address internal owner = makeAddr("owner");
    address internal feeTo = makeAddr("fee to");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal kraktHook = address(0x1000);

    function setUp() public {
        (hook, weth, signed, manager) = (new HookFee(), new Weth(), new SignedTransfers(), new PoolManager(address(this)));
        (pairs, priced, v3) = (new Factory(), new Factory(), new Factory());
        router = new KraktSwap(
            owner, IHookFee(address(hook)), feeTo, address(weth), ISignedTransfer(address(signed)), KraktFeeVault(payable(address(0)))
        );
        quoter = new KraktSwapQuoter(router);
        vm.startPrank(owner);
        router.setVenue(address(manager), KraktSwap.Kind.V4, 0);
        router.setVenue(address(pairs), KraktSwap.Kind.Pair, 3_000);
        router.setVenue(address(priced), KraktSwap.Kind.PricedPair, 0);
        router.setVenue(address(v3), KraktSwap.Kind.V3ByFee, 0);
        vm.stopPrank();
        (usd, coin, meme) = (new Coin("USD"), new Coin("COIN"), new Coin("MEME"));

        vm.deal(address(this), 1_000_000 ether);
        weth.deposit{value: 10_000 ether}();
        address[3] memory all = [address(usd), address(coin), address(meme)];
        for (uint256 i; i < all.length; ++i) {
            Coin(all[i]).mint(address(this), 1e27);
        }
        _pair(pairs, address(weth), address(coin), 1_000 ether, 1_000_000 ether);
        _pair(priced, address(usd), address(coin), 1_000_000 ether, 1_000_000 ether);
        v3Pool = new V3Pool(address(usd), address(weth));
        v3.set(address(usd), address(weth), address(v3Pool));
        usd.transfer(address(v3Pool), 100_000 ether);
        weth.transfer(address(v3Pool), 1_000 ether);

        PoolModifyLiquidityTest adder = new PoolModifyLiquidityTest(manager);
        usd.approve(address(adder), type(uint256).max);
        PoolKey memory key = _key(address(usd));
        manager.initialize(key, 1 << 96);
        adder.modifyLiquidity{value: 100_000 ether}(key, ModifyLiquidityParams(-887_220, 887_220, 90_000 ether, 0), "");

        vm.deal(alice, 1_000 ether);
        usd.mint(alice, 10_000 ether);
        coin.mint(alice, 10_000 ether);
        vm.startPrank(alice);
        usd.approve(address(router), type(uint256).max);
        coin.approve(address(router), type(uint256).max);
        meme.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    receive() external payable {}

    // ---------------------------------------------------------------- helpers

    function _key(address token) internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(ETH), Currency.wrap(token), 3_000, 60, IHooks(address(0)));
    }

    function _pair(Factory factory, address a, address b, uint256 amountA, uint256 amountB) internal returns (Pair pair) {
        pair = new Pair(a, b);
        factory.set(a, b, address(pair));
        ERC20(a).transfer(address(pair), amountA);
        ERC20(b).transfer(address(pair), amountB);
        pair.sync();
    }

    function _hop(address venue, address from, address to) internal pure returns (KraktSwap.Hop memory) {
        return KraktSwap.Hop(venue, from, to, 3_000, 60, address(0));
    }

    function _path(KraktSwap.Hop memory a) internal pure returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = a;
    }

    function _path(KraktSwap.Hop memory a, KraktSwap.Hop memory b) internal pure returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](2);
        (paths[0].hops[0], paths[0].hops[1]) = (a, b);
    }

    function _order(address from, address to, uint256 amount, bool feeOnInput) internal view returns (KraktSwap.Order memory) {
        return KraktSwap.Order(from, to, amount, 1, feeOnInput, block.timestamp);
    }

    function _held(address asset, address who) internal view returns (uint256) {
        return asset == ETH ? who.balance : ERC20(asset).balanceOf(who);
    }

    /// @dev Trades as alice, and checks that the quote was right, that she gets it all and that nothing stays behind.
    function _swap(KraktSwap.Order memory order, KraktSwap.Path[] memory paths) internal returns (uint256 out, uint256 fee) {
        uint256 state = vm.snapshotState();
        (uint256 quoted, uint256 quotedFee) = quoter.quote(order.from, order.to, order.amountIn, order.feeOnInput, paths);
        vm.revertToState(state);
        address feeAsset = order.feeOnInput ? order.from : order.to;
        (uint256 gave, uint256 got, uint256 fees) = (_held(order.from, alice), _held(order.to, alice), _held(feeAsset, feeTo));
        vm.prank(alice);
        out = router.swap{value: order.from == ETH ? order.amountIn : 0}(order, paths);
        fee = _held(feeAsset, feeTo) - fees;
        assertEq(gave - _held(order.from, alice), order.amountIn, "taken");
        assertEq(_held(order.to, alice) - got, out, "received");
        assertEq(out, quoted, "quote");
        assertEq(fee, quotedFee, "fee quote");
        _nothingLeft();
    }

    function _nothingLeft() internal view {
        address[5] memory all = [ETH, address(weth), address(usd), address(coin), address(meme)];
        for (uint256 i; i < all.length; ++i) {
            assertEq(_held(all[i], address(router)), 0, "left in the router");
        }
        assertEq(router.msgSender(), address(0));
    }

    // ---------------------------------------------------------------- trades

    function test_buysWithEthOnAPairAndTakesTheFeeFromTheEth() public {
        (uint256 out, uint256 fee) =
            _swap(_order(ETH, address(coin), 1 ether, true), _path(_hop(address(pairs), address(weth), address(coin))));
        assertEq(fee, 0.01 ether);
        assertApproxEqRel(out, 1_000 ether * 99 / 100 * 997 / 1_000, 0.002e18);
    }

    function test_sellsForEthAndTakesTheFeeFromTheEth() public {
        (uint256 out, uint256 fee) =
            _swap(_order(address(coin), ETH, 1_000 ether, false), _path(_hop(address(pairs), address(coin), address(weth))));
        assertEq(fee, (out + fee) / 100);
        assertApproxEqRel(out, 0.987 ether, 0.002e18);
    }

    function test_everyKindOfExchangeBothWays() public {
        address[4] memory venues = [address(manager), address(pairs), address(priced), address(v3)];
        address[4] memory left = [ETH, address(weth), address(usd), address(usd)];
        address[4] memory right = [address(usd), address(coin), address(coin), address(weth)];
        vm.startPrank(alice);
        weth.deposit{value: 100 ether}();
        weth.approve(address(router), type(uint256).max);
        vm.stopPrank();
        for (uint256 i; i < venues.length; ++i) {
            (uint256 out,) = _swap(_order(left[i], right[i], 1 ether, true), _path(_hop(venues[i], left[i], right[i])));
            assertGt(out, 0);
            (out,) = _swap(_order(right[i], left[i], 1 ether, false), _path(_hop(venues[i], right[i], left[i])));
            assertGt(out, 0);
        }
        // The same factories trade alike when they list their pools in another way, or name the call for the money differently.
        v3Pool.setOtherName();
        vm.startPrank(owner);
        router.setVenue(address(priced), KraktSwap.Kind.PricedPairOneSort, 0);
        router.setVenue(address(v3), KraktSwap.Kind.V3ByTickSpacing, 0);
        vm.stopPrank();
        for (uint256 i = 2; i < venues.length; ++i) {
            (uint256 out,) = _swap(_order(left[i], right[i], 1 ether, true), _path(_hop(venues[i], left[i], right[i])));
            assertGt(out, 0);
        }
    }

    /// @dev Dollars, real ETH on v4, wrapped ETH on a pair: the change between the two is made on the way.
    function test_passesThroughSeveralExchanges() public {
        (uint256 out, uint256 fee) = _swap(
            _order(address(usd), address(coin), 10 ether, true),
            _path(_hop(address(manager), address(usd), ETH), _hop(address(pairs), address(weth), address(coin)))
        );
        assertEq(fee, 0.1 ether);
        assertGt(out, 9_000 ether);
        (out,) = _swap(
            _order(address(coin), address(usd), 1_000 ether, false),
            _path(_hop(address(pairs), address(coin), address(weth)), _hop(address(manager), ETH, address(usd)))
        );
        assertGt(out, 0.9 ether);
    }

    function test_spreadsATradeAndThatBeatsOnePool() public {
        KraktSwap.Path[] memory split = new KraktSwap.Path[](2);
        split[0] = _path(_hop(address(manager), address(usd), ETH))[0];
        split[1] = _path(_hop(address(v3), address(usd), address(weth)))[0];
        split[0].share = 3_333;
        (uint256 out, uint256 fee) = _swap(_order(address(usd), ETH, 100 ether, true), split);
        assertEq(fee, uint256(100 ether) * 3_333 / 10_000 / 100 + (100 ether - uint256(100 ether) * 3_333 / 10_000) / 100);
        uint256 state = vm.snapshotState();
        (uint256 one,) = quoter.quote(address(usd), ETH, 100 ether, true, _path(split[0].hops[0]));
        vm.revertToState(state);
        assertGt(out, one);
    }

    function test_sharesAboveTheWholeAreRefused() public {
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](3);
        for (uint256 i; i < 3; ++i) {
            paths[i] = _path(_hop(address(manager), address(usd), ETH))[0];
            paths[i].share = 6_000;
        }
        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        router.swap(_order(address(usd), ETH, 1 ether, true), paths);
        // Shares that leave nothing for the last path.
        paths[0].share = 10_000;
        paths[1].share = 0;
        vm.prank(alice);
        vm.expectRevert();
        router.swap(_order(address(usd), ETH, 1 ether, true), paths);
    }

    function test_signedTradeUsesItsSignatureOnceAndOnlyForItsOwner() public {
        KraktSwap.Order memory order = _order(address(usd), ETH, 5 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(manager), address(usd), ETH));
        vm.prank(alice);
        usd.approve(address(signed), type(uint256).max);
        bytes memory signature = abi.encode(
            keccak256(
                abi.encode(
                    ISignedTransfer.PermitTransferFrom(ISignedTransfer.TokenPermissions(address(usd), 5 ether), 7, order.deadline),
                    address(router),
                    alice
                )
            )
        );
        vm.prank(bob);
        vm.expectRevert("signature");
        router.swapSigned(order, paths, 7, signature);
        order.amountIn = 6 ether;
        vm.prank(alice);
        vm.expectRevert("signature");
        router.swapSigned(order, paths, 7, signature);
        order.amountIn = 5 ether;
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 out = router.swapSigned(order, paths, 7, signature);
        assertEq(alice.balance - before, out);
        vm.prank(alice);
        vm.expectRevert("signature");
        router.swapSigned(order, paths, 7, signature);
        order.from = ETH;
        vm.prank(alice);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.swapSigned(order, paths, 8, signature);
        _nothingLeft();
    }

    // ---------------------------------------------------------------- fee

    function test_routerFeeIsIndependentOfTheHookAndAppliedToTheNextQuoteAndSwap() public {
        KraktSwap.Order memory order = _order(address(usd), ETH, 10 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(manager), address(usd), ETH));
        hook.set(0);
        assertEq(address(router.platformFee()), address(hook));
        assertEq(router.platformFeeBps(), 100);
        (, uint256 initial) = _swap(order, paths);
        assertEq(initial, 0.1 ether);
        hook.set(17);
        uint16[4] memory rates = [uint16(50), 1, 0, 100];
        for (uint256 i; i < rates.length; ++i) {
            vm.prank(owner);
            router.setPlatformFeeBps(rates[i]);
            assertEq(router.feeBps(), rates[i]);
            assertEq(hook.platformFeeBps(), 17);
            (, uint256 fee) = _swap(order, paths);
            assertEq(fee, 10 ether * uint256(rates[i]) / 10_000);
        }
        vm.startPrank(owner);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setPlatformFeeBps(101);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setPlatformFeeBps(type(uint16).max);
        vm.stopPrank();
        assertEq(router.feeBps(), 100);
    }

    function test_disablingTheReceiverPreservesTheConfiguredRate() public {
        KraktSwap.Order memory order = _order(address(usd), ETH, 10 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(manager), address(usd), ETH));
        vm.startPrank(owner);
        router.setPlatformFeeBps(37);
        router.setFeeTo(ETH);
        vm.stopPrank();
        assertEq(router.platformFeeBps(), 37);
        assertEq(router.feeBps(), 0);
        (, uint256 fee) = _swap(order, paths);
        assertEq(fee, 0);
        vm.prank(owner);
        router.setFeeTo(feeTo);
        (, fee) = _swap(order, paths);
        assertEq(fee, 0.037 ether);
    }

    function test_taxAssetPagesRemainBoundedBeyond64AndAgreeWithTheLegacyList() public {
        address[] memory inputs = new address[](65);
        for (uint256 i; i < inputs.length; ++i) {
            address asset = address(new Coin("TAX"));
            inputs[i] = asset;
            address pair = address(new Pair(asset, address(weth)));
            pairs.set(asset, address(weth), pair);
            vm.prank(owner);
            router.setFeeTax(asset, address(pairs), pair, 200);
        }
        assertEq(router.feeTaxAssets(), inputs);
        (uint256 total, address[] memory page) = router.feeTaxAssetsPage(0, type(uint256).max);
        assertEq(total, inputs.length);
        assertEq(page.length, 64);
        for (uint256 i; i < page.length; ++i) assertEq(page[i], inputs[i]);
        (total, page) = router.feeTaxAssetsPage(64, 64);
        assertEq(total, 65);
        assertEq(page.length, 1);
        assertEq(page[0], inputs[64]);
        (, page) = router.feeTaxAssetsPage(1, 0);
        assertEq(page.length, 0);
        (total, page) = router.feeTaxAssetsPage(type(uint256).max, type(uint256).max);
        assertEq(total, 65);
        assertEq(page.length, 0);

        address lastPair = pairs.getPair(inputs[64], address(weth));
        vm.startPrank(owner);
        router.setFeeTax(inputs[64], address(pairs), lastPair, 500);
        router.setFeeTax(inputs[0], address(0), address(0), 0);
        vm.stopPrank();
        (total, page) = router.feeTaxAssetsPage(0, 1);
        assertEq(total, 64);
        assertEq(page.length, 1);
        assertEq(page[0], inputs[64]);
        (, page) = router.feeTaxAssetsPage(64, 64);
        assertEq(page.length, 0);
        (,, uint16 tax) = router.feeTaxes(inputs[64]);
        assertEq(tax, 500);
        assertEq(router.feeTaxAssets().length, 64);
    }

    function test_onlyAPathThroughAKraktMarketIsFreeOfASecondFee() public {
        vm.prank(owner);
        router.setChargesPlatformFee(kraktHook, true);
        KraktSwap.Hop[] memory hops = new KraktSwap.Hop[](1);
        hops[0] = KraktSwap.Hop(address(manager), ETH, address(usd), 3_000, 60, kraktHook);
        assertTrue(router.paysByItself(hops));
        // The hook means nothing on another exchange, so naming it there does not save the fee.
        KraktSwap.Path[] memory paths = _path(KraktSwap.Hop(address(pairs), address(weth), address(coin), 0, 0, kraktHook));
        (, uint256 fee) = _swap(_order(ETH, address(coin), 1 ether, true), paths);
        assertEq(fee, 0.01 ether);
        // And on v4 a pool with that hook must exist.
        vm.prank(alice);
        vm.expectRevert();
        router.swap{value: 1 ether}(_order(ETH, address(usd), 1 ether, true), _path(hops[0]));
    }

    // ---------------------------------------------------------------- what a caller is protected from

    function test_minimumDeadlineAndAmounts() public {
        KraktSwap.Order memory order = _order(address(usd), ETH, 1 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(manager), address(usd), ETH));
        order.minOut = 1 ether;
        vm.prank(alice);
        vm.expectPartialRevert(KraktSwap.MinimumOutput.selector);
        router.swap(order, paths);
        order.minOut = 0;
        vm.prank(alice);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.swap(order, paths);
        order.minOut = 1;
        order.deadline = block.timestamp - 1;
        vm.prank(alice);
        vm.expectRevert(KraktSwap.Expired.selector);
        router.swap(order, paths);
        order.deadline = block.timestamp;
        vm.prank(alice);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.swap{value: 1}(order, paths);
        order = _order(ETH, address(usd), 1 ether, true);
        vm.prank(alice);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.swap{value: 2 ether}(order, _path(_hop(address(manager), ETH, address(usd))));
        order.amountIn = 0;
        vm.prank(alice);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.swap(order, _path(_hop(address(manager), ETH, address(usd))));
        assertEq(usd.balanceOf(alice), 10_000 ether);
    }

    function test_pathsMustLeadFromTheOneToTheOther() public {
        KraktSwap.Order memory order = _order(address(usd), address(coin), 1 ether, true);
        vm.startPrank(alice);
        // Ends somewhere else, starts somewhere else, has a gap, has nothing.
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, _path(_hop(address(manager), address(usd), ETH)));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, _path(_hop(address(pairs), address(weth), address(coin))));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, _path(_hop(address(manager), address(usd), ETH), _hop(address(priced), address(usd), address(coin))));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, new KraktSwap.Path[](1));
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, new KraktSwap.Path[](0));
        order.to = address(usd);
        vm.expectRevert(KraktSwap.InvalidRoute.selector);
        router.swap(order, _path(_hop(address(manager), address(usd), ETH), _hop(address(manager), ETH, address(usd))));
        vm.stopPrank();
    }

    function test_unlistedExchangesAndMissingPoolsAreRefused() public {
        KraktSwap.Order memory order = _order(address(usd), address(coin), 1 ether, true);
        address unlisted = address(new Factory());
        vm.startPrank(alice);
        vm.expectRevert(KraktSwap.NoPool.selector);
        router.swap(order, _path(_hop(unlisted, address(usd), address(coin))));
        vm.expectRevert(KraktSwap.NoPool.selector);
        router.swap(order, _path(_hop(address(pairs), address(usd), address(coin))));
        vm.stopPrank();
        vm.prank(owner);
        router.setVenue(address(priced), KraktSwap.Kind.None, 0);
        vm.prank(alice);
        vm.expectRevert(KraktSwap.NoPool.selector);
        router.swap(order, _path(_hop(address(priced), address(usd), address(coin))));
    }

    function test_partFillsAreRefused() public {
        KraktSwap.Order memory order = _order(address(usd), address(weth), 1 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(v3), address(usd), address(weth)));
        v3Pool.set(50, false);
        vm.prank(alice);
        vm.expectRevert(KraktSwap.PartialFill.selector);
        router.swap(order, paths);
        vm.expectRevert(KraktSwap.PartialFill.selector);
        quoter.quote(address(usd), address(weth), 1 ether, true, paths);
    }

    /// @dev Nobody but the pool of the running hop gets paid, and only once.
    function test_onlyTheRunningPoolIsPaidAndOnlyOnce() public {
        usd.mint(address(router), 5 ether);
        vm.expectRevert(KraktSwap.Unauthorized.selector);
        IV3Payer(address(router)).uniswapV3SwapCallback(1, 0, abi.encode(address(usd), 1));
        vm.expectRevert(KraktSwap.Unauthorized.selector);
        router.unlockCallback("");
        vm.prank(address(manager));
        vm.expectRevert(KraktSwap.Unauthorized.selector);
        router.unlockCallback("");
        v3Pool.set(100, true);
        vm.prank(alice);
        vm.expectRevert(KraktSwap.Unauthorized.selector);
        router.swap(_order(address(usd), address(weth), 1 ether, true), _path(_hop(address(v3), address(usd), address(weth))));
    }

    /// @dev Alice approved the router without limit. There is no call with which somebody else moves her coins.
    function test_anApprovalIsOnlyGoodForItsOwnTrades() public {
        KraktSwap.Order memory order = _order(address(usd), ETH, 1 ether, true);
        vm.prank(bob);
        vm.expectRevert();
        router.swap(order, _path(_hop(address(manager), address(usd), ETH)));
        assertEq(usd.balanceOf(alice), 10_000 ether);
    }

    function test_aCoinCannotTradeOrTakeMoneyInTheMiddle() public {
        meme.mint(address(this), 1_000 ether);
        _pair(pairs, address(weth), address(meme), 10 ether, 1_000 ether);
        meme.setCall(
            address(router),
            abi.encodeCall(
                KraktSwap.swap, (_order(address(usd), ETH, 1 ether, true), _path(_hop(address(manager), address(usd), ETH)))
            )
        );
        _swapNoQuote(_order(ETH, address(meme), 1 ether, true), _path(_hop(address(pairs), address(weth), address(meme))));
        assertTrue(meme.called());
        assertFalse(meme.succeeded());
        assertEq(meme.reason(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
    }

    function test_aCallerCannotTradeAgainWhileBeingPaid() public {
        Greedy greedy = new Greedy(router);
        usd.mint(address(greedy), 10 ether);
        greedy.go(_order(address(usd), ETH, 1 ether, true), _path(_hop(address(manager), address(usd), ETH)));
        assertEq(greedy.reason(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(usd.balanceOf(address(greedy)), 9 ether);
        assertEq(router.msgSender(), address(0));
    }

    /// @dev A coin that keeps a part of each transfer works on a pair, and the minimum counts what really arrives.
    function test_coinsThatTakeAPartOfATransfer() public {
        meme.mint(address(this), 1_000_000 ether);
        _pair(pairs, address(weth), address(meme), 100 ether, 1_000_000 ether);
        meme.setTax(500);
        KraktSwap.Order memory order = _order(ETH, address(meme), 1 ether, true);
        KraktSwap.Path[] memory paths = _path(_hop(address(pairs), address(weth), address(meme)));
        uint256 out = _swapNoQuote(order, paths);
        assertApproxEqRel(out, uint256(9_900 ether) * 95 / 100 * 95 / 100, 0.02e18);
        order.minOut = out;
        vm.prank(alice);
        vm.expectPartialRevert(KraktSwap.MinimumOutput.selector);
        router.swap{value: 1 ether}(order, paths);
        out = _swapNoQuote(_order(address(meme), ETH, out, false), _path(_hop(address(pairs), address(meme), address(weth))));
        assertGt(out, 0.7 ether);
        _nothingLeft();
    }

    /// @dev Some coins trade in their own pool while they are moved, which changes it in the middle of a sale.
    function test_coinsThatMoveTheirPoolDuringATransfer() public {
        Pair pair = _pair(pairs, address(weth), address(meme), 100 ether, 1_000 ether);
        meme.mint(alice, 10 ether);
        weth.transfer(address(pair), 50 ether);
        meme.setCall(address(pair), abi.encodeCall(Pair.sync, ()));
        uint256 out = _swapNoQuote(_order(address(meme), ETH, 10 ether, false), _path(_hop(address(pairs), address(meme), address(weth))));
        assertApproxEqRel(out, 1.46 ether, 0.01e18);
    }

    /// @dev Coins somebody sent here by mistake are not handed to the next caller.
    function test_strayCoinsAreNotGivenAway() public {
        usd.mint(address(router), 5 ether);
        coin.mint(address(router), 5 ether);
        vm.prank(alice);
        router.swap(_order(address(usd), address(coin), 1 ether, true), _path(_hop(address(priced), address(usd), address(coin))));
        assertEq(usd.balanceOf(address(router)), 5 ether);
        assertEq(coin.balanceOf(address(router)), 5 ether);
    }

    function test_ethIsNotTakenByMistake() public {
        vm.prank(alice);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ---------------------------------------------------------------- owner

    function test_onlyTheOwnerChangesSettings() public {
        vm.startPrank(alice);
        bytes memory denied = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.expectRevert(denied);
        router.setVenue(address(pairs), KraktSwap.Kind.None, 0);
        vm.expectRevert(denied);
        router.setFeeTo(alice);
        vm.expectRevert(denied);
        router.setPlatformFeeBps(0);
        vm.expectRevert(denied);
        router.setFeeTax(address(coin), address(0), address(0), 0);
        vm.expectRevert(denied);
        router.setChargesPlatformFee(kraktHook, true);
        vm.stopPrank();
        vm.startPrank(owner);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setVenue(alice, KraktSwap.Kind.Pair, 3_000);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setVenue(address(pairs), KraktSwap.Kind.Pair, 1e6);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setVenue(address(v3), KraktSwap.Kind.V3ByFee, 1);
        vm.expectRevert(KraktSwap.InvalidValue.selector);
        router.setChargesPlatformFee(address(0), true);
        vm.stopPrank();
    }

    function test_tellsWhichExchangesAreListedNow() public {
        (address[] memory at, KraktSwap.Venue[] memory how) = router.allVenues();
        assertEq(at.length, 4);
        assertEq(how.length, 4);
        vm.startPrank(owner);
        // Listed again with another fee, it is still there once.
        router.setVenue(address(pairs), KraktSwap.Kind.Pair, 2_500);
        router.setVenue(address(priced), KraktSwap.Kind.None, 0);
        // Taking out what is not there changes nothing.
        router.setVenue(address(priced), KraktSwap.Kind.None, 0);
        (at, how) = router.allVenues();
        assertEq(at.length, 3);
        bool seen;
        for (uint256 i; i < at.length; ++i) {
            assertTrue(at[i] != address(priced));
            (KraktSwap.Kind kind, uint24 fee) = router.venues(at[i]);
            assertTrue(how[i].kind == kind && how[i].pairFee == fee);
            if (at[i] == address(pairs)) (seen, fee) = (true, how[i].pairFee);
            if (at[i] == address(pairs)) assertEq(fee, 2_500);
        }
        assertTrue(seen);
        router.setVenue(address(priced), KraktSwap.Kind.PricedPair, 0);
        (at,) = router.allVenues();
        assertEq(at.length, 4, "and back again");
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- quotes

    function test_comparesManyPathsAndSkipsTheBroken() public {
        KraktSwap.Hop[][] memory paths = new KraktSwap.Hop[][](4);
        paths[0] = _path(_hop(address(manager), address(usd), ETH))[0].hops;
        paths[1] = _path(_hop(address(v3), address(usd), address(weth)))[0].hops;
        paths[2] = _path(_hop(address(pairs), address(usd), address(weth)))[0].hops;
        paths[3] = new KraktSwap.Hop[](0);
        uint256[] memory outs = quoter.compare(address(usd), ETH, 1 ether, paths);
        assertGt(outs[0], 0.99 ether);
        assertEq(outs[1], 1 ether);
        assertEq(outs[2], 0);
        assertEq(outs[3], 0);
    }

    // ---------------------------------------------------------------- any amount

    /// forge-config: default.fuzz.runs = 200
    function testFuzz_moneyInIsMoneyOutPlusFee(uint96 amount, uint16 share, uint16 rate, bool feeOnInput) public {
        uint256 sold = bound(amount, 1e6, 5_000 ether);
        vm.prank(owner);
        router.setPlatformFeeBps(uint16(bound(rate, 0, 100)));
        KraktSwap.Path[] memory split = new KraktSwap.Path[](2);
        split[0] = _path(_hop(address(manager), address(usd), ETH), _hop(address(pairs), address(weth), address(coin)))[0];
        split[1] = _path(_hop(address(priced), address(usd), address(coin)))[0];
        split[0].share = uint16(bound(share, 100, 9_900));
        (uint256 out, uint256 fee) = _swap(_order(address(usd), address(coin), sold, feeOnInput), split);
        assertGt(out, 0);
        assertLe(fee, (feeOnInput ? sold : out + fee) / 100);
    }

    function _swapNoQuote(KraktSwap.Order memory order, KraktSwap.Path[] memory paths) internal returns (uint256 out) {
        uint256 before = _held(order.to, alice);
        vm.prank(alice);
        out = router.swap{value: order.from == ETH ? order.amountIn : 0}(order, paths);
        assertEq(_held(order.to, alice) - before, out);
    }
}
