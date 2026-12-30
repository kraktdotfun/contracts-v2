// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {EntropyUser} from "../project/EntropyUser.sol";

/// @title OrderQueue
/// @custom:project Krakt
/// @notice Delivers randomized NFT orders in purchase order, regardless of callback order.
/// @dev Answers wait behind earlier orders. An unanswered order can be cancelled after `CALL_OFF_AFTER`.
///      An answered order stays queued until a delivery attempt has enough gas to draw all its NFTs.
abstract contract OrderQueue is EntropyUser {
    /// @notice Most NFTs in one order.
    uint256 public constant MAX_PER_ORDER = 10;
    /// @notice Time, in seconds, after which an order without an answer can be called off.
    uint256 public constant CALL_OFF_AFTER = 1 days;
    /// @dev Gas for storing an answer, on top of the delivery.
    uint32 private constant ANSWER_GAS = 150_000;
    /// @dev Gas for delivering an order, on top of `GAS_PER_NFT` for each NFT.
    uint32 private constant DELIVERY_GAS = 200_000;
    /// @dev Gas for drawing one NFT.
    uint32 private constant GAS_PER_NFT = 150_000;

    /// @notice An order waiting for its NFTs.
    struct Order {
        /// @notice Who ordered and receives the NFTs.
        address buyer;
        /// @notice Number of NFTs. Zero once the order is done.
        uint32 count;
        /// @notice Unix time, in seconds, of the order.
        uint48 placedAt;
        /// @notice Whether it was bought through an early access list.
        bool early;
        /// @notice Whether the random number arrived and the order only waits for its turn.
        bool answered;
        /// @notice Purchase amount in sale currency base units, excluding the Entropy fee. Zero for coin exchanges.
        uint256 paid;
        /// @notice The random number, once it arrived.
        uint256 random;
    }

    /// @notice Orders by request.
    mapping(bytes32 request => Order) public orders;
    /// @notice NFTs ordered and not drawn yet.
    uint256 public promised;
    /// @dev Requests by position in the queue.
    mapping(uint256 position => bytes32 request) private _queue;
    /// @dev Position of the oldest open order.
    uint128 private _head;
    /// @dev Position the next order gets.
    uint128 private _tail;

    /// @notice An NFT was drawn.
    /// @param request Identifier of the queued draw request.
    /// @param buyer Account for which the queue processed this draw.
    /// @param id Identifier assigned to the draw result.
    event Drawn(bytes32 indexed request, address indexed buyer, uint256 indexed id);
    /// @notice An unanswered order was called off and its payment given back.
    /// @param request Identifier of the queued draw request.
    event CalledOff(bytes32 indexed request);

    /// @notice The number is zero, above a limit or more than are left.
    error InvalidCount();
    /// @notice The order does not exist, is done, or can still be answered.
    error OrderNotOpen();

    /// @notice Processes answered orders from the head of the queue. Anyone may call.
    /// @dev Stops at the first unanswered order or when the gas budget is too low to continue.
    function deliver() external {
        _deliverReady();
    }

    /// @dev Whether every order is done.
    function _queueEmpty() internal view returns (bool) {
        return _head == _tail;
    }

    /// @dev Reserves supply for the caller and resumes delivery of earlier orders.
    /// @param request Provider and sequence key returned by `_askRandomness`.
    /// @param count Number of NFTs reserved.
    /// @param paid Purchase amount excluding the Entropy fee.
    /// @param early Whether the purchase counts toward the early access allocation.
    function _enqueue(bytes32 request, uint256 count, uint256 paid, bool early) internal {
        promised += count;
        orders[request] = Order(msg.sender, uint32(count), uint48(block.timestamp), early, false, paid, 0);
        _queue[_tail++] = request;
        // Carries on with orders that wait because an earlier call ran low on gas.
        _deliverReady();
    }

    /// @dev Removes an unanswered order once its timeout expires. The derived contract handles the refund.
    /// @param request Key of the order to cancel.
    /// @return o Removed order, including its original buyer and payment.
    function _dequeue(bytes32 request) internal returns (Order memory o) {
        o = orders[request];
        if (o.count == 0 || o.answered || block.timestamp < o.placedAt + CALL_OFF_AFTER) revert OrderNotOpen();
        delete orders[request];
        promised -= o.count;
        emit CalledOff(request);
        _deliverReady();
    }

    /// @inheritdoc EntropyUser
    function _useRandomness(bytes32 request, uint256 random) internal override {
        Order storage o = orders[request];
        if (o.count == 0 || o.answered) return;
        (o.answered, o.random) = (true, random);
        _deliverReady();
    }

    /// @dev Delivers from the front of the queue until an order has no answer yet or the gas runs low.
    function _deliverReady() private {
        (uint256 head, uint256 tail) = (_head, _tail);
        for (; head < tail; ++head) {
            bytes32 request = _queue[head];
            Order memory o = orders[request];
            // Cancelled orders leave empty queue entries.
            if (o.count != 0) {
                if (!o.answered || gasleft() < _deliveryGas(o.count)) break;
                delete orders[request];
                promised -= o.count;
                _handOver(request, o);
            } else if (gasleft() < DELIVERY_GAS) {
                break;
            }
            delete _queue[head];
        }
        _head = uint128(head);
    }

    /// @dev Gives an order its NFTs. Must not call the buyer.
    function _handOver(bytes32 request, Order memory o) internal virtual;

    /// @dev The random number of the NFT at `index` of an order.
    function _pick(Order memory o, uint256 index) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(o.random, index)));
    }

    /// @dev Gas to ask for with an order of `count` NFTs.
    function _orderGas(uint256 count) internal pure returns (uint32) {
        return count > MAX_PER_ORDER ? 0 : ANSWER_GAS + _deliveryGas(uint32(count));
    }

    /// @dev Gas that must be left to deliver an order of `count` NFTs.
    function _deliveryGas(uint32 count) private pure returns (uint32) {
        return DELIVERY_GAS + GAS_PER_NFT * count;
    }
}
