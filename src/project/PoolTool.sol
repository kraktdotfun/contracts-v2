// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CurrencyReserves} from "@uniswap/v4-core/src/libraries/CurrencyReserves.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title IWorkTool
/// @custom:project Krakt
/// @notice Interface for project tools scheduled by a market's fee module during trades.
interface IWorkTool {
    /// @notice Takes one bounded step. The market's fee module only, while the pool manager is unlocked.
    /// @return more True when money is left for a later step.
    function work() external returns (bool more);

    /// @notice Whether the tool holds enough money for a step.
    /// @return True when `work` may make progress, now or in a later second.
    function hasWork() external view returns (bool);
}

/// @title ToolClone
/// @custom:project Krakt
/// @notice Reads immutable market settings from the data appended to each tool clone's runtime code.
abstract contract ToolClone {
    /// @notice A caller other than the market's fee module calls a module-only function.
    error NotModule();
    /// @notice The tool is set up a second time, or on the implementation.
    error AlreadyInitialized();

    /// @dev Set on the implementation by the constructor and on a clone by its set-up.
    bool internal _initialized;

    /// @notice Restricts execution to the market's fee module.
    modifier onlyModule() {
        if (msg.sender != module()) revert NotModule();
        _;
    }

    /// @notice Prevents initialization of the implementation while leaving each clone independently initializable.
    constructor() {
        _initialized = true;
    }

    /// @notice The market's token.
    /// @return The token.
    function token() public view returns (address) {
        return address(uint160(_arg(0)));
    }

    /// @notice The market's quote. Zero means native ETH.
    /// @return Market quote token or zero for native ETH.
    function quote() public view returns (address) {
        return address(uint160(_arg(1)));
    }

    /// @notice The market's fee module, which pays the tool.
    /// @return The module.
    function module() public view returns (address) {
        return address(uint160(_arg(2)));
    }

    /// @notice Smallest amount the tool acts on, in quote base units.
    /// @return The minimum.
    function minimum() public view returns (uint256) {
        return _arg(3);
    }

    /// @dev One word of the settings, which sit right after the 45 bytes of the proxy's own code.
    function _arg(uint256 index) private view returns (uint256 word) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0, add(0x2d, shl(5, index)), 0x20)
            word := mload(0)
        }
    }

    /// @dev Opts this tool out of holder rewards when the asset is a registered Krakt token.
    function _leaveRewards(KraktMarket marketCore, address asset) internal {
        if (asset != address(0) && marketCore.market(asset).token != address(0)) RewardBase(asset).leaveRewards();
    }

    /// @dev The tool's balance of the quote.
    function _quoteBalance() internal view returns (uint256) {
        address quote_ = quote();
        return quote_ == address(0) ? address(this).balance : IERC20(quote_).balanceOf(address(this));
    }

    /// @notice Accepts native ETH for tools funded in ETH.
    receive() external payable {}
}

/// @title PoolTool
/// @custom:project Krakt
/// @notice Executes bounded project buybacks or liquidity additions during market trades.
/// @dev Each clone samples at most once per block timestamp. The first sample and any sample outside the
///      drift bound update the reference price without executing a step. A pending pool manager settlement
///      also defers execution. Only locked liquidity counts toward step sizing, so temporary liquidity cannot
///      increase the budget. The platform fee determines the target move, with `FEELESS_MOVE` as a fallback.
abstract contract PoolTool is ToolClone, IWorkTool {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    /// @dev Maximum excess of the larger sampled square root price over the smaller, in basis points.
    uint256 private constant MAX_DRIFT = 2_250;
    /// @dev Price move allowed while Krakt's fee is zero, in basis points.
    uint256 private constant FEELESS_MOVE = 10;

    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @notice The adapter that holds the launch liquidity.
    KraktLiquidity public immutable adapter;
    /// @notice The Uniswap v4 pool manager.
    IPoolManager public immutable poolManager;

    /// @notice Pool price at the tool's last turn, as a Q64.96 square root price.
    uint160 public seenPrice;
    /// @notice Unix time, in seconds, of the tool's last turn.
    uint48 public seenAt;

    /// @notice Fixes the protocol addresses and locks the implementation.
    /// @param marketCore_ The market registry.
    /// @param adapter_ The Uniswap v4 adapter.
    constructor(KraktMarket marketCore_, KraktLiquidity adapter_) {
        marketCore = marketCore_;
        adapter = adapter_;
        poolManager = adapter_.poolManager();
    }

    /// @notice Sets the tool up. The market's fee module only, once.
    function initialize() external onlyModule {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        _leaveRewards(marketCore, token());
        _leaveRewards(marketCore, quote());
    }

    /// @inheritdoc IWorkTool
    /// @dev Returns true when a step must wait for settlement, a later timestamp or a second price sample.
    function work() external onlyModule returns (bool more) {
        if (_syncedCurrency() != address(0)) return true;
        if (!hasWork()) return false;
        if (seenAt == block.timestamp) return true;
        address token_ = token();
        PoolKey memory key = adapter.poolKey(token_);
        (uint160 price,,,) = poolManager.getSlot0(PoolIdLibrary.toId(key));
        uint256 before = seenPrice;
        bool steady = uint256(price) * Types.BPS <= before * (Types.BPS + MAX_DRIFT)
            && before * Types.BPS <= uint256(price) * (Types.BPS + MAX_DRIFT);
        (seenPrice, seenAt) = (price, uint48(block.timestamp));
        if (!steady) return true;
        _step(token_, key, price);
        return false;
    }

    /// @inheritdoc IWorkTool
    /// @dev Checks the quote balance independently of settlement and price conditions.
    function hasWork() public view virtual returns (bool) {
        return _quoteBalance() >= minimum();
    }

    /// @dev The tool's one step at `price`. The pool manager is unlocked, and must be owed nothing afterwards.
    function _step(address token_, PoolKey memory key, uint160 price) internal virtual;

    /// @dev Spends up to `budget` of the quote on the token, within the price limit. Fees are charged as on any buy.
    /// @return spent Quote spent.
    /// @return bought Tokens received by this contract.
    function _buy(address token_, PoolKey memory key, uint160 price, uint256 budget) internal returns (uint256 spent, uint256 bought) {
        uint256 limit = _largestBuy(token_, key, price);
        spent = budget < limit ? budget : limit;
        if (spent == 0) return (0, 0);
        bool zeroForOne = Currency.unwrap(key.currency0) != token_;
        BalanceDelta delta = poolManager.swap(
            key, SwapParams(zeroForOne, -int256(spent), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), ""
        );
        bought = uint256(uint128(zeroForOne ? delta.amount1() : delta.amount0()));
        _pay(zeroForOne ? key.currency0 : key.currency1, spent);
        poolManager.take(Currency.wrap(token_), address(this), bought);
    }

    /// @dev Estimates gross input for a target move using only active locked liquidity. Both market fees
    ///      enter the gross input calculation, while the platform rate determines the target move.
    function _largestBuy(address token_, PoolKey memory key, uint160 price) private view returns (uint256) {
        (,, uint16 platformFeeBps, uint16 projectFeeBps,) = marketCore.tradeInfo(token_);
        uint256 fee = uint256(platformFeeBps) + projectFeeBps;
        // A small relative change in price corresponds to roughly half that change in its square root.
        uint256 move = Types.BPS * 2 + _stepSize(token_);
        uint128 liquidity = adapter.lockedLiquidityAt(token_, price);
        uint256 net;
        if (Currency.unwrap(key.currency0) == token_) {
            uint256 target = uint256(price) * move / (Types.BPS * 2);
            if (target >= TickMath.MAX_SQRT_PRICE) return 0;
            net = SqrtPriceMath.getAmount1Delta(price, uint160(target), liquidity, false);
        } else {
            uint256 target = uint256(price) * (Types.BPS * 2) / move;
            if (target <= TickMath.MIN_SQRT_PRICE) return 0;
            net = SqrtPriceMath.getAmount0Delta(uint160(target), price, liquidity, false);
        }
        return net * Types.BPS / (Types.BPS - fee);
    }

    /// @dev Returns the platform rate in basis points or `FEELESS_MOVE` at a zero rate. Changes to the
    ///      creator fee cannot raise the target price move.
    function _stepSize(address token_) internal view returns (uint256 size) {
        (,, size,,) = marketCore.tradeInfo(token_);
        if (size == 0) size = FEELESS_MOVE;
    }

    /// @dev Pays the pool manager `amount` of `currency` from this contract.
    function _pay(Currency currency, uint256 amount) internal {
        if (amount == 0) return;
        if (currency.isAddressZero()) {
            poolManager.settle{value: amount}();
        } else {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), amount);
            poolManager.settle();
        }
    }

    /// @dev The currency another contract is in the middle of paying the pool manager. A step would break that payment,
    /// so it waits.
    function _syncedCurrency() private view returns (address currency) {
        currency = address(uint160(uint256(poolManager.exttload(CurrencyReserves.CURRENCY_SLOT))));
    }
}
