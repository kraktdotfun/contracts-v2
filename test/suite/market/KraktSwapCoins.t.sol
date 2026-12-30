// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {FeeVaultBase} from "../fees/FeeVaultBase.sol";

/// @dev The router over every exchange as the deploy script sets it up, with coins launched on Krakt and a pool from outside.
contract KraktSwapCoinsTest is FeeVaultBase {
    address internal token;

    function setUp() public override {
        super.setUp();
        // Everything the 2% creator fee brings goes to the holders.
        token = _launchLanes("COIN", 0, 10_000);
        _buy(token, alice, 5 ether);
        _next();
        vm.startPrank(alice);
        ERC20(token).approve(address(d.swap), type(uint256).max);
        ERC20(usd).approve(address(d.swap), type(uint256).max);
        vm.stopPrank();
    }

    function _hop(PoolKey memory key, address from, address to) internal view returns (KraktSwap.Hop memory) {
        return KraktSwap.Hop(address(manager), from, to, key.fee, key.tickSpacing, address(key.hooks));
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

    function _swap(address from, address to, uint256 amount, bool feeOnInput, KraktSwap.Path[] memory paths)
        internal
        returns (uint256 out)
    {
        uint256 state = vm.snapshotState();
        (uint256 quoted,) = d.swapQuoter.quote(from, to, amount, feeOnInput, paths);
        vm.revertToState(state);
        vm.prank(alice);
        out = d.swap.swap{value: from == ETH ? amount : 0}(
            KraktSwap.Order(from, to, amount, 1, feeOnInput, block.timestamp), paths
        );
        assertEq(out, quoted, "quote");
    }

    /// @dev The hook's record of the trade names `who`.
    function _tradedAs(address who) internal returns (bool) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            for (uint256 j = 1; j < logs[i].topics.length; ++j) {
                if (logs[i].topics[j] == bytes32(uint256(uint160(who)))) return true;
            }
        }
        return false;
    }

    function test_deployed() public view {
        assertEq(d.swap.owner(), owner);
        assertEq(d.swap.feeTo(), address(d.ledger));
        assertEq(d.swap.feeBps(), 100);
        assertTrue(d.hook.trustedRouter(address(d.swap)));
        assertTrue(d.swap.chargesPlatformFee(address(d.hook)));
        (KraktSwap.Kind kind,) = d.swap.venues(address(manager));
        assertTrue(kind == KraktSwap.Kind.V4);
        assertEq(address(d.swapQuoter.router()), address(d.swap));
    }

    /// @dev One fee, taken by the market, and the trade is alice's. The router must not earn a part of the rewards.
    function test_ourCoinPaysOnceAndTheRouterEarnsNothing() public {
        vm.prank(owner);
        d.swap.setPlatformFeeBps(35);
        PoolKey memory key = d.adapter.poolKey(token);
        uint256 initialFees = _platformOwed(ETH);
        vm.recordLogs();
        uint256 out = _swap(ETH, token, 10 ether, true, _path(_hop(key, ETH, token)));
        assertTrue(_tradedAs(alice));
        assertEq(_platformOwed(ETH) - initialFees, 0.1 ether);
        assertGt(out, 0);
        assertEq(RewardBase(token).accumulated(0, address(d.swap)), 0);

        uint256 feesAfterBuy = _platformOwed(ETH);
        _next();
        uint256 held = ERC20(token).balanceOf(alice);
        uint256 before = alice.balance;
        vm.recordLogs();
        out = _swap(token, ETH, held * 9 / 10, false, _path(_hop(key, token, ETH)));
        assertTrue(_tradedAs(alice));
        assertGe(alice.balance - before, out);
        // 1% of what the pool gave, which is 97% for alice.
        assertApproxEqAbs(_platformOwed(ETH) - feesAfterBuy, out / 97, 10);
        assertEq(RewardBase(token).accumulated(0, address(d.swap)), 0, "rewards nobody can claim");
        assertEq(ERC20(token).balanceOf(address(d.swap)), 0);
    }

    /// @dev Dollars into a coin sold for ETH: one trade, one platform fee, and the same the other way.
    function test_dollarsIntoOurCoinAndBack() public {
        PoolKey memory key = d.adapter.poolKey(token);
        uint256 fees = _platformOwed(ETH);
        uint256 out = _swap(usd, token, 1_000e6, true, _path(_hop(usdKey, usd, ETH), _hop(key, ETH, token)));
        assertEq(_platformOwed(usd), 0, "no second fee");
        assertGt(_platformOwed(ETH), fees);
        fees = _platformOwed(ETH);
        _next();
        out = _swap(token, usd, out, false, _path(_hop(key, token, ETH), _hop(usdKey, ETH, usd)));
        assertEq(_platformOwed(usd), 0, "no second fee");
        assertGt(_platformOwed(ETH), fees);
        assertGt(out, 900e6);
        assertEq(RewardBase(token).accumulated(0, address(d.swap)), 0);
    }

    /// @dev External swaps credit the same beneficiaries at the router rate even when the hook charges nothing.
    function test_outsideCoinPaysTheLiveFeeIntoTheSameVault() public {
        KraktSwap.Path[] memory paths = _path(_hop(usdKey, ETH, usd));
        vm.prank(owner);
        d.hook.setPlatformFeeBps(0);
        uint16[3] memory rates = [uint16(100), 50, 0];
        for (uint256 i; i < rates.length; ++i) {
            vm.prank(owner);
            d.swap.setPlatformFeeBps(rates[i]);
            uint256 part = _treasuryOwed(ETH);
            uint256 buyback = _buybackOwed(ETH);
            _swap(ETH, usd, 1 ether, true, paths);
            uint256 fee = 1 ether * uint256(rates[i]) / 10_000;
            assertEq(_treasuryOwed(ETH) - part, fee * 7 / 10);
            assertEq(_buybackOwed(ETH) - buyback, fee * 3 / 10);
            assertEq(d.ledger.quoteOwed(ETH, alice), 0);
            _next();
        }

        // Both hook-backed and directly deposited ETH can be withdrawn in a single payment to each destination.
        address wallet = d.ledger.buybackWallet();
        uint256 partDue = _treasuryOwed(ETH);
        uint256 buybackDue = _buybackOwed(ETH);
        assertEq(partDue + buybackDue, 0.065 ether);
        uint256 before = treasury.balance;
        d.ledger.payTreasury(ETH);
        assertEq(treasury.balance - before, partDue);
        before = wallet.balance;
        d.ledger.payBuyback(ETH);
        assertEq(wallet.balance - before, buybackDue);
        assertEq(_platformOwed(ETH), 0);
    }

    function test_outsideSwapAccountsForERC20FeesWithoutPayingOutRawTokens() public {
        _swap(usd, ETH, 1_000e6, true, _path(_hop(usdKey, usd, ETH)));
        assertEq(_treasuryOwed(usd), 7e6);
        assertEq(_buybackOwed(usd), 3e6);
        address wallet = d.ledger.buybackWallet();
        uint256 before = ERC20(usd).balanceOf(wallet);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.payBuyback(usd);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        vm.prank(treasury);
        d.ledger.claimQuote(usd, treasury);
        assertEq(ERC20(usd).balanceOf(wallet), before);
        assertEq(_treasuryOwed(usd), 7e6);
        assertEq(_buybackOwed(usd), 3e6);
    }
}
