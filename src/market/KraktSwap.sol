// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {InkV1} from "../fees/InkV1.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {IHookFee} from "../core/KraktMarket.sol";
import {IV3Pool} from "./IV3Pool.sol";
import {Types} from "../libraries/Types.sol";
import {IWeth9} from "../libraries/V3PoolDiscovery.sol";

/// @title IPairPool
/// @custom:project Krakt
/// @notice Common interface for constant-product and self-quoting pairs.
interface IPairPool {
    /// @notice Reads the first asset in reserve order.
    /// @return Token with the lower address.
    function token0() external view returns (address);

    /// @notice Reads the second asset in reserve order.
    /// @return Token with the higher address.
    function token1() external view returns (address);

    /// @notice Reads the pair's recorded reserves.
    /// @return reserve0 Reserve of token0 in base units.
    /// @return reserve1 Reserve of token1 in base units.
    /// @return updatedAt Timestamp reported by the pair for its last reserve update.
    function getReserves() external view returns (uint256 reserve0, uint256 reserve1, uint256 updatedAt);

    /// @notice Quotes an exact input on a pair that exposes its own pricing function.
    /// @param amountIn Input amount in base units.
    /// @param tokenIn Token being sold.
    /// @return Expected output in the other token's base units.
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);

    /// @notice Sends the selected output against tokens already transferred to the pair.
    /// @param amount0Out Amount of token0.
    /// @param amount1Out Amount of token1.
    /// @param to Address to receive the output tokens from the pair.
    /// @param data Empty for a plain trade.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title ISignedTransfer
/// @custom:project Krakt
/// @notice Permit2 signature transfer interface for a single ERC-20 input.
interface ISignedTransfer {
    /// @notice Token and spending limit authorized by a signature.
    struct TokenPermissions {
        /// @notice ERC-20 input token.
        address token;
        /// @notice Maximum transfer in token base units.
        uint256 amount;
    }

    /// @notice Permit2 authorization for a single transfer.
    struct PermitTransferFrom {
        /// @notice Approved token and maximum amount.
        TokenPermissions permitted;
        /// @notice Single-use nonce for the signer.
        uint256 nonce;
        /// @notice Unix time, in seconds, after which it is void.
        uint256 deadline;
    }

    /// @notice Destination and amount requested by the authorized spender.
    struct SignatureTransferDetails {
        /// @notice The receiver.
        address to;
        /// @notice Amount to transfer in token base units.
        uint256 requestedAmount;
    }

    /// @notice Moves tokens of `owner`, who signed for the caller.
    /// @param permit Permit2 token allowance, nonce and signature deadline.
    /// @param details The receiver and the amount.
    /// @param owner Token owner authorizing Permit2 to transfer the swap input.
    /// @param signature Token owner signature authorizing the Permit2 transfer.
    function permitTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata details,
        address owner,
        bytes calldata signature
    ) external;
}

/// @title KraktSwap
/// @custom:project Krakt
/// @notice Routes exact-input swaps through one or more paths across registered venues.
/// @dev Each public order is funded by the caller and pays its net output back to the caller. The router
/// charges its own rate only on paths that do not already pay a recognized market fee. Signed attribution
/// covers the entire order and path list. Only the bound vault can call swapFees to bypass the router fee.
contract KraktSwap is Ownable2Step, ReentrancyGuardTransient, IUnlockCallback {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @notice Pool discovery and settlement method for a registered venue.
    enum Kind {
        /// @dev Not listed.
        None,
        /// @dev A Uniswap v4 pool manager.
        V4,
        /// @dev Uniswap v3 factory keyed by token pair and fee tier.
        V3ByFee,
        /// @dev Concentrated liquidity factory keyed by token pair and tick spacing.
        V3ByTickSpacing,
        /// @dev A factory of Uniswap v2 pairs, all with the same fee.
        Pair,
        /// @dev Self-quoting pair factory with stable and volatile pools.
        PricedPair,
        /// @dev Self-quoting pair factory with a single pool type.
        PricedPairOneSort
    }

    /// @notice Settlement parameters for a pool manager or factory.
    struct Venue {
        /// @notice Interface used for pool discovery and swaps.
        Kind kind;
        /// @notice Fee of its pairs, in millionths. Only for `Kind.Pair`.
        uint24 pairFee;
    }

    /// @notice Opt-in for a single taxed payment from the fee vault directly to a reviewed constant-product pair.
    struct FeeTax {
        /// @notice Factory that must still list this pool at execution.
        address venue;
        /// @notice Exact approved pair.
        address pool;
        /// @notice Maximum loss on the payment, in basis points of the gross debit.
        uint16 maxTaxBps;
    }

    /// @notice One pool on a path.
    struct Hop {
        /// @notice Registered pool manager or factory.
        address venue;
        /// @notice The asset sold, zero for ETH. ETH and wrapped ETH are changed into each other between hops when needed.
        address from;
        /// @notice The asset bought, zero for ETH.
        address to;
        /// @notice Pool fee tier. For Kind.PricedPair, a nonzero value selects the stable pool.
        uint24 fee;
        /// @notice Tick spacing for venues that use it to identify the pool.
        int24 tickSpacing;
        /// @notice Hook of a Uniswap v4 pool.
        address hooks;
    }

    /// @notice Ordered sequence of pools allocated a share of the input.
    struct Path {
        /// @notice Input share in basis points. The final path takes the remainder.
        /// @dev Route Krakt sales last and purchases first to minimize router balances during reward distribution.
        uint16 share;
        /// @notice The pools, in order.
        Hop[] hops;
    }

    /// @notice Exact-input order shared by all paths in a swap.
    struct Order {
        /// @notice The asset sold, zero for ETH.
        address from;
        /// @notice The asset bought, zero for ETH.
        address to;
        /// @notice Requested input in base units before transfer taxes.
        uint256 amountIn;
        /// @notice Minimum output that must reach the caller after fees, in base units. Must be positive.
        uint256 minOut;
        /// @notice True to deduct the router fee from input, false to deduct it from output.
        bool feeOnInput;
        /// @notice Unix time, in seconds, after which the trade is void.
        uint256 deadline;
    }

    /// @notice Wrapped ETH, or zero on a chain without it.
    address public immutable wrappedNative;
    /// @notice The Permit2 contract.
    ISignedTransfer public immutable permit2;
    /// @notice Original Krakt hook. Its rate only applies to trades in its own markets.
    IHookFee public immutable platformFee;

    /// @notice Shared reward ledger. It also processes any Hook legs in the same order.
    KraktFeeVault public immutable feeVault;

    /// @notice Allowed intermediate assets for fee conversions. ETH and WETH are always included.
    mapping(address token => bool) public feeBridges;
    /// @notice Reviewed non-Krakt hooks allowed on fee conversions. Hookless pools need no entry.
    mapping(address hook => bool) public feeHooks;
    /// @dev Once classified as a platform hook, a pool must pass market exit checks even if its fee exemption changes.
    mapping(address hook => bool) private _platformHooks;

    /// @notice Router fee recipient. Zero disables the fee. The vault processes attribution only for deposits it receives.
    address public feeTo;
    /// @notice Configured router fee in basis points, retained even while the receiver is disabled.
    uint16 public platformFeeBps = Types.MAX_PLATFORM_FEE_BPS;
    /// @notice The listed exchanges.
    mapping(address venue => Venue) public venues;
    /// @dev The keys of `venues` that are listed now.
    EnumerableSet.AddressSet private _listed;
    /// @notice Hooks whose pools already charge the platform fee.
    mapping(address hook => bool) public chargesPlatformFee;

    /// @notice A zero limit means all reserve transfers must settle exactly.
    mapping(address asset => FeeTax) public feeTaxes;
    /// @notice Reviewed ERC-4626 vaults for fee conversions. Never selected by an operator or a token symbol.
    mapping(address asset => address wrapper) public feeWrappers;
    mapping(address wrapper => address asset) private _feeUnderlying;
    /// @notice The reviewed wrapper of a fee coin was set.
    /// @param asset The fee coin.
    /// @param wrapper The ERC-4626 vault, or zero for none.
    event FeeWrapperSet(address indexed asset, address indexed wrapper);
    /// @dev Discovery for the fee worker, including balances from direct router calls.
    EnumerableSet.AddressSet private _taxAssets;

    /// @dev Transient storage slot of the caller of the running trade.
    uint256 private constant TRADER_SLOT = uint256(keccak256("krakt.swap.trader"));
    /// @dev Transient commitment to the exchange, callback kind and exact payload of the running hop.
    uint256 private constant EXPECTED_SLOT = uint256(keccak256("krakt.swap.expected"));

    /// @notice A public swap paid its net output to the caller.
    /// @param trader The caller.
    /// @param from The asset sold, zero for ETH.
    /// @param to The asset bought, zero for ETH.
    /// @param amountIn Nominal input requested before transfer taxes.
    /// @param amountOut Amount the caller received.
    /// @param feeAsset The asset of the platform fee.
    /// @param fee The platform fee. Zero when every path went through a Krakt market.
    event Swapped(
        address indexed trader, address indexed from, address indexed to, uint256 amountIn, uint256 amountOut, address feeAsset, uint256 fee
    );
    /// @notice A reserve sale. Recorded separately so that conversion volume never enters user reward accounting.
    /// @param asset The fee asset sold.
    /// @param quote Zero for native ETH.
    /// @param amount Amount sold.
    /// @param received Amount received.
    event FeesSwapped(address indexed asset, address indexed quote, uint256 amount, uint256 received);
    /// @notice The owner changed which intermediate assets fee conversions may use.
    /// @param token The bridge asset.
    /// @param allowed Whether it may be used.
    event FeeBridgeSet(address indexed token, bool allowed);
    /// @notice The owner changed which non-Krakt hooks fee conversions may use.
    /// @param hook The v4 hook.
    /// @param allowed Whether it may be used.
    event FeeHookSet(address indexed hook, bool allowed);
    /// @notice A tax permission was pinned to a pair or cleared.
    /// @param asset The only input covered by the permission.
    /// @param venue The approved factory, zero when cleared.
    /// @param pool The approved pool, zero when cleared.
    /// @param maxTaxBps Maximum tax, zero when cleared.
    event FeeTaxSet(address indexed asset, address indexed venue, address indexed pool, uint16 maxTaxBps);
    /// @notice A conversion used the reviewed single-transfer path.
    /// @param asset The input.
    /// @param pool The receiving pair.
    /// @param gross The exact amount debited.
    /// @param credited The actual increase in the pool's balance.
    event FeeTaxPaid(address indexed asset, address indexed pool, uint256 gross, uint256 credited);
    /// @notice An exchange was listed, changed or removed.
    /// @param venue The exchange.
    /// @param kind How it trades, or none.
    /// @param pairFee Fee of its pairs, in millionths.
    event VenueSet(address indexed venue, Kind kind, uint24 pairFee);
    /// @notice The owner changed a hook's exemption from router fees.
    /// @param hook Hook whose platform fee exemption status changed.
    /// @param charges True if paths through the hook are exempt from the router fee.
    event ChargesPlatformFeeSet(address indexed hook, bool charges);
    /// @notice The receiver of the platform fee changed.
    /// @param to The receiver, or zero for no fee.
    event FeeToSet(address indexed to);
    /// @notice Router fee changed for paths without their own platform fee.
    /// @param previous Old rate in basis points.
    /// @param next New rate in basis points.
    event PlatformFeeChanged(uint16 previous, uint16 next);

    /// @notice An amount or configuration violates the router's limits.
    error InvalidValue();
    /// @notice A path has invalid hops, assets or weights.
    error InvalidRoute();
    /// @notice The exchange is not listed, or it has no such pool.
    error NoPool();
    /// @notice A pool could not trade the full amount.
    error PartialFill();
    /// @notice The order deadline has passed.
    error Expired();
    /// @notice The delivered amount falls below the order minimum.
    /// @param actual Net output in base units.
    /// @param minimum Required output in base units.
    error MinimumOutput(uint256 actual, uint256 minimum);
    /// @notice The caller cannot perform the requested operation or callback.
    error Unauthorized();

    /// @notice Initializes the router and registers its original hook for platform fee accounting.
    /// @param owner_ Account that manages venues, fees and conversion policies.
    /// @param platformFee_ The Krakt hook.
    /// @param feeTo_ Initial fee receiver, or zero to disable the router fee.
    /// @param wrappedNative_ Wrapped ETH, or zero.
    /// @param permit2_ The Permit2 contract.
    /// @param feeVault_ The shared fee ledger for platform fees and attribution, or zero for a standalone router.
    constructor(
        address owner_,
        IHookFee platformFee_,
        address feeTo_,
        address wrappedNative_,
        ISignedTransfer permit2_,
        KraktFeeVault feeVault_
    ) Ownable(owner_) {
        feeVault = feeVault_;
        (platformFee, feeTo, wrappedNative, permit2) = (platformFee_, feeTo_, wrappedNative_, permit2_);
        feeBridges[address(0)] = true;
        feeBridges[wrappedNative_] = true;
        _platformHooks[address(platformFee_)] = true;
        emit FeeToSet(feeTo_);
        emit PlatformFeeChanged(0, platformFeeBps);
    }

    /// @notice Accepts ETH from the wrapped native token or a listed v4 pool manager.
    /// @dev Check the wrapped native token first to accommodate withdrawals with a limited gas stipend.
    receive() external payable {
        if (msg.sender != wrappedNative && venues[msg.sender].kind != Kind.V4) revert Unauthorized();
    }

    /// @notice The wallet that is trading. A Krakt hook that trusts this contract records the trade under it.
    /// @return The caller of the running trade, or zero.
    function msgSender() external view returns (address) {
        return _read(TRADER_SLOT);
    }

    /// @notice Enumerates currently registered venues and their settlement parameters.
    /// @return addresses The pool managers and factories, in no particular order.
    /// @return details How each of them trades.
    function allVenues() external view returns (address[] memory addresses, Venue[] memory details) {
        addresses = _listed.values();
        details = new Venue[](addresses.length);
        for (uint256 i; i < addresses.length; ++i) {
            details[i] = venues[addresses[i]];
        }
    }

    /// @notice Effective router fee for a path without its own platform fee.
    /// @return bps The fee, in basis points.
    function feeBps() public view returns (uint256 bps) {
        return feeTo == address(0) ? 0 : platformFeeBps;
    }

    /// @notice Checks whether the path is exempt from the router fee.
    /// @param hops Ordered pool instructions for one path.
    /// @return True if any v4 hop uses an exempt hook or the recognized Ink V1 market.
    function paysByItself(Hop[] calldata hops) public view returns (bool) {
        for (uint256 i; i < hops.length; ++i) {
            // Other kinds ignore `hooks`, so it means nothing there.
            if (venues[hops[i].venue].kind == Kind.V4
                && (chargesPlatformFee[hops[i].hooks] || _inkV1(hops[i].venue, hops[i].hooks))) return true;
        }
        return false;
    }

    /// @notice Resolves a non-v4 pool through its registered factory.
    /// @param hop Pool tokens, venue and pool selection parameters.
    /// @return pool Factory-reported address. Reverts for unsupported venues or missing pools.
    function poolOf(Hop calldata hop) public view returns (address pool) {
        Kind kind = venues[hop.venue].kind;
        bytes memory call;
        if (kind == Kind.V3ByFee) {
            call = abi.encodeWithSignature("getPool(address,address,uint24)", hop.from, hop.to, hop.fee);
        } else if (kind == Kind.V3ByTickSpacing) {
            call = abi.encodeWithSignature("getPool(address,address,int24)", hop.from, hop.to, hop.tickSpacing);
        } else if (kind == Kind.Pair) {
            call = abi.encodeWithSignature("getPair(address,address)", hop.from, hop.to);
        } else if (kind == Kind.PricedPair) {
            call = abi.encodeWithSignature("getPool(address,address,bool)", hop.from, hop.to, hop.fee != 0);
        } else if (kind == Kind.PricedPairOneSort) {
            call = abi.encodeWithSignature("getPool(address,address)", hop.from, hop.to);
        } else {
            revert NoPool();
        }
        pool = abi.decode(Address.functionStaticCall(hop.venue, call), (address));
        if (pool == address(0)) revert NoPool();
    }

    /// @notice Swaps attached ETH or approved ERC-20 tokens for the caller.
    /// @param order Input, output, minimum receipt, fee placement and deadline.
    /// @param paths Input allocation and ordered hops for each route.
    /// @return Net output received by the caller in base units.
    function swap(Order calldata order, Path[] calldata paths) external payable nonReentrant returns (uint256) {
        return _fundAndSwap(order, paths);
    }

    /// @notice Executes a caller-funded swap with optional signed rewards.
    /// @dev The vault checks the caller and keccak256(abi.encode(order, paths)).
    /// @param order Input, output, minimum receipt, fee placement and deadline.
    /// @param paths Input allocation and ordered hops for each route.
    /// @param proof Optional encoded attribution and signature for the full order and route list.
    /// @return out Net output received by the caller in base units.
    function swapWithRewards(Order calldata order, Path[] calldata paths, bytes calldata proof)
        external
        payable
        nonReentrant
        returns (uint256 out)
    {
        bool opened = _openAttribution(order, paths, proof);
        out = _fundAndSwap(order, paths);
        if (opened) feeVault.closeAttribution();
    }

    /// @dev A true result means the router must close the context, even if the vault ignored the proof.
    function _openAttribution(Order calldata order, Path[] calldata paths, bytes calldata proof) private returns (bool) {
        if (address(feeVault) == address(0) || proof.length != 225) return false;
        feeVault.openAttribution(msg.sender, keccak256(abi.encode(order, paths)), proof);
        return true;
    }

    /// @dev Require exact ETH funding and size ERC-20 swaps from the actual receipt.
    function _fundAndSwap(Order calldata order, Path[] calldata paths) private returns (uint256) {
        if (order.from == address(0)) {
            if (msg.value != order.amountIn) revert InvalidValue();
            return _swap(order, paths, msg.value);
        }
        if (msg.value != 0) revert InvalidValue();
        uint256 before = _balance(order.from);
        IERC20(order.from).safeTransferFrom(msg.sender, address(this), order.amountIn);
        return _swap(order, paths, _balance(order.from) - before);
    }

    /// @notice Funds a swap with the caller's single-use Permit2 authorization.
    /// @param order ERC-20 input order with a positive output minimum.
    /// @param paths Input allocation and ordered hops for each route.
    /// @param nonce Single-use Permit2 nonce.
    /// @param signature Permit2 signature for the input token, amount, spender and deadline.
    /// @return Net output received by the caller in base units.
    function swapSigned(Order calldata order, Path[] calldata paths, uint256 nonce, bytes calldata signature)
        external
        nonReentrant
        returns (uint256)
    {
        return _permitAndSwap(order, paths, nonce, signature);
    }

    /// @notice Executes a Permit2 swap with a separate optional reward proof.
    /// @param order ERC-20 input order with a positive output minimum.
    /// @param paths Input allocation and ordered hops for each route.
    /// @param nonce Single-use Permit2 nonce, independent of the attribution nonce.
    /// @param signature Caller authorization for Permit2 to transfer the input to this router.
    /// @param proof Optional vault attribution for the caller and keccak256(abi.encode(order, paths)).
    /// @return out Net output received by the caller in base units.
    function swapSignedWithRewards(
        Order calldata order,
        Path[] calldata paths,
        uint256 nonce,
        bytes calldata signature,
        bytes calldata proof
    ) external nonReentrant returns (uint256 out) {
        bool opened = _openAttribution(order, paths, proof);
        out = _permitAndSwap(order, paths, nonce, signature);
        if (opened) feeVault.closeAttribution();
    }

    /// @dev Pull the input from the caller under Permit2 and route the measured receipt.
    function _permitAndSwap(Order calldata order, Path[] calldata paths, uint256 nonce, bytes calldata signature)
        private
        returns (uint256)
    {
        if (order.from == address(0)) revert InvalidValue();
        uint256 before = _balance(order.from);
        permit2.permitTransferFrom(
            ISignedTransfer.PermitTransferFrom(ISignedTransfer.TokenPermissions(order.from, order.amountIn), nonce, order.deadline),
            ISignedTransfer.SignatureTransferDetails(address(this), order.amountIn),
            msg.sender,
            signature
        );
        return _swap(order, paths, _balance(order.from) - before);
    }

    /// @notice Converts the fee vault's inventory to native ETH and returns the exact proceeds to it.
    /// @dev A separate entry keeps the fee policy of ordinary and signed user orders independent of the caller.
    /// @param asset The token the fee vault approved for this sale.
    /// @param quote Must be zero for native ETH.
    /// @param amount Exact amount of the fee reserve to sell.
    /// @param least Minimum output after all pool fees.
    /// @param deadline Last Unix second at which the sale may execute.
    /// @param paths One or two paths of up to three pools each. A single route starting with a swap
    /// between registered wrappers may use a fourth pool. All intermediate tokens require approval.
    /// @return received Native ETH delivered to the fee vault.
    function swapFees(address asset, address quote, uint256 amount, uint256 least, uint256 deadline, Path[] calldata paths)
        external
        nonReentrant
        returns (uint256 received)
    {
        if (msg.sender != address(feeVault)) revert Unauthorized();
        if (block.timestamp > deadline) revert Expired();
        if (least == 0) revert InvalidValue();
        uint256 first = validateFeePaths(asset, quote, amount, paths);
        uint256 inputBefore = _balance(asset);
        uint256 quoteBefore = _balance(quote);
        uint256 held = _balanceOf(asset, msg.sender);
        address pool = feeTaxes[asset].pool;
        if (pool == address(0)) {
            IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
            if (_balance(asset) != inputBefore + amount || _balanceOf(asset, msg.sender) + amount != held) revert PartialFill();
            _write(TRADER_SLOT, msg.sender);
            received = _follow(asset, quote, paths[0].hops, first, true);
            if (paths.length == 2) received += _follow(asset, quote, paths[1].hops, amount - first, true);
        } else {
            _write(TRADER_SLOT, msg.sender);
            received = _taxedPair(paths[0].hops[0], pool, amount, first);
            if (_balanceOf(asset, msg.sender) + amount != held) revert PartialFill();
            _convert(paths[0].hops[0].to, quote, received);
        }
        if (received < least) revert MinimumOutput(received, least);
        if (_balance(quote) != quoteBefore + received || _pay(quote, msg.sender, received) != received) revert PartialFill();
        if (_balance(quote) != quoteBefore || _balance(asset) != inputBefore) revert PartialFill();
        _write(TRADER_SLOT, address(0));
        emit FeesSwapped(asset, quote, amount, received);
    }

    /// @dev Exactly one transfer. Ignore donations to the pair and reject reserve changes during the token call.
    /// The measured input prices the swap. The quote floor only limits how little the pool can receive.
    function _taxedPair(Hop calldata hop, address pool, uint256 gross, uint256 floor) private returns (uint256 bought) {
        bool zeroForOne = hop.from < hop.to;
        (uint256 r0, uint256 r1,) = IPairPool(pool).getReserves();
        (uint256 reserveIn, uint256 reserveOut) = zeroForOne ? (r0, r1) : (r1, r0);
        uint256 before = _balanceOf(hop.from, pool);
        uint256 outputBefore = _balance(hop.to);
        if (before < reserveIn || reserveIn == 0 || reserveOut == 0) revert PartialFill();
        IERC20(hop.from).safeTransferFrom(msg.sender, pool, gross);
        uint256 afterIn = _balanceOf(hop.from, pool);
        if (afterIn < before) revert PartialFill();
        uint256 credited = afterIn - before;
        if (credited < floor || credited > gross) revert PartialFill();
        (uint256 now0, uint256 now1,) = IPairPool(pool).getReserves();
        if (now0 != r0 || now1 != r1 || _balance(hop.to) != outputBefore) revert PartialFill();
        uint256 counted = credited * (1e6 - venues[hop.venue].pairFee);
        bought = counted * reserveOut / (reserveIn * 1e6 + counted);
        if (bought == 0) revert PartialFill();
        IPairPool(pool).swap(zeroForOne ? 0 : bought, zeroForOne ? bought : 0, address(this), "");
        if (_balance(hop.to) != outputBefore + bought || _balanceOf(hop.from, pool) != afterIn) revert PartialFill();
        emit FeeTaxPaid(hop.from, pool, gross, credited);
    }

    /// @notice Checks a reserve conversion for both the quoter and the router.
    /// @dev ETH and WETH count as one asset. A Krakt hook may only sell its registered coin into its own quote.
    /// KRAKT must exit directly through V1. The fee vault separately limits price, time and amount.
    /// @param asset Token sold.
    /// @param quote Must be zero for native ETH.
    /// @param amount Amount sold.
    /// @param paths Proposed paths. The final path takes the remainder and must have share zero.
    /// @return first First path input for pricing. On a taxed route this is the minimum credit after tax.
    function validateFeePaths(address asset, address quote, uint256 amount, Path[] calldata paths) public view returns (uint256 first) {
        if (amount == 0 || amount > type(uint128).max || asset == address(0)) revert InvalidValue();
        if (paths.length == 0 || paths.length > 2 || paths[paths.length - 1].share != 0) revert InvalidRoute();
        first = amount;
        if (paths.length == 2) {
            first = amount * paths[0].share / Types.BPS;
            if (first == 0 || first >= amount) revert InvalidRoute();
        }
        if (quote != address(0) || asset == wrappedNative) revert InvalidRoute();
        address krakt = address(feeVault) == address(0) ? address(0) : feeVault.krakt();
        FeeTax memory tax = feeTaxes[asset];
        if (asset == krakt && (tax.maxTaxBps != 0 || paths.length != 1 || paths[0].hops.length != 1)) revert InvalidRoute();
        if (tax.maxTaxBps != 0) {
            if (paths.length != 1 || paths[0].hops.length != 1) revert InvalidRoute();
            Hop calldata h = paths[0].hops[0];
            address output = wrappedNative;
            if (h.venue != tax.venue || h.from != asset || h.to != output || h.hooks != address(0) || h.fee != 0 || h.tickSpacing != 0) {
                revert InvalidRoute();
            }
            _checkTaxPair(asset, output, tax.venue, tax.pool);
            // Round the maximum permitted loss down. Even a one-unit excess must fail.
            return amount - amount * tax.maxTaxBps / Types.BPS;
        }
        for (uint256 i; i < paths.length; ++i) {
            Hop[] calldata hops = paths[i].hops;
            // A wrapped stock may need one extra pool before the ordinary route to ETH
            // (wNVDAx -> wSPYx -> USDG -> USDC -> ETH). Both wrappers must be registered.
            if (hops.length == 0 || hops.length > 4) revert InvalidRoute();
            if (
                hops.length == 4
                    && (paths.length != 1 || _feeUnderlying[asset] == address(0) || _feeUnderlying[hops[0].to] == address(0))
            ) revert InvalidRoute();
            address have = _canonical(asset);
            for (uint256 j; j < hops.length; ++j) {
                Hop calldata hop = hops[j];
                if (_canonical(hop.from) != have) revert InvalidRoute();
                have = _canonical(hop.to);
                for (uint256 k; k <= j; ++k) {
                    if (_canonical(hops[k].from) == have) revert InvalidRoute();
                }
                bool platform = _platformHooks[hop.hooks];
                bool viaKrakt = krakt != address(0) && hop.to == krakt && platform && j == 0 && hops.length == 2;
                if (j + 1 < hops.length && ((!feeBridges[hop.to] && !viaKrakt) || have == _canonical(quote))) revert InvalidRoute();
                Kind kind = venues[hop.venue].kind;
                if (kind == Kind.None) revert NoPool();
                if (krakt != address(0) && hop.from == krakt && (!platform || kind != Kind.V4)) revert InvalidRoute();
                if (kind == Kind.V4) {
                    if (platform) {
                        if (paths.length != 1 || (j != 0 && hop.from != krakt) || !feeVault.converter().isMarketExit(hop)) {
                            revert InvalidRoute();
                        }
                    } else if (hop.hooks != address(0) && !feeHooks[hop.hooks]) {
                        revert InvalidRoute();
                    }
                } else if (hop.hooks != address(0) || hop.from == address(0) || hop.to == address(0)) {
                    revert InvalidRoute();
                }
            }
            if (have != _canonical(quote)) revert InvalidRoute();
        }
    }

    /// @dev Native ETH and wrapped ETH convert one for one between hops.
    function _canonical(address asset) private view returns (address) {
        return asset == wrappedNative ? address(0) : asset;
    }

    /// @dev Spreads the amount, already here, over the paths, takes the fee and pays the caller.
    function _swap(Order calldata order, Path[] calldata paths, uint256 amount) private returns (uint256 out) {
        if (block.timestamp > order.deadline) revert Expired();
        if (amount == 0 || order.minOut == 0) revert InvalidValue();
        if (order.from == order.to || paths.length == 0) revert InvalidRoute();
        _write(TRADER_SLOT, msg.sender);
        uint256 bps = feeBps();
        uint256 fee;
        uint256 left = amount;
        for (uint256 i; i < paths.length; ++i) {
            uint256 part = i + 1 == paths.length ? left : amount * paths[i].share / Types.BPS;
            // Shares that add up to more than everything run out here.
            left -= part;
            uint256 rate = bps == 0 || paysByItself(paths[i].hops) ? 0 : bps;
            uint256 taken;
            if (order.feeOnInput) {
                taken = part * rate / Types.BPS;
                out += _follow(order.from, order.to, paths[i].hops, part - taken, false);
            } else {
                uint256 bought = _follow(order.from, order.to, paths[i].hops, part, false);
                taken = bought * rate / Types.BPS;
                out += bought - taken;
            }
            fee += taken;
        }
        address feeAsset = order.feeOnInput ? order.from : order.to;
        if (fee != 0) _settleFee(feeAsset, order.feeOnInput ? order.to : order.from, fee);
        // A coin may take a part of each transfer, so what counts is what arrives.
        out = _pay(order.to, msg.sender, out);
        if (out < order.minOut) revert MinimumOutput(out, order.minOut);
        _write(TRADER_SLOT, address(0));
        emit Swapped(msg.sender, order.from, order.to, order.amountIn, out, feeAsset, fee);
    }

    /// @dev Only fees from paths that did not pay a recognized Hook reach this function.
    function _settleFee(address asset, address token, uint256 fee) private {
        if (feeTo != address(feeVault)) {
            _pay(asset, feeTo, fee);
        } else if (asset == address(0)) {
            feeVault.depositSwapFee{value: fee}(asset, token, msg.sender, fee);
        } else {
            IERC20 coin = IERC20(asset);
            uint256 before = coin.balanceOf(address(this));
            coin.forceApprove(address(feeVault), fee);
            feeVault.depositSwapFee(asset, token, msg.sender, fee);
            coin.forceApprove(address(feeVault), 0);
            uint256 debited = before - coin.balanceOf(address(this));
            if (debited > fee || (debited != fee && (feeWrappers[asset] == address(0) || fee - debited > fee / 1e9))) {
                revert InvalidValue();
            }
        }
    }

    /// @dev Trades `amount` of `from` along a path and returns how much of `to` it became.
    function _follow(address from, address to, Hop[] calldata hops, uint256 amount, bool strict) private returns (uint256) {
        if (hops.length == 0) revert InvalidRoute();
        for (uint256 i; i < hops.length; ++i) {
            Hop calldata hop = hops[i];
            _convert(from, hop.from, amount);
            uint256 debit = strict ? _balance(hop.from) : 0;
            uint256 before = _balance(hop.to);
            uint256 bought = _trade(hop, amount, strict);
            if (strict && _balance(hop.from) + amount != debit) revert PartialFill();
            from = hop.to;
            amount = _balance(from) - before;
            if (amount == 0 || (strict && bought != amount)) revert PartialFill();
        }
        _convert(from, to, amount);
        return amount;
    }

    /// @dev Turns ETH into wrapped ETH or back. Does nothing when both are the same.
    function _convert(address have, address want, uint256 amount) private {
        if (have == want) return;
        if (have == address(0) && want == wrappedNative) IWeth9(want).deposit{value: amount}();
        else if (want == address(0) && have == wrappedNative) IWeth9(have).withdraw(amount);
        else revert InvalidRoute();
    }

    /// @dev Sells exactly `amount` in the pool of a hop. What was bought is here afterwards.
    function _trade(Hop calldata hop, uint256 amount, bool strict) private returns (uint256 bought) {
        Kind kind = venues[hop.venue].kind;
        if (kind == Kind.V4) {
            bytes memory data = abi.encode(hop, amount, strict);
            _expect(hop.venue, true, data);
            bytes memory out = IPoolManager(hop.venue).unlock(data);
            if (_expected() != 0) revert PartialFill();
            if (strict) return abi.decode(out, (uint256));
            // V1 can redeem only after the manager locks again. Match the actual venue before trusting callback output.
            if (out.length != 0 && _inkV1(hop.venue, hop.hooks)) {
                (address token, address quote, uint256 eligible) = abi.decode(out, (address, address, uint256));
                feeVault.recordV1(token, quote, msg.sender, eligible);
            }
            return 0;
        }
        address pool = poolOf(hop);
        bool zeroForOne = hop.from < hop.to;
        if (kind == Kind.V3ByFee || kind == Kind.V3ByTickSpacing) {
            bytes memory data = abi.encode(hop.from, amount, zeroForOne, strict);
            _expect(pool, false, data);
            (int256 a, int256 b) = IV3Pool(pool).swap(address(this), zeroForOne, amount.toInt256(), _limit(zeroForOne), data);
            if (_expected() != 0) revert PartialFill();
            if (!strict) return 0;
            (int256 paid, int256 got) = zeroForOne ? (a, b) : (b, a);
            if (paid != amount.toInt256() || got >= 0) revert PartialFill();
            return uint256(-got);
        }
        uint256 before = strict ? _balanceOf(hop.from, pool) : 0;
        IERC20(hop.from).safeTransfer(pool, amount);
        // Read after the transfer: some coins trade in the same pool while they are moved.
        (uint256 reserveIn, uint256 reserveOut,) = IPairPool(pool).getReserves();
        if (!zeroForOne) (reserveIn, reserveOut) = (reserveOut, reserveIn);
        uint256 balance = _balanceOf(hop.from, pool);
        if (strict) {
            if (balance != before + amount) revert PartialFill();
        } else {
            amount = balance - reserveIn;
        }
        if (kind == Kind.PricedPair || kind == Kind.PricedPairOneSort) {
            bought = IPairPool(pool).getAmountOut(amount, hop.from);
        } else {
            uint256 counted = amount * (1e6 - venues[hop.venue].pairFee);
            bought = counted * reserveOut / (reserveIn * 1e6 + counted);
        }
        IPairPool(pool).swap(zeroForOne ? 0 : bought, zeroForOne ? bought : 0, address(this), "");
    }

    /// @dev The owner-managed venue list and fee exemptions alone cannot authorize legacy attribution.
    function _inkV1(address manager, address hook) private view returns (bool) {
        return block.chainid == InkV1.CHAIN && manager == InkV1.MANAGER && hook == InkV1.HOOK && address(feeVault) != address(0);
    }

    /// @notice Settles the active v4 hop and measures any attributable Ink V1 fee.
    /// @dev Only the expected pool manager can consume the pending callback commitment.
    /// @param data ABI-encoded hop, input amount and strict settlement flag.
    /// @return Encoded output for reserve sales, eligible V1 trade details for attribution, or empty bytes.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        _onlyExpected(true, data);
        (Hop memory hop, uint256 amount, bool strict) = abi.decode(data, (Hop, uint256, bool));
        IPoolManager manager = IPoolManager(msg.sender);
        bool zeroForOne = hop.from < hop.to;
        (Currency from, Currency to) = (Currency.wrap(hop.from), Currency.wrap(hop.to));
        (Currency currency0, Currency currency1) = zeroForOne ? (from, to) : (to, from);
        // Prepay the manager so the router holds no input that could earn rewards during the swap.
        if (from.isAddressZero()) {
            manager.settle{value: amount}();
        } else {
            manager.sync(from);
            IERC20(hop.from).safeTransfer(address(manager), amount);
            uint256 settled = manager.settle();
            if (strict && settled != amount) revert PartialFill();
            amount = settled;
        }
        PoolKey memory key = PoolKey(currency0, currency1, hop.fee, hop.tickSpacing, IHooks(hop.hooks));
        // Observe one public V1 hop only. Input and output transfers can themselves trigger unrelated trades.
        address token;
        address quote;
        uint256 prior;
        if (!strict && _inkV1(msg.sender, hop.hooks)) {
            (token, quote, prior) = feeVault.converter().observeV1(PoolId.unwrap(PoolIdLibrary.toId(key)));
        }
        BalanceDelta delta = manager.swap(key, SwapParams(zeroForOne, -amount.toInt256(), _limit(zeroForOne)), "");
        (int256 paid, int256 bought) = zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        // A hook may ask for more than was offered, or a pool may run dry.
        if (paid != -amount.toInt256() || bought <= 0) revert PartialFill();
        uint256 eligible;
        if (token != address(0)) {
            eligible = feeVault.converter().eligibleV1(token, quote, prior, amount, uint256(bought), hop.from == quote);
        }
        manager.take(to, address(this), uint256(bought));
        if (eligible != 0) return abi.encode(token, quote, eligible);
        return strict ? abi.encode(uint256(bought)) : bytes("");
    }

    /// @notice Pays the active v3-style pool using the callback data committed before the swap.
    /// @dev The fallback accepts venue-specific callback selectors. It verifies the pool, payload and deltas.
    fallback() external {
        if (_expected() == 0) revert Unauthorized();
        (int256 amount0, int256 amount1, bytes memory data) = abi.decode(msg.data[4:], (int256, int256, bytes));
        _onlyExpected(false, data);
        (address asset, uint256 amount, bool zeroForOne, bool strict) = abi.decode(data, (address, uint256, bool, bool));
        (int256 pay, int256 take) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (pay != amount.toInt256() || take >= 0) revert PartialFill();
        uint256 before = strict ? _balanceOf(asset, msg.sender) : 0;
        IERC20(asset).safeTransfer(msg.sender, amount);
        if (strict && _balanceOf(asset, msg.sender) != before + amount) revert PartialFill();
    }

    /// @dev A callback can pay only the active pool, using exactly the payload committed before entering that pool.
    function _expect(address pool, bool v4, bytes memory data) private {
        uint256 slot = EXPECTED_SLOT;
        bytes32 digest = keccak256(abi.encode(pool, v4, data));
        assembly ("memory-safe") {
            tstore(slot, digest)
        }
    }

    /// @dev The pending callback commitment, zero once consumed.
    function _expected() private view returns (bytes32 expected) {
        uint256 slot = EXPECTED_SLOT;
        assembly ("memory-safe") {
            expected := tload(slot)
        }
    }

    /// @dev Consume before any transfers so the pool cannot collect twice.
    function _onlyExpected(bool v4, bytes memory data) private {
        if (keccak256(abi.encode(msg.sender, v4, data)) != _expected()) revert Unauthorized();
        _write(EXPECTED_SLOT, address(0));
    }

    /// @dev Pays `to` and returns what arrived there.
    function _pay(address asset, address to, uint256 amount) private returns (uint256) {
        if (asset == address(0)) {
            Address.sendValue(payable(to), amount);
            return amount;
        }
        uint256 before = _balanceOf(asset, to);
        IERC20(asset).safeTransfer(to, amount);
        return _balanceOf(asset, to) - before;
    }

    /// @dev Use the extreme valid price limit in each direction. The order's output minimum constrains execution.
    function _limit(bool zeroForOne) private pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }

    /// @dev Router balance in base units. The zero address represents ETH.
    function _balance(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : _balanceOf(asset, address(this));
    }

    /// @dev What an account holds of a coin.
    function _balanceOf(address asset, address account) private view returns (uint256) {
        return IERC20(asset).balanceOf(account);
    }

    /// @dev Reads an address from transient storage.
    function _read(uint256 slot) private view returns (address value) {
        assembly ("memory-safe") {
            value := tload(slot)
        }
    }

    /// @dev Writes an address to transient storage.
    function _write(uint256 slot, address value) private {
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }


    /// @notice Adds, updates or removes a venue. Only the owner can modify the list.
    /// @dev The owner must verify that the venue implements the selected pool interface.
    /// @param venue The pool manager or the factory.
    /// @param kind How it trades, or none to remove it.
    /// @param pairFee Fee of its pairs, in millionths. Only for `Kind.Pair`, otherwise zero.
    function setVenue(address venue, Kind kind, uint24 pairFee) external onlyOwner {
        if (venue.code.length == 0 || pairFee >= 1e6 || (pairFee != 0 && kind != Kind.Pair)) revert InvalidValue();
        venues[venue] = Venue(kind, pairFee);
        if (kind == Kind.None) _listed.remove(venue);
        else _listed.add(venue);
        emit VenueSet(venue, kind, pairFee);
    }

    /// @notice Configures the router fee exemption for paths through a platform hook.
    /// @dev Enabling the exemption permanently classifies the hook as a platform hook for fee conversions.
    /// @param hook Nonzero address of the v4 hook.
    /// @param charges True to exempt paths that pay this hook's platform fee.
    function setChargesPlatformFee(address hook, bool charges) external onlyOwner {
        // Zero is every pool without a hook.
        if (hook == address(0)) revert InvalidValue();
        if (charges) {
            _platformHooks[hook] = true;
            if (feeHooks[hook]) {
                feeHooks[hook] = false;
                emit FeeHookSet(hook, false);
            }
        }
        chargesPlatformFee[hook] = charges;
        emit ChargesPlatformFeeSet(hook, charges);
    }

    /// @notice Inputs with a direct-pair tax policy, including those currently disabled at the fee vault.
    /// @dev Legacy full list. Use feeTaxAssetsPage for bounded reads as the set grows.
    /// @return All registered token addresses. Ordering can change.
    function feeTaxAssets() external view returns (address[] memory) {
        return _taxAssets.values();
    }

    /// @notice Read pages at the same block because removing an asset can reorder the set.
    /// @param offset First index to include.
    /// @param limit Requested page size, capped at 64.
    /// @return total Number of registered assets.
    /// @return assets Requested slice, empty past the end.
    function feeTaxAssetsPage(uint256 offset, uint256 limit) external view returns (uint256 total, address[] memory assets) {
        total = _taxAssets.length();
        if (offset > total) offset = total;
        if (limit > 64) limit = 64;
        assets = _taxAssets.values(offset, offset + limit);
    }

    /// @notice Register a reviewed stock wrapper or clear the binding with zero. Does not grant a sale limit.
    /// @dev One level only. Both sides are excluded from the transfer-tax exception while paired.
    /// @param asset Underlying stock token collected as fees.
    /// @param wrapper Reviewed ERC-4626 vault for this asset, or zero to remove an existing binding.
    function setFeeWrapper(address asset, address wrapper) external onlyOwner nonReentrant {
        address old = feeWrappers[asset];
        if (old != address(0)) delete _feeUnderlying[old];
        if (wrapper != address(0)) {
            if (
                (address(feeVault) != address(0) && (asset == feeVault.krakt() || wrapper == feeVault.krakt())) || asset == wrapper
                    || asset.code.length == 0 || wrapper.code.length == 0 || asset == wrappedNative || wrapper == wrappedNative
                    || _feeUnderlying[asset] != address(0) || _feeUnderlying[wrapper] != address(0) || feeWrappers[wrapper] != address(0)
                    || feeTaxes[asset].maxTaxBps != 0 || feeTaxes[wrapper].maxTaxBps != 0 || IERC4626(wrapper).asset() != asset
            ) revert InvalidValue();
            _feeUnderlying[wrapper] = asset;
        } else if (old == address(0)) {
            revert InvalidValue();
        }
        feeWrappers[asset] = wrapper;
        emit FeeWrapperSet(asset, wrapper);
    }

    /// @notice Pin a tax allowance to one reviewed direct pair. All three setting values must be zero to clear it.
    /// @dev This never grants, changes or resets the fee vault's spending limit, price reference or cooldown.
    /// @param asset Taxed ERC-20 input.
    /// @param venue Registered constant-product factory.
    /// @param pool Pair for the asset and the quote, using wrapped ETH for ETH.
    /// @param maxTaxBps Maximum permitted loss in basis points, at most 500.
    function setFeeTax(address asset, address venue, address pool, uint16 maxTaxBps) external onlyOwner nonReentrant {
        if (asset == address(0)) revert InvalidValue();
        if (maxTaxBps == 0) {
            if (venue != address(0) || pool != address(0)) revert InvalidValue();
            delete feeTaxes[asset];
            _taxAssets.remove(asset);
        } else {
            if (
                (address(feeVault) != address(0) && asset == feeVault.krakt()) || feeWrappers[asset] != address(0)
                    || _feeUnderlying[asset] != address(0) || maxTaxBps > 500 || asset.code.length == 0 || asset == wrappedNative
                    || wrappedNative.code.length == 0
            ) {
                revert InvalidValue();
            }
            _checkTaxPair(asset, wrappedNative, venue, pool);
            _taxAssets.add(asset);
            feeTaxes[asset] = FeeTax(venue, pool, maxTaxBps);
        }
        emit FeeTaxSet(asset, venue, pool, maxTaxBps);
    }

    /// @dev Check the pinned pair against the current venue, factory and token ordering at approval and on every use.
    function _checkTaxPair(address asset, address output, address venue, address pool) private view {
        if (venues[venue].kind != Kind.Pair || pool.code.length == 0) revert InvalidRoute();
        address listed =
            abi.decode(Address.functionStaticCall(venue, abi.encodeWithSignature("getPair(address,address)", asset, output)), (address));
        (address a, address b) = asset < output ? (asset, output) : (output, asset);
        if (listed != pool || IPairPool(pool).token0() != a || IPairPool(pool).token1() != b) revert InvalidRoute();
    }

    /// @notice Allows or blocks a reviewed intermediate token for fee conversions. ETH and WETH are always available.
    /// @param token The intermediate ERC-20 token.
    /// @param allowed Whether the fee operator may route through this token.
    function setFeeBridge(address token, bool allowed) external onlyOwner {
        if (token == address(0) || token == wrappedNative || (allowed && token.code.length == 0)) revert InvalidValue();
        feeBridges[token] = allowed;
        emit FeeBridgeSet(token, allowed);
    }

    /// @notice Sets conversion permission for an external v4 hook.
    /// @dev Platform hooks must use the market exit checks and cannot join this allowlist.
    /// @param hook The v4 hook.
    /// @param allowed Whether the fee operator may route through pools using this hook.
    function setFeeHook(address hook, bool allowed) external onlyOwner {
        if (hook == address(0) || (allowed && (hook.code.length == 0 || _platformHooks[hook]))) revert InvalidValue();
        feeHooks[hook] = allowed;
        emit FeeHookSet(hook, allowed);
    }

    /// @notice Changes only the router fee. Hook rates are independent.
    /// @param bps The new rate in basis points, from 0 to 100 inclusive.
    function setPlatformFeeBps(uint16 bps) external onlyOwner {
        if (bps > Types.MAX_PLATFORM_FEE_BPS) revert InvalidValue();
        emit PlatformFeeChanged(platformFeeBps, bps);
        platformFeeBps = bps;
    }

    /// @notice Changes the router fee recipient independently of market hook fees.
    /// @param to Vault for signed reward allocation, another address for direct payment, or zero to disable the fee.
    function setFeeTo(address to) external onlyOwner {
        feeTo = to;
        emit FeeToSet(to);
    }
}
