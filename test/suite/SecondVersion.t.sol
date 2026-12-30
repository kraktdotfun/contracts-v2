// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFactory} from "../../src/core/KraktFactory.sol";
import {KraktRouter} from "../../src/market/KraktRouter.sol";
import {KraktRewards} from "../../src/modules/KraktRewards.sol";
import {RewardBase} from "../../src/tokens/RewardBase.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev What the second version changes for every launch type: sellers get paid, rewards cannot get stuck in a paired
///      market, nobody but the creator buys in the launch second, and signed orders.
contract SecondVersionTest is KraktBase {
    address internal signer;
    uint256 internal signerKey;

    function setUp() public override {
        super.setUp();
        (signer, signerKey) = makeAddrAndKey("signer");
    }

    // ---------------------------------------------------------------- sellers are paid

    function test_aHolderWhoSoldOutIsStillPaidByTheTrades() public {
        address token = _launchLanes("SOLD", 0, 10_000);
        uint256 held = _buy(token, alice, 2 ether);
        for (uint256 i; i < 3; ++i) {
            _next();
            uint256 got = _buy(token, bob, 5 ether);
            _next();
            _sell(token, bob, got);
        }
        d.ledger.flushProjectFees(token);
        _next();
        // A plain transfer, because a sale through the pool pays rewards itself.
        vm.prank(alice);
        ERC20(token).transfer(carol, held);
        KraktRewards module = _module(token);
        uint256 owed = RewardBase(token).withdrawable(0, alice);
        assertGe(owed, module.minPayout(), "still owed an automatic payment after selling everything");
        assertTrue(RewardBase(token).holderIndexPlusOne(alice) != 0, "and still on the list");
        uint256 before = alice.balance;
        for (uint256 i; i < 12; ++i) {
            _next();
            _buy(token, bob, 1 ether);
        }
        assertGe(alice.balance - before, owed, "paid by other people's trades");
        assertEq(RewardBase(token).holderIndexPlusOne(alice), 0, "then taken off the list");
    }

    function test_payHolderPaysOnlyTheHolder() public {
        address token = _launchLanes("PAYH", 0, 10_000);
        _buy(token, alice, 2 ether);
        _next();
        _buy(token, bob, 0.02 ether);
        KraktRewards module = _module(token);
        d.ledger.flushProjectFees(token);
        uint256 owed = RewardBase(token).withdrawable(0, alice);
        assertGt(owed, 0);
        uint256 aliceBefore = alice.balance;
        uint256 carolBefore = carol.balance;
        vm.prank(carol);
        uint256 paid = module.payHolder(alice);
        assertEq(alice.balance - aliceBefore, paid);
        assertGe(paid, owed);
        assertEq(carol.balance, carolBefore);
        vm.expectRevert(KraktRewards.NothingToClaim.selector);
        module.payHolder(alice);
    }

    // ---------------------------------------------------------------- rewards of a paired coin

    function test_aMarketPairedWithARewardCoinNeverHoldsUpItsRewards() public {
        address coin = _launchLanes("COIN", 0, 10_000);
        _buy(coin, alice, 5 ether);
        address paired = _launch(creator, "PAIR", _cfgFor(coin, 10_000_000 ether, 200, _lanes(10_000, 0)));
        _pastLaunchLimits();
        address module = d.marketCore.market(paired).module;
        assertTrue(RewardBase(coin).leftRewards(module));
        uint256 eligible = RewardBase(coin).eligibleSupply();
        _buy(paired, alice, 1_000_000 ether);
        d.ledger.flushProjectFees(paired);
        assertGt(ERC20(coin).balanceOf(module), 0, "the module holds the coin");
        assertEq(RewardBase(coin).withdrawable(0, module), 0);
        assertLt(RewardBase(coin).eligibleSupply(), eligible, "and its share goes to the real holders");
    }

    function test_leavingRewardsWithABalanceKeepsWhatWasEarned() public {
        address token = _launchLanes("LEAVE", 0, 10_000);
        uint256 held = _buy(token, alice, 1 ether);
        _next();
        uint256 other = _buy(token, bob, 0.02 ether);
        d.ledger.flushProjectFees(token);
        _next();
        uint256 owed = RewardBase(token).withdrawable(0, alice);
        assertGt(owed, 0);
        vm.prank(alice);
        RewardBase(token).leaveRewards();
        assertTrue(RewardBase(token).leftRewards(alice));
        assertEq(RewardBase(token).withdrawable(0, alice), owed, "earned before leaving");
        assertEq(RewardBase(token).eligibleSupply(), other, "its balance counts for nothing from now on");
        _buy(token, bob, 1 ether);
        d.ledger.flushProjectFees(token);
        assertEq(RewardBase(token).withdrawable(0, alice), owed);
        _next();
        vm.prank(alice);
        ERC20(token).transfer(carol, held);
        assertEq(RewardBase(token).eligibleSupply(), ERC20(token).balanceOf(bob) + held);
        assertEq(RewardBase(token).withdrawable(0, alice), owed);
    }

    /// @dev Tokens borrowed for one transaction must not take rewards out by leaving with them.
    function test_leavingWithTokensOfThisMomentEarnsNothing() public {
        address token = _launchLanes("FLASH", 0, 10_000);
        uint256 held = _buy(token, bob, 2 ether);
        _next();
        vm.prank(bob);
        ERC20(token).transfer(alice, held);
        _buy(token, carol, 1 ether);
        d.ledger.flushProjectFees(token);
        vm.startPrank(alice);
        RewardBase(token).leaveRewards();
        ERC20(token).transfer(bob, held);
        vm.stopPrank();
        _next();
        assertLe(RewardBase(token).withdrawable(0, alice), 1);
    }

    /// @dev Whoever sends a little of a coin to the next module's address cannot stop a launch paired with it.
    function test_aCoinSentAheadCannotStopAPairedLaunch() public {
        address coin = _launchLanes("AHEAD", 0, 10_000);
        _buy(coin, alice, 1 ether);
        address next = _nextModule(coin);
        vm.prank(alice);
        ERC20(coin).transfer(next, 20_000 ether);
        assertTrue(RewardBase(coin).holderIndexPlusOne(next) != 0, "listed before it exists");
        address paired = _launch(creator, "PAIR", _cfgFor(coin, 10_000_000 ether, 200, _lanes(10_000, 0)));
        assertEq(d.marketCore.market(paired).module, next);
        assertTrue(RewardBase(coin).leftRewards(next));
    }

    /// @dev Where the factory will create the next paired market's module: found by launching once and undoing it.
    function _nextModule(address coin) private returns (address module) {
        uint256 state = vm.snapshotState();
        address paired = _launch(creator, "PAIR", _cfgFor(coin, 10_000_000 ether, 200, _lanes(10_000, 0)));
        module = d.marketCore.market(paired).module;
        vm.revertToState(state);
    }

    // ---------------------------------------------------------------- the launch second

    function test_onlyTheLaunchTransactionBuysInTheLaunchSecond() public {
        vm.prank(creator);
        (address token,, uint256 out) = d.router.launchAndBuy{value: 1 ether}(
            _token("SNIPE"), _cfg(100, _lanes(10_000, 0)), 1 ether, 1, block.timestamp, address(0)
        );
        assertEq(ERC20(token).balanceOf(creator), out);
        vm.prank(bob);
        vm.expectRevert();
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, bob, block.timestamp, address(0));
        // Through any other swap contract too.
        vm.expectRevert();
        this.swapBuy(token, bob, 1 ether);
        // Selling is always open.
        _sell(token, creator, out / 2);
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(_buy(token, bob, 1 ether), 0, "open to everyone one second later");
    }

    function swapBuy(address token, address who, uint256 amount) external {
        _swapBuy(token, who, amount);
    }

    // ---------------------------------------------------------------- signed orders

    function test_someoneElsePaysForASignedLaunch() public {
        KraktFactory.TokenConfig memory tokenConfig = _token("SIGN");
        KraktFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        KraktRouter.LaunchOrder memory order = KraktRouter.LaunchOrder(signer, 1 ether, 1, address(0), 7, block.timestamp + 60);
        bytes memory signature = _sign(d.router.launchOrderDigest(tokenConfig, config, order));

        // The payer cannot change what was signed.
        config.projectFeeBps = 90;
        vm.prank(bob);
        vm.expectRevert(KraktRouter.InvalidOrder.selector);
        d.router.launchAndBuyFor{value: 1 ether}(tokenConfig, config, order, signature);
        config.projectFeeBps = 100;

        vm.prank(bob);
        (address token,, uint256 out) = d.router.launchAndBuyFor{value: 1 ether}(tokenConfig, config, order, signature);
        assertEq(d.marketCore.market(token).creator, signer);
        assertEq(ERC20(token).balanceOf(signer), out);
        assertEq(ERC20(token).balanceOf(bob), 0);

        vm.prank(bob);
        vm.expectRevert(KraktRouter.InvalidOrder.selector);
        d.router.launchAndBuyFor{value: 1 ether}(tokenConfig, config, order, signature);
    }

    /// @dev A creator who signs a launch without a first buy leaves no cheap buy to whoever submits it.
    function test_theSubmitterOfASignedLaunchCannotBuyFirst() public {
        KraktFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        KraktRouter.LaunchOrder memory order = KraktRouter.LaunchOrder(signer, 0, 0, address(0), 8, block.timestamp + 60);
        bytes memory signature = _sign(d.router.launchOrderDigest(_token("NOBUY"), config, order));
        vm.startPrank(bob);
        (address token,,) = d.router.launchAndBuyFor(_token("NOBUY"), config, order, signature);
        vm.expectRevert();
        d.router.buyExactInput{value: 1 ether}(token, 1 ether, 1, bob, block.timestamp, address(0));
        vm.expectRevert();
        d.hook.closeLaunchBuy();
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(_buy(token, bob, 1 ether), 0);
    }

    function test_someoneElsePaysForASignedBuy() public {
        address token = _launchPlain("BUYF");
        KraktRouter.BuyOrder memory order = KraktRouter.BuyOrder(signer, token, 1 ether, 1, address(0), 1, block.timestamp + 60);
        bytes memory signature = _sign(d.router.buyOrderDigest(order));
        order.minTokensOut = 0;
        vm.prank(bob);
        vm.expectRevert(KraktRouter.InvalidOrder.selector);
        d.router.buyFor{value: 1 ether}(order, signature);
        order.minTokensOut = 1;
        vm.prank(bob);
        (, uint256 out) = d.router.buyFor{value: 1 ether}(order, signature);
        assertEq(ERC20(token).balanceOf(signer), out);
        vm.prank(bob);
        vm.expectRevert(KraktRouter.InvalidOrder.selector);
        d.router.buyFor{value: 1 ether}(order, signature);
    }

    function test_ordersExpireAndCanBeCancelled() public {
        address token = _launchPlain("CANC");
        KraktRouter.BuyOrder memory order = KraktRouter.BuyOrder(signer, token, 1 ether, 1, address(0), 5, block.timestamp + 60);
        bytes memory signature = _sign(d.router.buyOrderDigest(order));
        uint256[] memory nonces = new uint256[](1);
        nonces[0] = 5;
        vm.prank(signer);
        d.router.cancelOrders(nonces);
        vm.prank(bob);
        vm.expectRevert(KraktRouter.InvalidOrder.selector);
        d.router.buyFor{value: 1 ether}(order, signature);
        order.nonce = 6;
        signature = _sign(d.router.buyOrderDigest(order));
        _skip(61);
        vm.prank(bob);
        vm.expectRevert(KraktRouter.Expired.selector);
        d.router.buyFor{value: 1 ether}(order, signature);
    }

    function _sign(bytes32 digest) private view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        return abi.encodePacked(r, s, v);
    }
}
