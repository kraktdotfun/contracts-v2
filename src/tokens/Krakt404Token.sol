// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktToken} from "./KraktToken.sol";
import {Krakt404Cards} from "../nft/Krakt404Cards.sol";

/// @title Krakt404Token
/// @custom:project Krakt
/// @notice Links whole units of an ERC-20 balance to wallet-specific sealed cards.
/// @dev Once the card unit is set, balance changes that cross a whole-unit boundary notify the cards
///      contract after ERC-20 accounting. The pool manager and router are excluded from these counts.
contract Krakt404Token is KraktToken {
    /// @notice The sealed cards of this coin.
    Krakt404Cards public cards;
    /// @notice Coins for one card, in token base units. Zero until the launch has set it.
    uint96 public unit;

    /// @notice Only the coin's cards may set the unit, and only once.
    error NotAllowed();

    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param factory_ The launch factory.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    constructor(address factory_, address adapter_, address poolManager_, address hook_, address feeLedger_, address router_)
        KraktToken(factory_, adapter_, poolManager_, hook_, feeLedger_, router_)
    {}

    /// @notice Initializes a new clone, binds its cards and mints the initial supply.
    /// @param recipient Account receiving the initial supply.
    /// @param supply Initial mint in token base units.
    /// @param cards_ Card clone associated with this token.
    function initialize(address recipient, uint256 supply, Krakt404Cards cards_) external initializer {
        cards = cards_;
        _mint(recipient, supply);
        __RewardBase_init();
    }

    /// @notice Sets the nonzero token amount represented by a sealed card. Only the card clone may call once.
    /// @param coins Amount in token base units.
    function setUnit(uint96 coins) external {
        if (msg.sender != address(cards) || unit != 0 || coins == 0) revert NotAllowed();
        unit = coins;
    }

    /// @dev Derives pre-transfer whole-unit balances from post-transfer balances and the transfer amount.
    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        (Krakt404Cards cards_, uint256 coins) = (cards, unit);
        if (coins == 0 || from == to) return;
        (uint256 fromHad, uint256 fromHas, uint256 toHad, uint256 toHas) = (0, 0, 0, 0);
        if (from != address(0) && from != poolManager && from != router) {
            uint256 balance = balanceOf(from);
            (fromHad, fromHas) = ((balance + value) / coins, balance / coins);
        }
        if (to != address(0) && to != poolManager && to != router) {
            uint256 balance = balanceOf(to);
            (toHad, toHas) = ((balance - value) / coins, balance / coins);
        }
        if (fromHad != fromHas || toHad != toHas) cards_.moved(from, fromHad, fromHas, to, toHad, toHas);
    }
}
