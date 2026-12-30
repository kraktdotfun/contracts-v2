// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {PoolTool} from "./PoolTool.sol";

/// @title KraktAutoLiquidity
/// @custom:project Krakt
/// @notice Reinvests project creator fees into a locked liquidity position around the launch price.
/// @dev A step either buys tokens with up to half the unmatched quote or adds liquidity using existing
///      balances. Unused assets remain available for subsequent steps. The tool has no removal function.
contract KraktAutoLiquidity is PoolTool {
    /// @dev How far the range reaches above the launch price, in ticks: about a billion times the price.
    int24 private constant TICKS_ABOVE = 207_240;
    /// @dev How far the range reaches below the launch price, in ticks: about a ten thousandth of the price.
    int24 private constant TICKS_BELOW = 92_100;

    /// @notice Liquidity added so far, in the pool's liquidity units.
    uint128 public totalLiquidity;

    /// @notice The tool increased its locked position.
    /// @param token Project token paired with the quote asset.
    /// @param quoteAdded Net quote paid in base units, zero for a credit.
    /// @param tokensAdded Net project tokens paid in base units, zero for a credit.
    /// @param liquidity Position increase in pool liquidity units.
    event LiquidityAdded(address indexed token, uint256 quoteAdded, uint256 tokensAdded, uint128 liquidity);

    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param marketCore_ The market registry.
    /// @param adapter_ The Uniswap v4 adapter.
    constructor(KraktMarket marketCore_, KraktLiquidity adapter_) PoolTool(marketCore_, adapter_) {}

    /// @notice Returns the position boundaries relative to the launch tick.
    /// @dev Offsets follow the token's side of the pair, round down to tick spacing and are clamped to usable
    ///      ticks. Anchoring the position to launch avoids depending on liquidity capacity at the extreme ticks.
    /// @return lower Lower tick boundary.
    /// @return upper Upper tick boundary.
    function range() public view returns (int24 lower, int24 upper) {
        int24 spacing = adapter.tickSpacing();
        KraktLiquidity.MarketLiquidity memory market = adapter.marketLiquidity(token());
        int24 above = TICKS_ABOVE / spacing * spacing;
        int24 below = TICKS_BELOW / spacing * spacing;
        // The launch position starts at the launch price, on the side its token gets more expensive.
        (lower, upper) = market.tokenIsCurrency0
            ? (market.launch.lower - below, market.launch.lower + above)
            : (market.launch.upper - above, market.launch.upper + below);
        (int24 lowest, int24 highest) = (TickMath.minUsableTick(spacing), TickMath.maxUsableTick(spacing));
        if (lower < lowest) lower = lowest;
        if (upper > highest) upper = highest;
    }

    /// @inheritdoc PoolTool
    function _step(address token_, PoolKey memory key, uint160 price) internal override {
        // Cap each increase against locked liquidity active at the sampled price.
        uint256 most = uint256(adapter.lockedLiquidityAt(token_, price)) * _stepSize(token_) / Types.BPS;
        if (most == 0) return;
        uint256 tokens = IERC20(token_).balanceOf(address(this));
        uint256 money = _quoteBalance();
        bool tokenIs0 = Currency.unwrap(key.currency0) == token_;
        (int24 lower, int24 upper) = range();
        uint128 liquidity;
        if (tokens != 0) {
            (uint256 most0, uint256 most1) = tokenIs0 ? (tokens, money) : (money, tokens);
            liquidity = LiquidityAmounts.getLiquidityForAmounts(
                price, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), most0, most1
            );
        }
        // Rebalance a small token residue unless the existing pair can fund the entire step.
        if (liquidity < most) {
            uint256 paired = tokens == 0 ? 0 : _quoteFor(tokenIs0, price, tokens);
            if (liquidity == 0 || paired * 4 < money) {
                // Only unpaired quote is available for a purchase.
                if (money > paired) _buy(token_, key, price, (money - paired) / 2);
                return;
            }
        } else {
            liquidity = uint128(most);
        }
        (BalanceDelta delta,) = poolManager.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), 0), "");
        uint256 paid0 = _settle(key.currency0, delta.amount0());
        uint256 paid1 = _settle(key.currency1, delta.amount1());
        totalLiquidity += liquidity;
        emit LiquidityAdded(token_, tokenIs0 ? paid1 : paid0, tokenIs0 ? paid0 : paid1, liquidity);
    }

    /// @dev Pays what an add costs. When somebody donated more to the position than the add costs, takes the rest instead.
    function _settle(Currency currency, int128 amount) private returns (uint256 paid) {
        if (amount > 0) {
            poolManager.take(currency, address(this), uint128(amount));
        } else {
            paid = uint128(-amount);
            _pay(currency, paid);
        }
    }

    /// @dev Value of `tokens` in the quote at `price`.
    function _quoteFor(bool tokenIs0, uint160 price, uint256 tokens) private pure returns (uint256) {
        // Two divisions by 2^96 keep the product of three large numbers inside 256 bits.
        uint256 q = 1 << 96;
        return tokenIs0 ? _mulDiv(_mulDiv(tokens, price, q), price, q) : _mulDiv(_mulDiv(tokens, q, price), q, price);
    }

    /// @dev `a * b / c`, rounded down, without overflow in between.
    function _mulDiv(uint256 a, uint256 b, uint256 c) private pure returns (uint256) {
        return Math.mulDiv(a, b, c);
    }
}
