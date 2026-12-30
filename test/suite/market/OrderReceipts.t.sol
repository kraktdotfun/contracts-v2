// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ISignatureTransfer, KraktOrders} from "../../../src/market/KraktOrders.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev Moves the coins without looking at the signature, which `Orders.fork.t.sol` tests against the real Permit2.
contract OpenPermit {
    function permitWitnessTransferFrom(
        ISignatureTransfer.PermitTransferFrom memory permit,
        ISignatureTransfer.SignatureTransferDetails calldata details,
        address from,
        bytes32,
        string calldata,
        bytes calldata
    ) external {
        ERC20(permit.permitted.token).transferFrom(from, details.to, details.requestedAmount);
    }
}

/// @dev A signed order's minimum and receipt are about the trade alone, also when the sale sets off a payment of creator fees or
///      holder rewards to the very wallet that sells.
contract OrderReceiptsTest is KraktBase {
    KraktOrders internal orders;
    address internal permit;
    address internal relay = makeAddr("relay");
    address internal seller = makeAddr("seller");
    uint256 private _nonce;

    function setUp() public override {
        super.setUp();
        permit = address(new OpenPermit());
        orders = new KraktOrders(manager, ISignatureTransfer(permit), d.marketCore);
        vm.prank(owner);
        d.hook.setTrustedRouter(address(orders), true);
        quote18.mint(seller, 1e30);
        vm.prank(seller);
        quote18.approve(permit, type(uint256).max);
    }

    /// @dev A coin the seller holds, with fees waiting that the next trade pays out to whoever gets this coin's fees.
    function _waiting(uint16 payout, uint16 reward, address payee) internal returns (address token, uint256 coins) {
        creatorWallet = payee;
        token = _launch(creator, "ORDER", _cfgFor(address(quote18), 2_800 ether, 200, _lanes(payout, reward)));
        _pastLaunchLimits();
        _buy(token, seller, 100 ether);
        coins = ERC20(token).balanceOf(seller);
        vm.prank(seller);
        ERC20(token).approve(permit, type(uint256).max);
        _buy(token, alice, 1_000 ether);
        _next();
    }

    function _order(address token, bool isBuy, uint256 amount, uint256 minimum, uint256 maxFee)
        internal
        returns (KraktOrders.Order memory)
    {
        return KraktOrders.Order(
            seller, token, address(quote18), isBuy, amount, minimum, maxFee, 0, 0, ++_nonce, vm.getBlockTimestamp() + 600
        );
    }

    /// @return reported What the contract returns and writes in its event.
    /// @return traded What the pool manager paid the seller for the trade.
    /// @return arrived What the seller's balance grew by.
    function _fill(KraktOrders.Order memory o, uint256 fee) internal returns (uint256 reported, uint256 traded, uint256 arrived) {
        ERC20 received = ERC20(o.isBuy ? o.token : o.cash);
        uint256 before = received.balanceOf(seller);
        vm.recordLogs();
        vm.prank(relay);
        reported = orders.fill(o, fee, "");
        arrived = received.balanceOf(seller) - before;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool receipt;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == KraktOrders.OrderFilled.selector) {
                (,, uint256 out, uint256 kept) = abi.decode(logs[i].data, (bool, uint256, uint256, uint256));
                assertEq(out, reported, "the receipt is the return value");
                assertEq(kept, fee);
                receipt = true;
            }
            if (
                logs[i].emitter == address(received) && logs[i].topics[0] == keccak256("Transfer(address,address,uint256)")
                    && address(uint160(uint256(logs[i].topics[1]))) == address(manager)
                    && address(uint160(uint256(logs[i].topics[2]))) == seller
            ) traded += abi.decode(logs[i].data, (uint256));
        }
        assertTrue(receipt);
    }

    function _saleWithAPayment(uint16 payout, uint16 reward, uint256 fee) private {
        (address token, uint256 coins) = _waiting(payout, reward, seller);
        (uint256 reported, uint256 traded, uint256 arrived) = _fill(_order(token, false, coins, 1, fee), fee);
        assertEq(reported, traded, "only the trade is in the receipt");
        assertGt(arrived, traded, "the setup pays the seller something else too");
        assertEq(quote18.balanceOf(relay), fee);
        assertEq(quote18.balanceOf(address(orders)) + ERC20(token).balanceOf(address(orders)), 0);
    }

    function test_aCreatorsPaymentIsNotInTheReceipt() public {
        _saleWithAPayment(10_000, 0, 0);
    }

    function test_aCreatorsPaymentIsNotInTheReceiptWithARelayFee() public {
        _saleWithAPayment(10_000, 0, 1 ether);
    }

    function test_aHoldersPaymentIsNotInTheReceipt() public {
        _saleWithAPayment(0, 10_000, 0.5 ether);
    }

    function test_aPaymentToSomeoneElseChangesNothing() public {
        (address token, uint256 coins) = _waiting(10_000, 0, makeAddr("someone else"));
        (uint256 reported, uint256 traded, uint256 arrived) = _fill(_order(token, false, coins, 1, 0), 0);
        assertEq(reported, traded);
        assertEq(arrived, traded);
    }

    /// @dev The money someone is owed anyway cannot make up for a bad price.
    function test_aPaymentDoesNotHelpASaleReachItsMinimum() public {
        (address token, uint256 coins) = _waiting(10_000, 0, seller);
        uint256 state = vm.snapshotState();
        (, uint256 traded,) = _fill(_order(token, false, coins, 1, 0), 0);
        vm.revertToState(state);

        (uint256 reported,,) = _fill(_order(token, false, coins, traded, 0), 0);
        assertEq(reported, traded, "exactly the minimum is enough");
        vm.revertToState(state);

        _sellInFront(token, ERC20(token).balanceOf(alice) / 100);
        KraktOrders.Order memory o = _order(token, false, coins, traded, 0);
        uint256 cash = quote18.balanceOf(seller);
        vm.prank(relay);
        vm.expectPartialRevert(KraktOrders.MinimumOutput.selector);
        orders.fill(o, 0, "");
        assertEq(ERC20(token).balanceOf(seller), coins, "nothing was sold");
        assertEq(quote18.balanceOf(seller), cash);
        assertEq(orders.msgSender(), address(0));
    }

    function test_aBuysReceiptIsItsCoins() public {
        (address token,) = _waiting(10_000, 0, seller);
        (uint256 reported, uint256 traded, uint256 arrived) = _fill(_order(token, true, 50 ether, 1, 1 ether), 1 ether);
        assertEq(reported, traded);
        assertEq(arrived, traded);
        assertEq(quote18.balanceOf(relay), 1 ether);
    }

    /// @dev A sale through another contract with too little gas for the automatic payment, which then still waits.
    function _sellInFront(address token, uint256 amount) private {
        bool zeroForOne = token < address(quote18);
        SwapParams memory params =
            SwapParams(zeroForOne, -int256(amount), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
        vm.startPrank(alice);
        ERC20(token).approve(address(swapper), type(uint256).max);
        swapper.swap{gas: 600_000}(d.adapter.poolKey(token), params, PoolSwapTest.TestSettings(false, false), "");
        vm.stopPrank();
    }
}
