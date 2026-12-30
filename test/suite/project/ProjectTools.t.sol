// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {EntropyUser} from "../../../src/project/EntropyUser.sol";
import {KraktAutoLiquidity} from "../../../src/project/KraktAutoLiquidity.sol";
import {KraktBuyback} from "../../../src/project/KraktBuyback.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {ToolClone} from "../../../src/project/PoolTool.sol";
import {RewardStream} from "../../../src/project/RewardStream.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev Stands in for Pyth Entropy: hands out numbered requests and delivers a number when told to.
contract TestEntropy {
    uint128 public constant FEE = 0.0001 ether;
    uint64 public last;
    mapping(uint64 sequence => address) public asker;

    function getFeeV2(uint32) external pure returns (uint128) {
        return FEE;
    }

    function getDefaultProvider() external view returns (address) {
        return address(this);
    }

    mapping(uint64 sequence => uint32) public gasFor;

    function requestV2(uint32 gasLimit) external payable returns (uint64) {
        require(msg.value == FEE, "fee");
        (asker[++last], gasFor[last]) = (msg.sender, gasLimit);
        return last;
    }

    /// @dev Delivers with exactly the gas the request paid for.
    function deliver(uint64 sequence, bytes32 random) external {
        EntropyUser(asker[sequence])._entropyCallback{gas: gasFor[sequence]}(sequence, address(this), random);
    }
}

/// @dev Gives ETH to everyone with liquidity at a pool's price.
contract Donor {
    IPoolManager private immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function donate(PoolKey calldata key, uint256 amount) external {
        manager.unlock(abi.encode(key, amount));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, uint256 amount) = abi.decode(data, (PoolKey, uint256));
        manager.donate(key, amount, 0, "");
        manager.settle{value: amount}();
        return "";
    }
}

contract ProjectToolsTest is KraktBase {
    // ---------------------------------------------------------------- helpers

    /// @dev A 3% market whose payout part goes `wallet` to the creator's wallet and the rest to the tools.
    function _project(string memory symbol, address quote, uint256 cap, uint16 wallet, uint16[3] memory tools, uint16 holders)
        internal
        returns (address token, KraktProjectModule module)
    {
        address[] memory wallets = new address[](wallet == 0 ? 0 : 1);
        uint16[] memory shares = new uint16[](wallet == 0 ? 0 : 1);
        if (wallet != 0) (wallets[0], shares[0]) = (creatorWallet, wallet);
        bytes memory data = abi.encode(
            KraktProjectModule.ProjectConfig(
                10_000 - holders, holders, bytes32(0), wallets, shares, tools, ""
            )
        );
        KraktFactory.LaunchConfig memory config = _cfgFor(quote, cap, 300, data);
        config.typeId = TypeIds.PROJECT;
        token = _launch(creator, symbol, config);
        module = KraktProjectModule(payable(d.marketCore.market(token).module));
        _pastLaunchLimits();
    }

    function _only(uint256 index) internal pure returns (uint16[3] memory tools) {
        tools[index] = 10_000;
    }

    /// @dev Ordinary trading in both directions, a few seconds apart.
    function _trade(address token, uint256 rounds, uint256 size) internal {
        for (uint256 i; i < rounds; ++i) {
            uint256 bought = _buy(token, alice, size);
            _skip(15);
            _sell(token, alice, bought / 2);
            _skip(15);
        }
    }

    // ---------------------------------------------------------------- set-up

    function test_allToolsAndAWalletShareOneMarket() public {
        (address token, KraktProjectModule module) = _project("ALL", address(0), START_CAP, 6_000, [uint16(2_000), 2_000, 0], 1_000);
        assertEq(module.recipientCount(), 3);
        assertEq(module.payoutShare(creatorWallet), 6_000);
        for (uint256 i; i < 2; ++i) {
            address tool = module.tools(i);
            assertTrue(module.isTool(tool));
            assertEq(module.payoutShare(tool), 2_000);
            assertEq(ToolClone(payable(tool)).token(), token);
            assertEq(ToolClone(payable(tool)).module(), address(module));
            assertTrue(RewardBase(token).leftRewards(tool), "a tool earns no holder rewards");
        }
        _trade(token, 40, 1 ether);
        assertGt(creatorWallet.balance, 0, "the wallet was paid by the trades");
        assertGt(KraktBuyback(payable(module.tools(0))).totalBurned(), 0, "burned by the trades");
        assertGt(KraktAutoLiquidity(payable(module.tools(1))).totalLiquidity(), 0, "liquidity added by the trades");
    }

    function test_toolsCannotBeSetUpTwiceOrByOthers() public {
        (, KraktProjectModule module) = _project("INIT", address(0), START_CAP, 0, _only(0), 0);
        KraktBuyback tool = KraktBuyback(payable(module.tools(0)));
        vm.expectRevert(ToolClone.NotModule.selector);
        tool.initialize();
        vm.expectRevert(ToolClone.NotModule.selector);
        tool.work();
        vm.prank(address(module));
        vm.expectRevert(ToolClone.AlreadyInitialized.selector);
        tool.initialize();
    }

    function test_sharesMustAddUp() public {
        bytes memory data = abi.encode(
            KraktProjectModule.ProjectConfig(
                10_000, 0, bytes32(0), new address[](0), new uint16[](0), [uint16(5_000), 4_999, 0], ""
            )
        );
        KraktFactory.LaunchConfig memory config = _cfgFor(address(0), START_CAP, 300, data);
        config.typeId = TypeIds.PROJECT;
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        d.factory.launch(_token("SUM"), config);
    }

    // ---------------------------------------------------------------- buyback and burn

    function test_buybackBurnsAndLowersTheSupply() public {
        _buybackBurns(address(0), START_CAP, 1 ether);
    }

    function test_buybackWorksAgainstASixDecimalQuote() public {
        _buybackBurns(address(quote6), 2_800e6, 1_000e6);
    }

    function test_buybackWorksAgainstAnEighteenDecimalQuote() public {
        _buybackBurns(address(quote18), 2_800 ether, 1_000 ether);
    }

    function _buybackBurns(address quote, uint256 cap, uint256 size) private {
        (address token, KraktProjectModule module) = _project("BURN", quote, cap, 0, _only(0), 0);
        KraktBuyback tool = KraktBuyback(payable(module.tools(0)));
        _trade(token, 20, size);
        assertGt(tool.totalBurned(), 0);
        assertGt(tool.totalSpent(), 0);
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY - tool.totalBurned(), "every token bought is gone");
        assertEq(ERC20(token).balanceOf(address(tool)), 0);
    }

    function test_oneStepPerSecondAndTheNextTradesGoOn() public {
        (address token, KraktProjectModule module) = _project("SEC", address(0), START_CAP, 0, _only(0), 0);
        KraktBuyback tool = KraktBuyback(payable(module.tools(0)));
        _trade(token, 10, 1 ether);
        vm.deal(address(tool), 100 ether);
        _next();
        for (uint256 i; i < 6; ++i) _buy(token, bob, 0.1 ether);
        uint256 burned = tool.totalBurned();
        assertGt(burned, 0);
        for (uint256 i; i < 6; ++i) _buy(token, bob, 0.1 ether);
        assertEq(tool.totalBurned(), burned, "no second step in the same second");
        uint256 steps;
        for (uint256 i; i < 12; ++i) {
            _next();
            uint256 last = tool.totalBurned();
            _buy(token, bob, 0.1 ether);
            if (tool.totalBurned() > last) ++steps;
        }
        assertGe(steps, 3, "the next trades go on without waiting");
    }

    /// @dev Pushing the price any distance and holding on for 25 seconds, with trades that call both tools at the pushed price,
    /// loses money while 5% of the start cap waits in each tool. At the lowest fee it can win a part of that money, never more.
    function testFuzz_holdingAPushedPriceForSecondsLosesMoney(uint256 size, bool lowFee) public {
        size = bound(size, 0.1 ether, 60 ether);
        (address token, KraktProjectModule module) =
            _project("HOLD", address(0), START_CAP, 0, [uint16(5_000), 5_000, 0], 0);
        _trade(token, 5, 1 ether);
        if (lowFee) {
            vm.prank(creator);
            module.setFee(10);
        }
        address tool = module.tools(1);
        // Enough tokens for the largest add right away.
        uint256 waiting = START_CAP / 20;
        uint256 stock = _buy(token, alice, 5 ether);
        vm.prank(alice);
        ERC20(token).transfer(tool, stock);
        vm.deal(tool, waiting);
        vm.deal(module.tools(0), waiting);
        _skip(1 minutes);
        vm.deal(bob, 1_000 ether);
        uint256 burned = KraktBuyback(payable(module.tools(0))).totalBurned();
        uint256 added = KraktAutoLiquidity(payable(tool)).totalLiquidity();
        uint256 before = bob.balance;
        uint256 bought = _buy(token, bob, size);
        for (uint256 i; i < 25; ++i) {
            bought += _buy(token, bob, 0.01 ether);
            _next();
        }
        assertGt(KraktBuyback(payable(module.tools(0))).totalBurned(), burned, "bought at the pushed price");
        assertGt(KraktAutoLiquidity(payable(tool)).totalLiquidity(), added, "added at the pushed price");
        _sell(token, bob, bought);
        assertLt(bob.balance, lowFee ? before + 2 * waiting : before);
    }

    /// @dev Someone who buys, lets the tool buy, and sells right after, must lose money, however large the tool's budget.
    function testFuzz_tradingAroundABuybackLosesMoney(uint256 size, uint256 budget, uint256 extra) public {
        size = bound(size, 0.01 ether, 50 ether);
        budget = bound(budget, 0.01 ether, 500 ether);
        extra = bound(extra, 0, 4);
        (address token, KraktProjectModule module) = _project("SAND", address(0), START_CAP, 0, _only(0), 0);
        _trade(token, 5, 1 ether);
        vm.deal(module.tools(0), budget);
        _next();
        uint256 before = bob.balance;
        uint256 bought = _buy(token, bob, size);
        // More tiny trades give the tool every chance to run in between.
        for (uint256 i; i < extra; ++i) bought += _buy(token, bob, 0.001 ether);
        _sell(token, bob, bought);
        assertLt(bob.balance, before);
    }

    /// @dev The same with other trades of the attacker spread over several seconds, so the tool runs many times.
    function testFuzz_holdingThroughSeveralBuybacksInAPumpedPoolIsBounded(uint256 budget) public {
        budget = bound(budget, 1 ether, 100 ether);
        (address token, KraktProjectModule module) = _project("DRIFT", address(0), START_CAP, 0, _only(0), 0);
        _trade(token, 5, 1 ether);
        vm.deal(module.tools(0), budget);
        _next();
        KraktBuyback tool = KraktBuyback(payable(module.tools(0)));
        uint256 spent = tool.totalSpent();
        // A jump of far more than 1.5x: the tool may only take note of the new price in that second.
        _buy(token, bob, 20 ether);
        _buy(token, bob, 0.001 ether);
        _buy(token, bob, 0.001 ether);
        assertEq(tool.totalSpent(), spent, "the tool sits out a sudden jump");
    }

    function test_aBrokenToolNeverBlocksTrades() public {
        (address token, KraktProjectModule module) = _project("FAIL", address(0), START_CAP, 5_000, [uint16(5_000), 0, 0], 0);
        _trade(token, 5, 1 ether);
        address tool = module.tools(0);
        vm.mockCallRevert(tool, abi.encodeWithSignature("work()"), "broken");
        uint256 paid = creatorWallet.balance;
        _trade(token, 12, 1 ether);
        assertGt(creatorWallet.balance, paid, "the wallet is still paid");
        vm.clearMockedCalls();
        uint256 burned = KraktBuyback(payable(tool)).totalBurned();
        _trade(token, 6, 1 ether);
        assertGt(KraktBuyback(payable(tool)).totalBurned(), burned, "and the tool picks up again");
    }

    // ---------------------------------------------------------------- automatic liquidity

    function test_liquidityGrowsAndStays() public {
        _liquidityGrows(address(0), START_CAP, 1 ether);
    }

    function test_liquidityWorksAgainstASixDecimalQuote() public {
        _liquidityGrows(address(quote6), 2_800e6, 1_000e6);
    }

    function _liquidityGrows(address quote, uint256 cap, uint256 size) private {
        (address token, KraktProjectModule module) = _project("LIQ", quote, cap, 0, _only(1), 0);
        KraktAutoLiquidity tool = KraktAutoLiquidity(payable(module.tools(1)));
        _trade(token, 30, size);
        uint128 first = tool.totalLiquidity();
        assertGt(first, 0);
        _trade(token, 30, size);
        assertGt(tool.totalLiquidity(), first);
    }

    function testFuzz_tradingAroundAutoLiquidityLosesMoney(uint256 size, uint256 budget) public {
        size = bound(size, 0.01 ether, 50 ether);
        budget = bound(budget, 0.01 ether, 500 ether);
        _roundTripsAroundLiquidity(300, size, budget, 3);
    }

    /// @dev The worst case: a low fee, a tool with far more money than the pool, and enough rounds to reach a large add.
    function testFuzz_aLowFeeMarketIsNoEasierToTradeAround(uint256 size) public {
        size = bound(size, 0.6 ether, 3 ether); // smaller trades pay too few fees to wake the tool four times
        _roundTripsAroundLiquidity(10, size, 500 ether, 40);
    }

    function _roundTripsAroundLiquidity(uint16 fee, uint256 size, uint256 budget, uint256 rounds) private {
        (address token, KraktProjectModule module) = _project("SANDL", address(0), START_CAP, 0, _only(1), 0);
        _trade(token, 8, 1 ether);
        if (fee != 300) {
            vm.prank(creator);
            module.setFee(fee);
        }
        KraktAutoLiquidity tool = KraktAutoLiquidity(payable(module.tools(1)));
        vm.deal(address(tool), budget);
        uint128 before = tool.totalLiquidity();
        for (uint256 i; i < rounds; ++i) {
            _skip(15);
            uint256 money = bob.balance;
            uint256 bought = _buy(token, bob, size);
            bought += _buy(token, bob, 0.001 ether);
            bought += _buy(token, bob, 0.001 ether);
            _sell(token, bob, bought);
            assertLt(bob.balance, money);
            if (rounds > 3) vm.deal(bob, 100 ether);
        }
        if (rounds > 3) assertGt(tool.totalLiquidity(), before, "adds happened during the attack");
    }

    /// @dev Money anyone gives to the pool counts as fees of the tool's position. It must not stop later adds.
    function test_aDonationToThePoolDoesNotStopTheLiquidityTool() public {
        (address token, KraktProjectModule module) = _project("DON", address(0), START_CAP, 0, _only(1), 0);
        KraktAutoLiquidity tool = KraktAutoLiquidity(payable(module.tools(1)));
        _trade(token, 60, 1 ether);
        uint128 first = tool.totalLiquidity();
        assertGt(first, 0);
        Donor donor = new Donor(manager);
        vm.deal(address(donor), 10_000 ether);
        donor.donate(d.adapter.poolKey(token), 10_000 ether);
        _trade(token, 60, 1 ether);
        assertGt(tool.totalLiquidity(), first, "still adding");
    }

    /// @dev Most liquidity Uniswap v4 allows at one tick of our spacing.
    function _mostPerTick() private pure returns (uint128) {
        // The pool rounds the lowest tick down, which makes one more than the usable ones.
        return type(uint128).max / uint128(uint24((TickMath.maxUsableTick(60) - TickMath.minUsableTick(60)) / 60 + 2));
    }

    /// @dev Uses up all room at a tick with a position next to it. True when the pool took it.
    function _useUp(address token, PoolModifyLiquidityTest lp, int24 tick, int24 other) private returns (bool) {
        PoolKey memory key = d.adapter.poolKey(token);
        (uint128 used,) = StateLibrary.getTickLiquidity(manager, PoolIdLibrary.toId(key), tick);
        (int24 lower, int24 upper) = tick < other ? (tick, other) : (other, tick);
        vm.startPrank(bob);
        ERC20(token).approve(address(lp), type(uint256).max);
        bool ok;
        try lp.modifyLiquidity{value: 50 ether}(key, ModifyLiquidityParams(lower, upper, int256(uint256(_mostPerTick() - used)), 0), "") {
            ok = true;
        } catch {}
        vm.stopPrank();
        return ok;
    }

    /// @dev Anyone can use up the room at the ends of the usable range for dust. The tool must not depend on those ticks.
    function test_aStrangerCannotJamTheLiquidityTool() public {
        (address token, KraktProjectModule module) = _project("JAM", address(0), START_CAP, 0, _only(1), 0);
        KraktAutoLiquidity tool = KraktAutoLiquidity(payable(module.tools(1)));
        vm.deal(bob, 1_000 ether);
        _buy(token, bob, 5 ether);
        PoolModifyLiquidityTest lp = new PoolModifyLiquidityTest(manager);
        (int24 lowest, int24 highest) = (TickMath.minUsableTick(60), TickMath.maxUsableTick(60));
        assertTrue(_useUp(token, lp, lowest, lowest + 60), "the lowest tick is open to anyone");
        assertTrue(_useUp(token, lp, highest, highest - 60), "the highest tick is open to anyone");
        (int24 lower, int24 upper) = tool.range();
        assertFalse(_useUp(token, lp, lower, lower + 60));
        assertFalse(_useUp(token, lp, upper, upper - 60));
        _trade(token, 30, 1 ether);
        uint128 first = tool.totalLiquidity();
        assertGt(first, 0, "still adds");
        _trade(token, 30, 1 ether);
        assertGt(tool.totalLiquidity(), first, "and goes on");
    }

    /// @dev Using up either end takes more tokens than exist, or a large multiple of the launch value in the quote.
    function test_jammingTheLiquidityToolIsOutOfReach() public {
        _jamCost(address(0), START_CAP, 1_000_000);
        _jamCost(address(quote6), 2_800e6, 1_000_000);
        _jamCost(address(quote18), 2_800 ether, 200_000);
        // A quote as cheap as a new Krakt coin: the launch value is its whole supply of a billion.
        _jamCost(address(quote18), 1_000_000_000 ether, 300);
    }

    function _jamCost(address quote, uint256 cap, uint256 times) private {
        (address token, KraktProjectModule module) = _project("COST", quote, cap, 0, _only(1), 0);
        (int24 lower, int24 upper) = KraktAutoLiquidity(payable(module.tools(1))).range();
        bool tokenIs0 = d.adapter.marketLiquidity(token).tokenIsCurrency0;
        uint256 below = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(lower - 60), TickMath.getSqrtPriceAtTick(lower), _mostPerTick(), false
        );
        uint256 above = SqrtPriceMath.getAmount0Delta(
            TickMath.getSqrtPriceAtTick(upper), TickMath.getSqrtPriceAtTick(upper + 60), _mostPerTick(), false
        );
        (uint256 money, uint256 tokens) = tokenIs0 ? (below, above) : (above, below);
        assertGt(tokens, ERC20(token).totalSupply());
        assertGt(money, cap * times);
    }

    // ---------------------------------------------------------------- changing the split and the fee

    function test_aNewSplitIsPublicForTwoDaysFirst() public {
        (address token, KraktProjectModule module) = _project("SPLIT", address(0), START_CAP, 10_000, [uint16(0), 0, 0], 0);
        KraktProjectModule.Split memory split =
            KraktProjectModule.Split(0, new address[](0), new uint16[](0), [uint16(10_000), 0, 0]);
        vm.prank(alice);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.announceSplit(split);

        vm.startPrank(creator);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        module.announceSplit(split);
        _skip(48 hours - 1);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        _skip(1);
        split.toolShares = [uint16(0), 10_000, 0];
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        split.toolShares = [uint16(10_000), 0, 0];
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.startSplit(split);
        vm.startPrank(creator);
        module.startSplit(split);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        vm.expectRevert(KraktProjectModule.AnnounceFirst.selector);
        module.setRecipients(new address[](0), new uint16[](0));
        vm.expectRevert(KraktProjectModule.AnnounceFirst.selector);
        module.giveCreatorShareToHolders();
        vm.stopPrank();

        assertEq(module.recipientCount(), 1);
        assertEq(module.recipientAt(0), module.tools(0));
        _trade(token, 20, 1 ether);
        assertGt(KraktBuyback(payable(module.tools(0))).totalBurned(), 0);
    }

    function test_aToolLeftOutOfANewSplitGetsItsMoneyFirst() public {
        (address token, KraktProjectModule module) = _project("OUT", address(0), START_CAP, 5_000, [uint16(0), 5_000, 0], 0);
        address liquidity = module.tools(1);
        KraktProjectModule.Split memory split;
        split.wallets = new address[](1);
        split.walletShares = new uint16[](1);
        (split.wallets[0], split.walletShares[0]) = (alice, 10_000);
        vm.prank(creator);
        module.announceSplit(split);
        _skip(48 hours);
        _buy(token, bob, 0.05 ether);
        uint256 before = liquidity.balance;
        vm.prank(creator);
        module.startSplit(split);
        assertGt(liquidity.balance, before);
        assertEq(module.payoutOwed(liquidity), 0, "nothing is left behind");
        // A wallet left out is paid by anyone's call.
        uint256 owed = module.payoutOwed(creatorWallet);
        assertGt(owed, 0);
        before = creatorWallet.balance;
        vm.prank(carol);
        module.payWallet(creatorWallet);
        assertEq(creatorWallet.balance - before, owed);
        vm.expectRevert(KraktRewards.NothingToClaim.selector);
        module.payWallet(creatorWallet);
    }

    /// @dev Tokens sent ahead to a tool's future address do not stop the split that creates it.
    function test_aCoinSentAheadCannotStopANewTool() public {
        (address token, KraktProjectModule module) = _project("AHEAD", address(0), START_CAP, 10_000, [uint16(0), 0, 0], 0);
        _buy(token, bob, 1 ether);
        KraktProjectModule.Split memory split =
            KraktProjectModule.Split(0, new address[](0), new uint16[](0), [uint16(5_000), 5_000, 0]);
        vm.prank(creator);
        module.announceSplit(split);
        _skip(48 hours);
        for (uint256 nonce = 1; nonce < 4; ++nonce) {
            address ahead = vm.computeCreateAddress(address(module), nonce);
            vm.prank(bob);
            ERC20(token).transfer(ahead, 20_000 ether);
        }
        vm.prank(creator);
        module.startSplit(split);
        assertEq(module.tools(0), vm.computeCreateAddress(address(module), 1));
        assertTrue(RewardBase(token).leftRewards(module.tools(0)) && RewardBase(token).leftRewards(module.tools(1)));
    }

    function test_anAnnouncedSplitCanBeCancelledAndExpires() public {
        (, KraktProjectModule module) = _project("CANCEL", address(0), START_CAP, 10_000, [uint16(0), 0, 0], 0);
        KraktProjectModule.Split memory split =
            KraktProjectModule.Split(0, new address[](0), new uint16[](0), [uint16(10_000), 0, 0]);
        vm.startPrank(creator);
        module.announceSplit(split);
        module.cancelSplit();
        _skip(3 days);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        module.announceSplit(split);
        _skip(9 days + 1);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        vm.stopPrank();
    }

    /// @dev The manager trades around a buyback and an add, and moves the creator fee in between: nothing while trading, the
    /// most while the tools work. That must not pay, however large the trade and the tools' budget.
    function testFuzz_movingTheFeeAroundTheToolsLosesMoney(uint256 size, uint256 budget, bool hold) public {
        size = bound(size, 0.05 ether, 50 ether);
        budget = bound(budget, 1 ether, 500 ether);
        (address token, KraktProjectModule module) = _project("FLIP", address(0), START_CAP, 0, [uint16(5_000), 5_000, 0], 0);
        _trade(token, 5, 1 ether);
        KraktBuyback buyback = KraktBuyback(payable(module.tools(0)));
        KraktAutoLiquidity liquidity = KraktAutoLiquidity(payable(module.tools(1)));
        uint256 stock = _buy(token, alice, 5 ether);
        vm.prank(alice);
        ERC20(token).transfer(address(liquidity), stock);
        vm.deal(address(buyback), budget);
        vm.deal(address(liquidity), budget);
        _skip(1 minutes);
        vm.deal(creator, 1_000 ether);
        uint256 spent = buyback.totalSpent();
        uint256 before = creator.balance;

        vm.prank(creator);
        module.setFee(0);
        uint256 bought = _buy(token, creator, size);
        vm.prank(creator);
        module.setFee(300);
        for (uint256 i; i < 6; ++i) {
            if (hold) _next();
            bought += _buy(token, creator, 0.02 ether);
        }
        vm.prank(creator);
        module.setFee(0);
        _sell(token, creator, bought);
        assertLt(creator.balance, before);
        if (hold) assertGt(buyback.totalSpent(), spent, "the buyback ran in between");
    }
}
