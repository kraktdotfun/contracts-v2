// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {PoolTool} from "./PoolTool.sol";

/// @title KraktBuyback
/// @custom:project Krakt
/// @notice Uses project creator fees to buy and burn that project's token.
/// @dev The fee module schedules purchases during trades. Every successful purchase burns its full output
///      in the same transaction. `PoolTool` determines the maximum input from the project's locked liquidity.
contract KraktBuyback is PoolTool {
    /// @notice All quote spent so far, in quote base units.
    uint128 public totalSpent;
    /// @notice All tokens burned so far, in token base units.
    uint128 public totalBurned;

    /// @notice A project token purchase and burn completed.
    /// @param token Project token whose supply decreased.
    /// @param quoteSpent Gross input including fees, in quote base units.
    /// @param tokensBurned Burned output in project token base units.
    event BoughtAndBurned(address indexed token, uint256 quoteSpent, uint256 tokensBurned);

    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param marketCore_ The market registry.
    /// @param adapter_ The Uniswap v4 adapter.
    constructor(KraktMarket marketCore_, KraktLiquidity adapter_) PoolTool(marketCore_, adapter_) {}

    /// @inheritdoc PoolTool
    function _step(address token_, PoolKey memory key, uint160 price) internal override {
        (uint256 spent, uint256 bought) = _buy(token_, key, price, _quoteBalance());
        if (bought == 0) return;
        ERC20Burnable(token_).burn(bought);
        totalSpent += uint128(spent);
        totalBurned += uint128(bought);
        emit BoughtAndBurned(token_, spent, bought);
    }
}
