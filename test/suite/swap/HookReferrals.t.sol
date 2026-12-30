// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SwapBase} from "./SwapBase.sol";

/// @dev A bare swap router for native-coin buys that passes hook data through and reports a chosen wallet as `msgSender()`.
contract DataRouter is IUnlockCallback {
    IPoolManager public immutable pm;
    address public msgSender;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    function buy(PoolKey calldata key, uint256 amountIn, bytes calldata data, address wallet) external payable returns (uint256) {
        msgSender = wallet;
        bytes memory result = pm.unlock(abi.encode(key, amountIn, data, wallet));
        msgSender = address(0);
        return abi.decode(result, (uint256));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm), "pool manager only");
        (PoolKey memory key, uint256 amountIn, bytes memory data, address wallet) = abi.decode(raw, (PoolKey, uint256, bytes, address));
        pm.sync(key.currency0);
        pm.settle{value: amountIn}();
        BalanceDelta delta = pm.swap(key, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), data);
        uint256 out = uint256(uint128(delta.amount1()));
        // The tokens go to the wallet, or to a dead address when the router reports nobody.
        pm.take(key.currency1, wallet == address(0) ? address(0xdead) : wallet, out);
        return abi.encode(out);
    }
}

/// @dev A trusted router can identify the trader. Neither a registry binding nor arbitrary hook data
///      can authorize a referral credit without a signed attribution.
contract HookReferralsTest is SwapBase {
    address internal token;
    DataRouter internal router;
    uint256 internal amount;

    function setUp() public override {
        super.setUp();
        token = _marketOf(QuoteKind.Native, 0, "HOOKREF");
        router = new DataRouter(manager);
        amount = _unitOf(QuoteKind.Native) * 5;
        vm.deal(address(this), 100 ether);
        vm.startPrank(owner);
        d.referrals.setEnabled(true);
        d.ledger.setShares(5_000, 5_000, 0, 0);
        vm.stopPrank();
        vm.prank(alice);
        d.referrals.bind(carol);
    }

    function _trade(bytes memory data, address wallet) internal returns (TradeEvent memory e) {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.recordLogs();
        router.buy{value: amount}(key, amount, data, wallet);
        e = _lastTradeEvent(vm.getRecordedLogs());
        assertTrue(e.found && e.isBuy);
    }

    function _owed(address who) internal view returns (uint256) {
        return d.ledger.quoteOwed(address(0), who);
    }

    function _trust() internal {
        vm.prank(owner);
        d.hook.setTrustedRouter(address(router), true);
    }

    function test_anUntrustedRouterCannotNameTheTrader() public {
        TradeEvent memory e = _trade("", alice);
        assertEq(e.trader, address(router), "no trusted router: the swap sender is reported");
        assertEq(e.referrer, address(0));
        assertEq(_owed(carol), 0, "alice's referrer earns nothing from a trade nobody vouched was alice's");
    }

    function test_aTrustedRouterNamesTheTraderButABindingCannotAuthorizeRewards() public {
        _trust();
        TradeEvent memory e = _trade("", alice);
        assertEq(e.trader, alice);
        assertEq(_owed(carol), 0);
        assertEq(_owed(d.ledger.treasury()), e.platformFee);
    }

    function test_hookDataNeverNamesAReferrer() public {
        _trust();
        TradeEvent memory e = _trade(abi.encode(bytes32(keccak256("referral")), bob), alice);
        assertEq(e.referrer, address(0), "the data is ignored");
        assertEq(_owed(bob), 0);
        assertEq(_owed(carol), 0, "the binding alone has no authority");
        assertEq(_owed(d.ledger.treasury()), e.platformFee);
        // A trader with no binding pays the treasury in full whatever the data says.
        uint256 before = _owed(d.ledger.treasury());
        _next();
        e = _trade(abi.encode(bytes32(keccak256("referral")), bob), makeAddr("unbound trader"));
        assertEq(_owed(bob), 0);
        assertEq(_owed(d.ledger.treasury()) - before, e.platformFee);
    }

    function test_aTrustedRouterThatReportsNobodyCreditsNobody() public {
        _trust();
        TradeEvent memory e = _trade("", address(0));
        assertEq(e.trader, address(router), "the swap sender is shown when no wallet is reported");
        assertEq(e.referrer, address(0));
        assertEq(_owed(carol), 0);
    }
}
