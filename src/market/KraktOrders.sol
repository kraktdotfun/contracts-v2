// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "./KraktLiquidity.sol";

/// @title ISignatureTransfer
/// @custom:project Krakt
/// @notice Permit2 witness transfer interface for signed trade orders.
interface ISignatureTransfer {
    /// @notice Token and spending limit authorized by the signer.
    struct TokenPermissions {
        /// @notice ERC-20 input token.
        address token;
        /// @notice Maximum transfer in token base units.
        uint256 amount;
    }

    /// @notice Single-use transfer authorization bound to an order by its witness.
    struct PermitTransferFrom {
        /// @notice Approved token and spending limit.
        TokenPermissions permitted;
        /// @notice Single-use nonce for the signer.
        uint256 nonce;
        /// @notice Unix time, in seconds, after which it is void.
        uint256 deadline;
    }

    /// @notice Transfer destination and requested input.
    struct SignatureTransferDetails {
        /// @notice Address receiving the tokens.
        address to;
        /// @notice Requested transfer in token base units.
        uint256 requestedAmount;
    }

    /// @notice Moves tokens of `owner` with their signature over the permission and `witness`.
    /// @param permit Permit2 token allowance, nonce and signature deadline.
    /// @param details The receiver and the amount.
    /// @param owner Token owner authorizing the transfer and the order witness.
    /// @param witness Hash of the order.
    /// @param witnessTypeString EIP-712 type of the order.
    /// @param signature Owner signature authorizing the Permit2 transfer and its witness.
    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata details,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;
}

/// @title KraktOrders
/// @custom:project Krakt
/// @notice Executes signed buys and sells through a relayer that pays transaction gas.
/// @dev Anyone can relay an order. Permit2 transfers the input directly to the pool manager. A hookless
/// pool bridges the cash asset and market quote when they differ. The signer receives the net output
/// and caps the relay fee. Invalidate the Permit2 nonce to cancel an outstanding order.
contract KraktOrders is IUnlockCallback {
    /// @notice Trade instructions covered by the Permit2 witness.
    struct Order {
        /// @notice Signer and recipient of the net trade output.
        address trader;
        /// @notice Krakt market token to buy or sell.
        address token;
        /// @notice ERC-20 used to fund a buy or receive sale proceeds. Native ETH is unsupported.
        address cash;
        /// @notice True for a buy, false for a sale.
        bool isBuy;
        /// @notice Cash for a buy, coins for a sale, in base units.
        uint256 amountIn;
        /// @notice Minimum net output for the trader in base units. Must be positive.
        uint256 minOut;
        /// @notice Maximum relayer payment in cash base units.
        uint256 maxRelayFee;
        /// @notice Fee of the public pool between cash and the quote. Unused when cash is the quote.
        uint24 bridgeFee;
        /// @notice Tick spacing of that pool.
        int24 bridgeSpacing;
        /// @notice Permit2 unordered nonce consumed on execution.
        uint256 nonce;
        /// @notice Unix time, in seconds, after which the order is void.
        uint256 deadline;
    }

    /// @notice EIP-712 type hash of an order.
    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "KraktOrder(address trader,address token,address cash,bool isBuy,uint256 amountIn,uint256 minOut,uint256 maxRelayFee,uint24 bridgeFee,int24 bridgeSpacing,uint256 nonce,uint256 deadline)"
    );
    /// @notice EIP-712 witness type, as Permit2 expects it.
    string public constant WITNESS_TYPE =
        "KraktOrder witness)KraktOrder(address trader,address token,address cash,bool isBuy,uint256 amountIn,uint256 minOut,uint256 maxRelayFee,uint24 bridgeFee,int24 bridgeSpacing,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)";

    /// @notice The Uniswap v4 pool manager.
    IPoolManager public immutable poolManager;
    /// @notice The Permit2 contract.
    ISignatureTransfer public immutable permit2;
    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @dev Transient storage slot of the signer of the order being filled.
    uint256 private constant TRADER_SLOT = uint256(keccak256("krakt.orders.trader"));

    /// @notice An order was filled.
    /// @param trader Wallet that authorized the filled order.
    /// @param token Market token traded.
    /// @param relayer Account that submitted the signed order.
    /// @param isBuy True for a buy.
    /// @param amountIn Amount taken from the trader.
    /// @param amountOut Net output credited to the trade, excluding concurrent reward payments.
    /// @param relayFee Cash paid to the relayer in base units.
    event OrderFilled(
        address indexed trader,
        address indexed token,
        address indexed relayer,
        bool isBuy,
        uint256 amountIn,
        uint256 amountOut,
        uint256 relayFee
    );

    /// @notice The order is malformed, asks for too large a fee, or cannot be filled in full.
    error InvalidOrder();
    /// @notice The net output falls below the signed minimum.
    /// @param actual Net output in base units.
    /// @param minimum Signed minimum output in base units.
    error MinimumOutput(uint256 actual, uint256 minimum);
    /// @notice The callback did not originate from the pool manager during an active order.
    error Unauthorized();
    /// @notice Another order is being filled.
    error Busy();

    /// @notice Binds the immutable pool manager, Permit2 and market registry.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param permit2_ The Permit2 contract.
    /// @param marketCore_ The market registry.
    constructor(IPoolManager poolManager_, ISignatureTransfer permit2_, KraktMarket marketCore_) {
        (poolManager, permit2, marketCore) = (poolManager_, permit2_, marketCore_);
    }

    /// @notice The wallet whose order is being filled. The hook records the trade under it.
    /// @return The signer, or zero outside a fill.
    function msgSender() external view returns (address) {
        return _trader();
    }

    /// @notice Hash of an order, signed as Permit2's witness.
    /// @param order Trade terms committed to by the Permit2 witness.
    /// @return Struct hash used as the Permit2 witness.
    function orderHash(Order calldata order) external pure returns (bytes32) {
        return keccak256(abi.encode(ORDER_TYPEHASH, order));
    }

    /// @notice Executes a signed order and pays the relayer in the order's cash asset.
    /// @dev Output is capped at the lesser of the pool settlement and the trader's balance increase,
    /// so concurrent reward payments cannot compensate for a short swap.
    /// @param order Trade terms authorized by the signer.
    /// @param relayFee Cash the caller keeps, up to `order.maxRelayFee`.
    /// @param signature The trader's Permit2 signature with `orderHash(order)` as the witness.
    /// @return out Net output in base units after the relay fee and any measured transfer loss.
    function fill(Order calldata order, uint256 relayFee, bytes calldata signature) external returns (uint256 out) {
        if (_trader() != address(0)) revert Busy();
        if (
            order.trader == address(0) || order.cash == address(0) || order.minOut == 0 || order.amountIn == 0
                || order.amountIn > uint128(type(int128).max) || relayFee > order.maxRelayFee || (order.isBuy && relayFee >= order.amountIn)
        ) revert InvalidOrder();
        (address quote, address adapter, uint64 launchedAt) = marketCore.tradeRoute(order.token);
        if (launchedAt == 0) revert InvalidOrder();

        _setTrader(order.trader);
        address received = order.isBuy ? order.token : order.cash;
        uint256 before = IERC20(received).balanceOf(order.trader);
        out = abi.decode(
            poolManager.unlock(abi.encode(order, relayFee, msg.sender, quote, KraktLiquidity(adapter).poolKey(order.token), signature)),
            (uint256)
        );
        // A coin that takes a fee on transfers delivers less than the trade gave.
        uint256 arrived = IERC20(received).balanceOf(order.trader) - before;
        if (arrived < out) out = arrived;
        if (out < order.minOut) revert MinimumOutput(out, order.minOut);
        _setTrader(address(0));
        emit OrderFilled(order.trader, order.token, msg.sender, order.isBuy, order.amountIn, out, relayFee);
    }

    /// @notice Settles the active order using a Permit2 witness transfer to the pool manager.
    /// @dev Only the pool manager can call during a fill. Any residual credit prevents unlock settlement.
    /// @param data ABI-encoded order, relay fee, relayer, market quote, pool key and signature.
    /// @return ABI-encoded trade output after deducting the relay fee, before any output transfer tax.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || _trader() == address(0)) revert Unauthorized();
        (Order memory order, uint256 relayFee, address relayer, address quote, PoolKey memory market, bytes memory signature) =
            abi.decode(data, (Order, uint256, address, address, PoolKey, bytes));
        address input = order.isBuy ? order.cash : order.token;
        poolManager.sync(Currency.wrap(input));
        permit2.permitWitnessTransferFrom(
            ISignatureTransfer.PermitTransferFrom(ISignatureTransfer.TokenPermissions(input, order.amountIn), order.nonce, order.deadline),
            ISignatureTransfer.SignatureTransferDetails(address(poolManager), order.amountIn),
            order.trader,
            keccak256(abi.encode(ORDER_TYPEHASH, order)),
            WITNESS_TYPE,
            signature
        );
        if (poolManager.settle() != order.amountIn) revert InvalidOrder();

        PoolKey memory bridge;
        bool bridged = order.cash != quote;
        if (bridged) {
            (address a, address b) = order.cash < quote ? (order.cash, quote) : (quote, order.cash);
            bridge = PoolKey(Currency.wrap(a), Currency.wrap(b), order.bridgeFee, order.bridgeSpacing, IHooks(address(0)));
        }
        Currency cash = Currency.wrap(order.cash);
        uint256 amount = order.amountIn;
        if (order.isBuy) {
            if (relayFee != 0) poolManager.take(cash, relayer, relayFee);
            amount -= relayFee;
            if (bridged) amount = _swap(bridge, order.cash, amount);
            amount = _swap(market, quote, amount);
            poolManager.take(Currency.wrap(order.token), order.trader, amount);
        } else {
            amount = _swap(market, order.token, amount);
            if (bridged) amount = _swap(bridge, quote, amount);
            if (relayFee >= amount) revert InvalidOrder();
            if (relayFee != 0) poolManager.take(cash, relayer, relayFee);
            amount -= relayFee;
            poolManager.take(cash, order.trader, amount);
        }
        return abi.encode(amount);
    }

    /// @dev Signer of the order being filled, or zero.
    function _trader() private view returns (address trader) {
        uint256 slot = TRADER_SLOT;
        assembly ("memory-safe") {
            trader := tload(slot)
        }
    }

    /// @dev Sets the signer of the order being filled.
    function _setTrader(address trader) private {
        uint256 slot = TRADER_SLOT;
        assembly ("memory-safe") {
            tstore(slot, trader)
        }
    }

    /// @dev Sells exactly `amountIn` of `input` in a pool and returns the output, still held by the pool manager.
    function _swap(PoolKey memory key, address input, uint256 amountIn) private returns (uint256) {
        bool zeroForOne = Currency.unwrap(key.currency0) == input;
        BalanceDelta delta = poolManager.swap(
            key, SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), ""
        );
        int128 out = zeroForOne ? delta.amount1() : delta.amount0();
        if (out <= 0) revert InvalidOrder();
        return uint256(uint128(out));
    }
}
