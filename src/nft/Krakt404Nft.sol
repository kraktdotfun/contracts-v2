// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {IEntropy} from "../project/EntropyUser.sol";
import {Krakt404Token} from "../tokens/Krakt404Token.sol";
import {KraktCoinNft} from "./KraktCoinNft.sol";

/// @title Krakt404Nft
/// @custom:project Krakt
/// @notice Exchanges whole 404 token units for randomly drawn NFTs under the collection's backing policy.
/// @dev Moving tokens to this controller reduces the wallet's card count. `KraktCoinNft` handles the draw,
/// reward accounting and redemption when enabled.
contract Krakt404Nft is KraktCoinNft {
    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param marketCore_ The market registry.
    /// @param entropy_ The Pyth Entropy v2 contract, or zero.
    constructor(KraktMarket marketCore_, IEntropy entropy_) KraktCoinNft(marketCore_, entropy_) {}

    /// @inheritdoc KraktCoinNft
    function initialize(bytes calldata data) public override {
        super.initialize(data);
        // The coins of all NFTs fit into the total supply, far below the limit of 96 bits.
        Krakt404Token(token()).cards().open(collection, uint96(rules.coinsPerNft));
    }

    /// @notice Orders random NFTs using an ERC-2612 permit for the backing tokens.
    /// @dev Send exactly `orderFee(count)` wei. A failed permit is tolerated if an existing allowance covers
    /// `count * coinsPerNft` token units. Delivery follows the Entropy callback in queue order.
    /// @param count Number of cards, from one to `MAX_PER_ORDER`.
    /// @param deadline Permit expiry as a Unix timestamp in seconds.
    /// @param v Signature recovery identifier.
    /// @param r Signature r component.
    /// @param s Signature s component.
    /// @return request Entropy request key.
    function keep(uint256 count, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external payable nonReentrant returns (bytes32 request) {
        if (count == 0 || count > MAX_PER_ORDER) revert InvalidCount();
        // A permit submitted separately may already have established the required allowance.
        try IERC20Permit(token()).permit(msg.sender, address(this), count * rules.coinsPerNft, deadline, v, r, s) {} catch {}
        return _order(count);
    }
}
