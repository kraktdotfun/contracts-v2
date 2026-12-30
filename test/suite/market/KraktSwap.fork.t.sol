// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHookFee} from "../../../src/core/KraktMarket.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwapQuoter} from "../../../src/lens/KraktSwapQuoter.sol";
import {ISignedTransfer, KraktSwap} from "../../../src/market/KraktSwap.sol";

contract OnePercent {
    uint16 public constant platformFeeBps = 100;
}

interface IFirstMarket {
    function tradeInfo(address token) external view returns (address quote, address adapter, uint16, uint16, uint64);
}

interface IFirstAdapter {
    function poolKey(address token) external view returns (PoolKey memory);
}

/// @dev Real coins in real pools of every exchange on Ink. Skipped without `INK_RPC`.
contract KraktSwapForkTest is Test {
    address internal constant ETH = address(0);
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;
    address internal constant USDT0 = 0x0200C29006150606B650577BBE7B6248F58470c1;
    address internal constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address internal constant KRAKT = 0xeBAdB0eC09651afc67dB9038393fC7d3FCbA9668;
    address internal constant ANITA = 0x0606FC632ee812bA970af72F8489baAa443C4B98;
    address internal constant BLOT = 0x05cF7fD68D07bFE5157b19d899e2efdF3ab11C63;
    address internal constant GM = 0x1D6A5f9e7F00f89B764262A776FCF27159A6a0CC;
    address internal constant BLP = 0x4f921D5A54272586ebbf548984a5501Cc75A01E7;
    address internal constant PURPLE = 0xD642B49d10cc6e1BC1c6945725667c35e0875f22;

    // The exchanges.
    address internal constant UNI4 = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant UNI3 = 0x640887A9ba3A9C53Ed27D0F7e8246A4F933f3424;
    address internal constant AERO = 0x7660BF2aDefC687C22906112ca323d60A00358cF;
    address internal constant AERO_PAIRS = 0x8E6a9FCd1d638CC760Ffba397605Fe3355dE76D2;
    address internal constant VELO = 0x04625B046C69577EfC40e6c0Bb83CDBAfab5a55F;
    address internal constant VELO_PAIRS = 0x31832f2a97Fd20664D76Cc421207669b55CE4BC0;
    address internal constant CALAMARI = 0x6E4723A612831AfB9f5B2a5aE22723c37aAB9560;
    address internal constant INKY = 0x458C5d5B75ccBA22651D2C5b61cB1EA1e0b0f95D;
    address internal constant DYOR = 0x6c86ab200661512fDBd27Da4Bb87dF15609A2806;
    address internal constant SQUID = 0x63b54dBBD2DAbf89D5c536746e534711f6094199;
    address internal constant BLOTSWAP = 0x8FAacd578f247650dB8e8d6dEa8D4Cf0EEee5277;

    address internal constant DEEP_HOOK = 0xe449E013004DB4a5681E9622ca10c5Ba0eA610cc;
    address internal constant GM_HOOK = 0x5dC5426A33c1D095B9fD0449ac16F6AaeBEeE8cc;
    address internal constant FIRST_HOOK = 0xDBB6Eae350374ab9C6b5fc65F00B8f3532CD60cC;
    uint24 internal constant DYNAMIC = 0x800000;

    KraktSwap internal router;
    KraktSwapQuoter internal quoter;
    address internal feeTo = makeAddr("krakt swap fee to");
    address internal user = makeAddr("krakt swap user");

    function setUp() public {
        string memory rpc = vm.envOr("INK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        // The same pinned block as `KraktBase`, so a run can be repeated exactly.
        uint256 pinned = vm.envOr("INK_BLOCK", uint256(0));
        if (pinned == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, pinned);
        router = new KraktSwap(
            address(this), IHookFee(address(new OnePercent())), feeTo, WETH,
            ISignedTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3), KraktFeeVault(payable(address(0)))
        );
        quoter = new KraktSwapQuoter(router);
        router.setVenue(UNI4, KraktSwap.Kind.V4, 0);
        router.setVenue(CALAMARI, KraktSwap.Kind.V4, 0);
        router.setVenue(UNI3, KraktSwap.Kind.V3ByFee, 0);
        router.setVenue(BLOTSWAP, KraktSwap.Kind.V3ByFee, 0);
        router.setVenue(AERO, KraktSwap.Kind.V3ByTickSpacing, 0);
        router.setVenue(VELO, KraktSwap.Kind.V3ByTickSpacing, 0);
        router.setVenue(INKY, KraktSwap.Kind.Pair, 3_000);
        router.setVenue(DYOR, KraktSwap.Kind.Pair, 3_000);
        router.setVenue(SQUID, KraktSwap.Kind.Pair, 3_000);
        router.setVenue(VELO_PAIRS, KraktSwap.Kind.PricedPair, 0);
        router.setVenue(AERO_PAIRS, KraktSwap.Kind.PricedPairOneSort, 0);
        router.setChargesPlatformFee(FIRST_HOOK, true);
        vm.deal(user, 10 ether);
    }

    function _path(KraktSwap.Hop[] memory hops) internal pure returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = hops;
    }

    function _back(KraktSwap.Hop[] memory hops) internal pure returns (KraktSwap.Hop[] memory back) {
        back = new KraktSwap.Hop[](hops.length);
        for (uint256 i; i < hops.length; ++i) {
            back[i] = hops[hops.length - 1 - i];
            (back[i].from, back[i].to) = (back[i].to, back[i].from);
        }
    }

    function _held(address asset, address who) internal view returns (uint256) {
        return asset == ETH ? who.balance : ERC20(asset).balanceOf(who);
    }

    function _go(address from, address to, uint256 amount, bool feeOnInput, KraktSwap.Hop[] memory hops)
        internal
        returns (uint256 out, uint256 fee)
    {
        KraktSwap.Path[] memory paths = _path(hops);
        uint256 state = vm.snapshotState();
        (uint256 quoted,) = quoter.quote(from, to, amount, feeOnInput, paths);
        vm.revertToState(state);
        address feeAsset = feeOnInput ? from : to;
        fee = _held(feeAsset, feeTo);
        vm.startPrank(user);
        if (from != ETH) ERC20(from).approve(address(router), amount);
        uint256 gas = gasleft();
        out = router.swap{value: from == ETH ? amount : 0}(
            KraktSwap.Order(from, to, amount, quoted * 99 / 100, feeOnInput, block.timestamp), paths
        );
        gas -= gasleft();
        vm.stopPrank();
        fee = _held(feeAsset, feeTo) - fee;
        assertEq(out, quoted, "quote");
        for (uint256 i; i < hops.length; ++i) {
            assertEq(_held(hops[i].from, address(router)) + _held(hops[i].to, address(router)), 0, "left in the router");
        }
        console.log("    gas", gas);
    }

    /// @dev Buys a coin with ETH and sells all of it again. The fee is 1% of the ETH both times.
    function _thereAndBack(string memory name, address coin, KraktSwap.Hop[] memory hops, uint256 leastBack) internal {
        console.log(name);
        (uint256 got, uint256 fee) = _go(ETH, coin, 0.01 ether, true, hops);
        assertEq(fee, 0.0001 ether, name);
        (uint256 back, uint256 feeBack) = _go(coin, ETH, got, false, _back(hops));
        assertEq(feeBack, (back + feeBack) / 100, name);
        console.log("    of 0.01 ETH came back, in wei", back);
        assertGt(back, leastBack, name);
        assertLt(back, 0.01 ether, name);
    }

    function _one(address venue, address from, address to, uint24 fee, int24 spacing, address hooks)
        internal
        pure
        returns (KraktSwap.Hop[] memory hops)
    {
        hops = new KraktSwap.Hop[](1);
        hops[0] = KraktSwap.Hop(venue, from, to, fee, spacing, hooks);
    }

    function _two(KraktSwap.Hop[] memory a, KraktSwap.Hop[] memory b) internal pure returns (KraktSwap.Hop[] memory hops) {
        hops = new KraktSwap.Hop[](2);
        (hops[0], hops[1]) = (a[0], b[0]);
    }

    function test_uniswapV4() public {
        _thereAndBack("Uniswap v4, USDC", USDC, _one(UNI4, ETH, USDC, 3_000, 60, address(0)), 0.0095 ether);
        _thereAndBack("Uniswap v4, wrapped ETH, USDT0", USDT0, _one(UNI4, WETH, USDT0, DYNAMIC, 1, DEEP_HOOK), 0.0095 ether);
    }

    function test_uniswapV3() public {
        _thereAndBack("Uniswap v3, BLOT", BLOT, _one(UNI3, WETH, BLOT, 10_000, 0, address(0)), 0.0093 ether);
    }

    function test_aero() public {
        _thereAndBack("Aero, USDT0", USDT0, _one(AERO, WETH, USDT0, 0, 100, address(0)), 0.0095 ether);
        _thereAndBack("Aero pairs, PURPLE", PURPLE, _one(AERO_PAIRS, WETH, PURPLE, 0, 0, address(0)), 0.007 ether);
    }

    function test_velodrome() public {
        _thereAndBack("Velodrome, USDT0", USDT0, _one(VELO, WETH, USDT0, 0, 100, address(0)), 0.0094 ether);
        _thereAndBack("Velodrome pairs, PURPLE", PURPLE, _one(VELO_PAIRS, WETH, PURPLE, 0, 0, address(0)), 0.0085 ether);
    }

    function test_calamari() public {
        _thereAndBack("Calamari, GM", GM, _one(CALAMARI, ETH, GM, DYNAMIC, 1, GM_HOOK), 0.008 ether);
    }

    function test_inkySwap() public {
        _thereAndBack("InkySwap, ANITA", ANITA, _one(INKY, WETH, ANITA, 0, 0, address(0)), 0.0095 ether);
        _feeIsExact(INKY, ANITA);
    }

    function test_dyorSwap() public {
        address coin = 0x657678F9165d96ee6D7540c28E781105fA8D2e27;
        _thereAndBack("DYORSwap, CATHULHU", coin, _one(DYOR, WETH, coin, 0, 0, address(0)), 0.0093 ether);
        _feeIsExact(DYOR, coin);
    }

    function test_squidSwap() public {
        address coin = 0x0c5E2D1C98cd265C751e02F8F3293bC5764F9111;
        // This coin trades in its own pool while it is sold, so no quote can be exact.
        KraktSwap.Hop[] memory hops = _one(SQUID, WETH, coin, 0, 0, address(0));
        (uint256 got,) = _go(ETH, coin, 0.01 ether, true, hops);
        uint256 before = user.balance;
        vm.startPrank(user);
        ERC20(coin).approve(address(router), got);
        router.swap(KraktSwap.Order(coin, ETH, got, 0.007 ether, false, block.timestamp), _path(_back(hops)));
        vm.stopPrank();
        console.log("SquidSwap, SHROOMY, came back in wei", user.balance - before);
        _feeIsExact(SQUID, coin);
    }

    /// @dev Asking a pair for a little more than the fee we listed allows is refused, so the listed fee is not too high.
    function _feeIsExact(address factory, address coin) internal {
        router.setVenue(factory, KraktSwap.Kind.Pair, 2_990);
        vm.prank(user);
        vm.expectRevert();
        router.swap{value: 0.01 ether}(
            KraktSwap.Order(ETH, coin, 0.01 ether, 1, true, block.timestamp), _path(_one(factory, WETH, coin, 0, 0, address(0)))
        );
        router.setVenue(factory, KraktSwap.Kind.Pair, 3_000);
    }

    /// @dev ETH, dollars and a coin on three exchanges in one trade.
    function test_acrossExchanges() public {
        KraktSwap.Hop[] memory hops = _two(_one(AERO, WETH, USDT0, 0, 100, address(0)), _one(BLOTSWAP, USDT0, BLP, 10_000, 200, address(0)));
        _thereAndBack("Aero, then BlotSwap, BLP", BLP, hops, 0.009 ether);
        // Dollars into ANITA: real ETH on Uniswap v4, wrapped on the way to InkySwap.
        (uint256 dollars,) = _go(ETH, USDC, 0.05 ether, true, _one(UNI4, ETH, USDC, 3_000, 60, address(0)));
        (uint256 got, uint256 fee) = _go(
            USDC,
            ANITA,
            dollars,
            true,
            _two(_one(UNI4, USDC, ETH, 3_000, 60, address(0)), _one(INKY, WETH, ANITA, 0, 0, address(0)))
        );
        assertEq(fee, dollars / 100);
        assertGt(got, 0);
    }

    /// @dev Our own coin already charges its fee in its market, so nothing is added.
    function test_kraktPaysItsFeeOnlyOnce() public {
        (, address adapter,,,) = IFirstMarket(0xE2bcDE55174C5029B88A226743B396CA7CF92F4d).tradeInfo(KRAKT);
        PoolKey memory key = IFirstAdapter(adapter).poolKey(KRAKT);
        assertEq(address(key.hooks), FIRST_HOOK);
        KraktSwap.Hop[] memory hops = _one(UNI4, ETH, KRAKT, key.fee, key.tickSpacing, FIRST_HOOK);
        (uint256 got, uint256 fee) = _go(ETH, KRAKT, 0.01 ether, true, hops);
        assertEq(fee, 0);
        (, fee) = _go(KRAKT, ETH, got, false, _back(hops));
        assertEq(fee, 0);
    }

    /// @dev A large sale of dollars spread over three pools gives more than the best of them alone.
    function test_spreadingALargeTradeGivesMore() public {
        (uint256 all,) = _go(ETH, USDT0, 9 ether, true, _one(UNI4, WETH, USDT0, DYNAMIC, 1, DEEP_HOOK));
        KraktSwap.Hop[][] memory ways = new KraktSwap.Hop[][](3);
        ways[0] = _one(UNI4, USDT0, WETH, DYNAMIC, 1, DEEP_HOOK);
        ways[1] = _one(AERO, USDT0, WETH, 0, 100, address(0));
        ways[2] = _one(VELO, USDT0, WETH, 0, 100, address(0));
        uint256[] memory alone = quoter.compare(USDT0, ETH, all, ways);
        uint256 best;
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](2);
        for (uint256 i; i < 3; ++i) {
            console.log("alone, in wei", alone[i]);
            if (alone[i] > best) best = alone[i];
        }
        uint256 most;
        for (uint16 share = 500; share < 10_000; share += 500) {
            (paths[0], paths[1]) = (KraktSwap.Path(share, ways[0]), KraktSwap.Path(0, ways[1]));
            (uint256 out, uint256 fee) = quoter.quote(USDT0, ETH, all, false, paths);
            if (out + fee > most) most = out + fee;
        }
        console.log("spread, in wei", most);
        assertGe(most * 1_000, best * 999);
    }
}
