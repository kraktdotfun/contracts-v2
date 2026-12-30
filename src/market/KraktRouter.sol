// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktFactory} from "../core/KraktFactory.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {KraktReferrals} from "../fees/KraktReferrals.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLock} from "./KraktLock.sol";
import {KraktLiquidity} from "./KraktLiquidity.sol";

/// @title IFeeLedgerHook
/// @custom:project Krakt
/// @notice Resolves the vault that processes signed rewards for the default hook.
interface IFeeLedgerHook {
    /// @notice The fee vault the hook records into.
    /// @return Contract accounting for platform credits and project fees.
    function feeLedger() external view returns (KraktFeeVault);
}

/// @title ILaunchSecond
/// @custom:project Krakt
/// @notice The hook call that ends the launch transaction's right to buy in the launch second.
interface ILaunchSecond {
    /// @notice Gives up the buy the current launch transaction may still make.
    function closeLaunchBuy() external;
}

/// @title KraktRouter
/// @custom:project Krakt
/// @notice Launches Krakt markets and settles exact-input and exact-output trades through Uniswap v4.
/// @dev The router records the trader and holder in transient storage for the duration of settlement. Exact-input
/// trades must fill completely. A bundled creator purchase and any requested lock complete in the same transaction
/// as the launch. Signed orders let another account pay for a launch or a buy, for the signer only.
contract KraktRouter is IUnlockCallback, ReentrancyGuardTransient, EIP712 {
    using SafeERC20 for IERC20;

    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @dev Transient address attributed to the active swap by msgSender().
    bytes32 private constant TRADER_SLOT = 0x0c07e115b7454eef7deb9b52ad5f7322b468ce35322be01a0a86564b884f7706;
    /// @dev Transient address of the token recipient on buys or the seller on sells.
    bytes32 private constant HOLDER_SLOT = 0xdd1aa409ad7219eceba108cac1797e03bbc9f0e52895f97ea0bcf4cddc9e6724;

    /// @notice Internal purchase request shared by direct, sponsored and launch buys.
    /// @dev The payer supplies the quote. The hook sees the recipient as holder and the trader as buyer.
    struct BuyReq {
        /// @notice Account funding the purchase.
        address payer;

        /// @notice Account receiving the tokens, including a lock box for a locked first buy.
        address recipient;

        /// @notice Market token to acquire.
        address token;

        /// @notice Exact input or maximum cost in quote base units.
        uint256 amountIn;

        /// @notice Minimum acceptable output in token base units.
        uint256 minTokensOut;

        /// @notice Optional legacy registry binding. The vault requires a separate proof for rewards.
        address referrer;

        /// @notice Account attributed to this purchase.
        address trader;

        /// @notice Requested token output, or zero for an exact-input purchase.
        uint256 exactOut;
    }

    /// @notice Trade instructions committed to by an optional reward proof.
    struct RewardOrder {
        /// @notice Market token to buy or sell.
        address token;
        /// @notice True to spend the market quote, false to sell market tokens.
        bool isBuy;
        /// @notice Exact input or maximum spend in input asset base units.
        uint256 amountIn;
        /// @notice Minimum or exact output in output asset base units. Must be positive.
        uint256 minOut;
        /// @notice Account to receive the output.
        address recipient;
        /// @notice Last Unix timestamp in seconds at which the trade may execute.
        uint256 deadline;
        /// @notice True to request exactly minOut and spend at most amountIn.
        bool exactOutput;
    }

    /// @notice Creator's signed authorization for a caller-funded launch and optional first buy.
    struct LaunchOrder {
        /// @notice The signer, who becomes the market's creator and receives the first buy.
        address creator;
        /// @notice Quote for the first buy, in the market's quote token, paid by the caller. Zero for no buy.
        uint256 amountIn;
        /// @notice Least tokens the first buy must return.
        uint256 minTokensOut;
        /// @notice Referrer to bind to the creator, or zero.
        address referrer;
        /// @notice Any number the creator has not used before.
        uint256 nonce;
        /// @notice Unix time, in seconds, after which the order is void.
        uint256 deadline;
    }

    /// @notice What a trader signs so that someone else can buy for them.
    struct BuyOrder {
        /// @notice The signer, who receives the tokens.
        address trader;
        /// @notice The market's token.
        address token;
        /// @notice Quote to spend, in the market's quote token, paid by the caller.
        uint256 amountIn;
        /// @notice Least tokens to receive.
        uint256 minTokensOut;
        /// @notice Optional registry binding for the trader. This field alone confers no fee credit.
        address referrer;
        /// @notice Any number the trader has not used before.
        uint256 nonce;
        /// @notice Unix time, in seconds, after which the order is void.
        uint256 deadline;
    }

    /// @notice EIP-712 type hash of a signed launch. `configHash` is `keccak256(abi.encode(tokenConfig, config))`.
    bytes32 public constant LAUNCH_ORDER_TYPEHASH = keccak256(
        "LaunchOrder(bytes32 configHash,address creator,uint256 amountIn,uint256 minTokensOut,address referrer,uint256 nonce,uint256 deadline)"
    );
    /// @notice EIP-712 type hash of a signed buy.
    bytes32 public constant BUY_ORDER_TYPEHASH = keccak256(
        "BuyOrder(address trader,address token,uint256 amountIn,uint256 minTokensOut,address referrer,uint256 nonce,uint256 deadline)"
    );
    /// @notice Whether a signer's nonce was used by an order or cancelled.
    mapping(address signer => mapping(uint256 nonce => bool used)) public nonceUsed;

    /// @notice The launch factory.
    KraktFactory public immutable factory;
    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @notice The Uniswap v4 pool manager.
    IPoolManager public immutable poolManager;
    /// @notice Legacy referral registry. A binding alone confers no platform fee credit.
    KraktReferrals public immutable referrals;
    /// @notice The KraktLock used for locked launch buys. Zero disables locked launch buys.
    KraktLock public immutable creatorLock;
    /// @notice Adapter whose pool keys the router builds locally, without a call, or zero for none. For a market on
    /// any other adapter the router calls that adapter's `poolKey`.
    address public immutable defaultAdapter;
    /// @notice Hook of `defaultAdapter`'s pools. Zero when there is no default adapter.
    address public immutable defaultHook;
    /// @notice Tick spacing of `defaultAdapter`'s pools. Zero when there is no default adapter.
    int24 public immutable defaultTickSpacing;

    /// @notice A market was launched through the router, with or without a first buy.
    /// @param token The new market's token.
    /// @param creator The market's creator.
    /// @param quoteSpent Quote spent on the first buy, in the market's quote token. Zero with no buy.
    /// @param tokensOut Tokens bought. Zero with no buy.
    event LaunchAndBuy(address indexed token, address indexed creator, uint256 quoteSpent, uint256 tokensOut);

    /// @notice A signer used up one of their order nonces without trading.
    /// @param signer Account revoking its order authorization.
    /// @param nonce Order nonce invalidated for this signer.
    event OrderCancelled(address indexed signer, uint256 nonce);

    /// @notice The transaction deadline has passed.
    error Expired();
    /// @notice The ETH attached to a purchase differs from the required native input, or ETH accompanied an ERC-20
    /// purchase.
    error InvalidValue();
    /// @notice The amount or recipient is invalid, or the bundled purchase conflicts with the lock settings.
    error InvalidAmount();
    /// @notice The token has no registered market.
    error UnknownMarket();
    /// @notice A trade returns less than the caller's minimum, or a buy returns zero tokens.
    /// @param actual Output of the trade, in the output asset's base units.
    /// @param minimum The minimum the caller asked for.
    error MinimumOutput(uint256 actual, uint256 minimum);
    /// @notice An exact-input swap consumed less than the requested input.
    error PartialFill();
    /// @notice Pool manager settlement or swap deltas do not match the expected amounts.
    error BadAccounting();
    /// @notice A signed order was already used or cancelled, or its signature is not the signer's.
    error InvalidOrder();
    /// @notice `unlockCallback` or `receive` is not called by the pool manager.
    error Unauthorized();
    /// @notice Returning unspent native ETH to the buyer of an exact-output buy fails.
    error NativeTransferFailed();
    /// @notice The router's ERC-20 balance increase did not match the requested quote input.
    error TaxedQuote();

    /// @notice Creates the router and, when a default adapter is given, reads its hook and tick spacing once.
    /// @param factory_ The launch factory.
    /// @param marketCore_ The market registry.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param referrals_ The referral registry.
    /// @param creatorLock_ The KraktLock, or zero to disable locked launch buys.
    /// @param defaultAdapter_ The adapter whose pool keys are built locally, or zero for none.
    constructor(
        KraktFactory factory_,
        KraktMarket marketCore_,
        IPoolManager poolManager_,
        KraktReferrals referrals_,
        KraktLock creatorLock_,
        KraktLiquidity defaultAdapter_
    ) EIP712("Krakt Router", "2") {
        factory = factory_;
        marketCore = marketCore_;
        poolManager = poolManager_;
        referrals = referrals_;
        creatorLock = creatorLock_;
        defaultAdapter = address(defaultAdapter_);
        if (address(defaultAdapter_) != address(0)) {
            defaultHook = defaultAdapter_.hook();
            defaultTickSpacing = defaultAdapter_.tickSpacing();
        }
    }

    /// @notice The trader of the swap in progress, read by the hook for fee attribution and referrals.
    /// @dev Set in transient storage just before the pool manager is unlocked and cleared right after.
    /// @return trader The trader, or zero outside a router swap.
    function msgSender() public view returns (address trader) {
        assembly ("memory-safe") {
            trader := tload(TRADER_SLOT)
        }
    }

    /// @notice Returns the account receiving the purchase or supplying the tokens being sold.
    /// @dev A locked first buy reports the creator's lock box. The router clears this value after settlement.
    /// @return wallet The wallet, or zero outside a router swap.
    function holder() public view returns (address wallet) {
        assembly ("memory-safe") {
            wallet := tload(HOLDER_SLOT)
        }
    }

    /// @notice Creates a market and optionally buys tokens for the caller in one transaction.
    /// @dev A zero purchase requires zero value, minimum output, lock and vesting periods. Otherwise the creator or
    /// the lock box receives the tokens. Everyone else can buy from the next second (see `KraktHook`).
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @param amountIn Quote for the first buy, in the market's quote token. Zero for no buy. Sent as `msg.value`
    /// for a native quote, or pulled from the caller for an ERC-20 quote.
    /// @param minTokensOut Least tokens the first buy must return.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the creator, or zero.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought.
    function launchAndBuy(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        uint256 amountIn,
        uint256 minTokensOut,
        uint256 deadline,
        address referrer
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        return _launchAndBuy(msg.sender, tokenConfig, config, amountIn, minTokensOut, referrer);
    }

    /// @notice Launches a market and optionally attributes rewards on the creator's first buy.
    /// @dev The order hash is keccak256(abi.encode(tokenConfig, config, amountIn, minTokensOut, deadline)).
    /// @param tokenConfig New token's name, symbol and metadata.
    /// @param config Market settings and any lock or vesting terms.
    /// @param amountIn Quote to spend in base units, or zero to skip the purchase.
    /// @param minTokensOut Minimum market tokens to receive in base units, or zero without a purchase.
    /// @param deadline Last Unix timestamp in seconds at which the launch may execute.
    /// @param proof Optional vault attribution signed for the caller and launch order hash.
    /// @return token Address of the newly launched token.
    /// @return quoteSpent Quote spent on the first buy in base units.
    /// @return tokensOut Token units delivered to the creator or lock box.
    function launchAndBuyWithRewards(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        uint256 amountIn,
        uint256 minTokensOut,
        uint256 deadline,
        bytes calldata proof
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        bytes32 orderHash = keccak256(abi.encode(tokenConfig, config, amountIn, minTokensOut, deadline));
        KraktFeeVault ledger = _openRewards(msg.sender, orderHash, proof);
        (token, quoteSpent, tokensOut) = _launchAndBuy(msg.sender, tokenConfig, config, amountIn, minTokensOut, address(0));
        if (address(ledger) != address(0)) ledger.closeAttribution();
    }

    /// @notice Creates a market for a creator who signed the launch, paid for by the caller.
    /// @dev The caller funds the launch and any first buy. The signature covers the configuration, purchase
    /// terms and referrer. Contract wallets can authorize the order through ERC-1271.
    /// @param tokenConfig Token name, symbol and metadata, as signed.
    /// @param config Launch choices, as signed.
    /// @param order The creator's order.
    /// @param signature The creator's signature over `launchOrderDigest(tokenConfig, config, order)`.
    /// @return token The new token.
    /// @return quoteSpent Quote spent on the first buy.
    /// @return tokensOut Tokens bought, sent to the creator or their lock.
    function launchAndBuyFor(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        LaunchOrder calldata order,
        bytes calldata signature
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        _useOrder(order.creator, order.nonce, order.deadline, launchOrderDigest(tokenConfig, config, order), signature);
        return _launchFor(tokenConfig, config, order);
    }

    /// @notice Executes a sponsored launch with optional rewards for the creator's first buy.
    /// @dev The attribution signer and creator authorize the same launch digest independently.
    /// @param tokenConfig Token details covered by the creator's signature.
    /// @param config Signed market settings and lock terms.
    /// @param order Creator, purchase limits, registry referrer, nonce and deadline.
    /// @param signature Creator's signature over launchOrderDigest(tokenConfig, config, order).
    /// @param proof Optional vault attribution for the creator and launch digest.
    /// @return token Address of the newly launched token.
    /// @return quoteSpent Quote spent by the caller in base units.
    /// @return tokensOut Token units delivered to the creator or lock box.
    function launchAndBuyForWithRewards(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        LaunchOrder calldata order,
        bytes calldata signature,
        bytes calldata proof
    ) external payable nonReentrant returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        bytes32 digest = launchOrderDigest(tokenConfig, config, order);
        _useOrder(order.creator, order.nonce, order.deadline, digest, signature);
        KraktFeeVault ledger = _openRewards(order.creator, digest, proof);
        (token, quoteSpent, tokensOut) = _launchFor(tokenConfig, config, order);
        if (address(ledger) != address(0)) ledger.closeAttribution();
    }

    /// @dev Close the same-second purchase window when the signed order omits the first buy.
    function _launchFor(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        LaunchOrder calldata order
    ) private returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        (token, quoteSpent, tokensOut) =
            _launchAndBuy(order.creator, tokenConfig, config, order.amountIn, order.minTokensOut, order.referrer);
        // Without a first buy nobody buys in the launch second, the caller included.
        if (order.amountIn == 0) {
            (address quote, address adapterAddr,) = marketCore.tradeRoute(token);
            ILaunchSecond(address(_poolKey(adapterAddr, token, quote).hooks)).closeLaunchBuy();
        }
    }

    /// @notice Buys for a trader who signed the purchase, paid for by the caller.
    /// @dev The tokens go to the trader, who is also recorded as the buyer. The caller pays the gas and the quote.
    /// @param order The trader's order.
    /// @param signature The trader's signature over `buyOrderDigest(order)`.
    /// @return quoteSpent Quote spent.
    /// @return tokensOut Tokens the trader received.
    function buyFor(BuyOrder calldata order, bytes calldata signature)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensOut)
    {
        _useOrder(order.trader, order.nonce, order.deadline, buyOrderDigest(order), signature);
        return _buy(BuyReq(msg.sender, order.trader, order.token, order.amountIn, order.minTokensOut, order.referrer, order.trader, 0));
    }

    /// @notice Buys tokens for the signing trader with caller funding and optional rewards.
    /// @param order Signed purchase terms, including the trader who receives the tokens.
    /// @param signature Trader's signature over buyOrderDigest(order).
    /// @param proof Optional vault attribution for the trader and purchase digest.
    /// @return quoteSpent Quote spent by the caller in base units.
    /// @return tokensOut Token units delivered to the trader.
    function buyForWithRewards(BuyOrder calldata order, bytes calldata signature, bytes calldata proof)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensOut)
    {
        bytes32 digest = buyOrderDigest(order);
        _useOrder(order.trader, order.nonce, order.deadline, digest, signature);
        KraktFeeVault ledger = _openRewards(order.trader, digest, proof);
        (quoteSpent, tokensOut) =
            _buy(BuyReq(msg.sender, order.trader, order.token, order.amountIn, order.minTokensOut, order.referrer, order.trader, 0));
        if (address(ledger) != address(0)) ledger.closeAttribution();
    }

    /// @notice Cancels signed orders of the caller by their nonces, whether or not they were signed yet.
    /// @param nonces The nonces to use up.
    function cancelOrders(uint256[] calldata nonces) external {
        for (uint256 i; i < nonces.length; ++i) {
            nonceUsed[msg.sender][nonces[i]] = true;
            emit OrderCancelled(msg.sender, nonces[i]);
        }
    }

    /// @notice The EIP-712 digest a creator signs for `launchAndBuyFor`.
    /// @param tokenConfig Token name, symbol and metadata of the launch.
    /// @param config Launch choices.
    /// @param order The creator's order.
    /// @return Domain-bound hash covering the launch configuration and the purchase order.
    function launchOrderDigest(
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        LaunchOrder calldata order
    ) public view returns (bytes32) {
        bytes32 configHash = keccak256(abi.encode(tokenConfig, config));
        return _hashTypedDataV4(keccak256(abi.encode(LAUNCH_ORDER_TYPEHASH, configHash, order)));
    }

    /// @notice The EIP-712 digest a trader signs for `buyFor`.
    /// @param order The trader's order.
    /// @return Domain-bound hash of the authorized purchase terms.
    function buyOrderDigest(BuyOrder calldata order) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(BUY_ORDER_TYPEHASH, order)));
    }

    /// @dev Accepts one signed order once.
    function _useOrder(address signer, uint256 nonce, uint256 deadline, bytes32 digest, bytes calldata signature) private {
        if (block.timestamp > deadline) revert Expired();
        if (signer == address(0) || nonceUsed[signer][nonce]) revert InvalidOrder();
        nonceUsed[signer][nonce] = true;
        if (!SignatureChecker.isValidSignatureNow(signer, digest, signature)) revert InvalidOrder();
    }

    /// @notice Spends a fixed quote amount to buy market tokens.
    /// @dev Native buys require matching msg.value. ERC-20 buys require the full input to reach the router. A
    /// partial fill, zero output or output below the minimum reverts.
    /// @param token The market's token.
    /// @param amountIn Quote to spend, in the market's quote token. Sent as `msg.value` for a native quote, or
    /// pulled from the caller for an ERC-20 quote.
    /// @param minTokensOut Least tokens to receive.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @return quoteSpent Quote actually spent.
    /// @return tokensOut Tokens received.
    function buyExactInput(address token, uint256 amountIn, uint256 minTokensOut, address recipient, uint256 deadline, address referrer)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidAmount();
        return _buy(BuyReq(msg.sender, recipient, token, amountIn, minTokensOut, referrer, msg.sender, 0));
    }

    /// @notice Buys or sells with optional signed rewards. An invalid proof leaves the trade unattributed.
    /// @dev The order commitment is keccak256(abi.encode(order)). The trader is always the caller.
    /// @param order Market, direction, amounts, recipient, deadline and fill mode.
    /// @param proof Optional vault attribution for the caller and order hash.
    /// @return spent Input spent in base units.
    /// @return received Output delivered in base units.
    function tradeWithRewards(RewardOrder calldata order, bytes calldata proof)
        external
        payable
        nonReentrant
        returns (uint256 spent, uint256 received)
    {
        return _tradeWithRewards(order, proof);
    }

    /// @notice Attempts an EIP-2612 permit before executing a trade with optional rewards.
    /// @dev Skips permits for native input. If the permit fails the router can use an existing allowance.
    /// @param order Trade instructions committed to by keccak256(abi.encode(order)).
    /// @param permitDeadline Unix timestamp in seconds after which the permit expires.
    /// @param v Permit signature recovery identifier.
    /// @param r Permit signature r component.
    /// @param s Permit signature s component.
    /// @param proof Optional vault attribution for the caller and order hash.
    /// @return spent Input spent in base units.
    /// @return received Output delivered in base units.
    function tradeWithPermitAndRewards(
        RewardOrder calldata order,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s,
        bytes calldata proof
    ) external payable nonReentrant returns (uint256 spent, uint256 received) {
        address asset = order.token;
        if (order.isBuy) (asset,,) = marketCore.tradeRoute(order.token);
        if (asset != address(0)) {
            try IERC20Permit(asset).permit(msg.sender, address(this), order.amountIn, permitDeadline, v, r, s) {} catch {}
        }
        return _tradeWithRewards(order, proof);
    }

    /// @dev Only call the vault for correctly sized proofs. The vault verifies the signature and nonce.
    function _openRewards(address trader, bytes32 orderHash, bytes calldata proof) private returns (KraktFeeVault ledger) {
        if (proof.length == 225 && defaultHook != address(0)) {
            ledger = IFeeLedgerHook(defaultHook).feeLedger();
            ledger.openAttribution(trader, orderHash, proof);
        }
    }

    /// @dev Keep attribution open for one trade, including its hook settlement.
    function _tradeWithRewards(RewardOrder calldata order, bytes calldata proof) private returns (uint256 spent, uint256 received) {
        if (block.timestamp > order.deadline) revert Expired();
        if (order.recipient == address(0) || order.minOut == 0) revert InvalidAmount();
        if (!order.isBuy && msg.value != 0) revert InvalidValue();
        uint256 exactOut = order.exactOutput ? order.minOut : 0;
        if (exactOut > uint256(type(int256).max)) revert InvalidAmount();
        KraktFeeVault ledger = _openRewards(msg.sender, keccak256(abi.encode(order)), proof);
        if (order.isBuy) {
            (spent, received) =
                _buy(BuyReq(msg.sender, order.recipient, order.token, order.amountIn, order.minOut, address(0), msg.sender, exactOut));
        } else {
            (spent, received) = _sell(order.token, order.amountIn, order.minOut, order.recipient, exactOut);
        }
        if (address(ledger) != address(0)) ledger.closeAttribution();
    }

    /// @notice Buys an exact number of market tokens subject to a maximum quote cost.
    /// @dev The caller supplies the maximum upfront. Settlement refunds any unused quote in the same transaction.
    /// @param token The market's token.
    /// @param tokensOut Tokens to buy, in token base units. Must not be zero.
    /// @param maxQuoteIn Most quote to spend, fees included, in the market's quote token.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @return quoteSpent Quote actually spent, fees included.
    /// @return tokensReceived Tokens received.
    function buyExactOutput(address token, uint256 tokensOut, uint256 maxQuoteIn, address recipient, uint256 deadline, address referrer)
        external
        payable
        nonReentrant
        returns (uint256 quoteSpent, uint256 tokensReceived)
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0) || tokensOut == 0 || tokensOut > uint256(type(int256).max)) revert InvalidAmount();
        return _buy(BuyReq(msg.sender, recipient, token, maxQuoteIn, tokensOut, referrer, msg.sender, tokensOut));
    }

    /// @notice Buys like `buyExactInput`, first applying an EIP-2612 permit on an ERC-20 quote so no separate
    /// approval is needed.
    /// @dev The permit is skipped for a native quote. A failing permit is ignored, so a permit already used by
    /// someone who front-ran it cannot block the buy. The transfer still needs a sufficient allowance.
    /// @param token The market's token.
    /// @param amountIn Quote to spend, in the market's quote token. Also the permit amount.
    /// @param minTokensOut Least tokens to receive.
    /// @param recipient Receiver of the tokens. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param referrer Referrer to bind to the caller, or zero.
    /// @param permitDeadline The permit's deadline, as Unix time in seconds.
    /// @param v The permit signature's `v`.
    /// @param r The permit signature's `r`.
    /// @param s The permit signature's `s`.
    /// @return quoteSpent Quote actually spent.
    /// @return tokensOut Tokens received.
    function buyExactInputWithPermit(
        address token,
        uint256 amountIn,
        uint256 minTokensOut,
        address recipient,
        uint256 deadline,
        address referrer,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external payable nonReentrant returns (uint256 quoteSpent, uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidAmount();
        (address quote,, uint64 launchTimestamp) = marketCore.tradeRoute(token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (quote != address(0)) {
            try IERC20Permit(quote).permit(msg.sender, address(this), amountIn, permitDeadline, v, r, s) {} catch {}
        }
        return _buy(BuyReq(msg.sender, recipient, token, amountIn, minTokensOut, referrer, msg.sender, 0));
    }

    /// @notice Sells a fixed amount of market tokens for the market's quote asset.
    /// @dev Pulls tokens from the caller and requires a full fill. For ERC-20 quotes, the minimum applies to the
    /// recipient's measured balance increase.
    /// @param token The market's token.
    /// @param amountIn Tokens to sell.
    /// @param minQuoteOut Least quote to receive, in the market's quote token. Must not be zero.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @return tokensSpent Tokens sold.
    /// @return quoteOut Quote received.
    function sellExactInput(address token, uint256 amountIn, uint256 minQuoteOut, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 tokensSpent, uint256 quoteOut)
    {
        if (block.timestamp > deadline) revert Expired();
        return _sell(token, amountIn, minQuoteOut, recipient, 0);
    }

    /// @notice Sells only the tokens needed to deliver the requested net quote amount.
    /// @dev The router pulls the actual input during settlement. The seller needs a balance and allowance for that
    /// amount. The call reverts if the cost exceeds the maximum.
    /// @param token The market's token.
    /// @param quoteOut Quote to receive after fees, in the market's quote token. Must not be zero.
    /// @param maxTokensIn Most tokens to sell.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @return tokensSpent Tokens sold.
    /// @return quoteReceived Quote received.
    function sellExactOutput(address token, uint256 quoteOut, uint256 maxTokensIn, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 tokensSpent, uint256 quoteReceived)
    {
        if (block.timestamp > deadline) revert Expired();
        if (quoteOut > uint256(type(int256).max)) revert InvalidAmount();
        return _sell(token, maxTokensIn, quoteOut, recipient, quoteOut);
    }

    /// @notice Sells like `sellExactInput`, first applying an EIP-2612 permit on the market token so no separate
    /// approval is needed.
    /// @dev A failing permit is ignored, so a permit already used by someone who front-ran it cannot block the
    /// sale.
    /// @param token The market's token.
    /// @param amountIn Tokens to sell. Also the permit amount.
    /// @param minQuoteOut Least quote to receive, in the market's quote token. Must not be zero.
    /// @param recipient Receiver of the quote. Must not be zero.
    /// @param deadline Unix time, in seconds, after which the call reverts.
    /// @param permitDeadline The permit's deadline, as Unix time in seconds.
    /// @param v The permit signature's `v`.
    /// @param r The permit signature's `r`.
    /// @param s The permit signature's `s`.
    /// @return tokensSpent Tokens sold.
    /// @return quoteOut Quote received.
    function sellExactInputWithPermit(
        address token,
        uint256 amountIn,
        uint256 minQuoteOut,
        address recipient,
        uint256 deadline,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant returns (uint256 tokensSpent, uint256 quoteOut) {
        if (block.timestamp > deadline) revert Expired();
        try IERC20Permit(token).permit(msg.sender, address(this), amountIn, permitDeadline, v, r, s) {} catch {}
        return _sell(token, amountIn, minQuoteOut, recipient, 0);
    }

    /// @notice Settles a single router swap during a PoolManager unlock.
    /// @dev Only PoolManager may call. Prepaid swaps recover unused input after settlement. Exact-output sells pull
    /// only the actual input from the payer after the swap.
    /// @param data ABI-encoded pool key, token, quote, direction, largest input, exact output (or zero), price
    /// limit, recipient and payer (or zero).
    /// @return ABI-encoded input spent and output received.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        (
            PoolKey memory key,
            address token,
            address quote,
            bool isBuy,
            uint256 amount,
            uint256 exactOut,
            uint160 priceLimit,
            address recipient,
            address payer
        ) = abi.decode(data, (PoolKey, address, address, bool, uint256, uint256, uint160, address, address));

        Currency input = Currency.wrap(isBuy ? quote : token);
        Currency output = Currency.wrap(isBuy ? token : quote);

        if (payer == address(0)) {
            poolManager.sync(input);
            uint256 paid;
            if (input.isAddressZero()) {
                paid = poolManager.settle{value: amount}();
            } else {
                IERC20(Currency.unwrap(input)).safeTransfer(address(poolManager), amount);
                paid = poolManager.settle();
            }
            if (paid != amount) revert BadAccounting();
        }

        bool zeroForOne = Currency.unwrap(key.currency0) == Currency.unwrap(input);
        int256 specified = exactOut == 0 ? -int256(amount) : int256(exactOut);
        BalanceDelta delta = poolManager.swap(key, SwapParams(zeroForOne, specified, priceLimit), bytes(""));
        int128 inputDelta = zeroForOne ? delta.amount0() : delta.amount1();
        int128 outputDelta = zeroForOne ? delta.amount1() : delta.amount0();
        if (inputDelta >= 0 || outputDelta <= 0) revert BadAccounting();
        uint256 spent = uint256(uint128(-inputDelta));
        uint256 received = uint256(uint128(outputDelta));
        if (spent > amount) revert BadAccounting();
        // Exact-output sells pull the measured debt, leaving unused allowance with the seller.
        if (payer != address(0)) {
            poolManager.sync(input);
            IERC20(Currency.unwrap(input)).safeTransferFrom(payer, address(poolManager), spent);
            if (poolManager.settle() != spent) revert BadAccounting();
        } else {
            int256 credit = TransientStateLibrary.currencyDelta(poolManager, address(this), input);
            if (credit > 0) poolManager.take(input, address(this), uint256(credit));
        }

        if (output.isAddressZero()) {
            poolManager.take(output, recipient, received);
        } else {
            IERC20 out = IERC20(Currency.unwrap(output));
            uint256 before = out.balanceOf(recipient);
            poolManager.take(output, recipient, received);
            uint256 afterTake = out.balanceOf(recipient);
            received = afterTake > before ? afterTake - before : 0;
        }
        return abi.encode(spent, received);
    }

    /// @dev Reject inconsistent payment and lock inputs before launching. Any failed purchase or lock reverts the
    /// entire launch.
    function _launchAndBuy(
        address creator,
        KraktFactory.TokenConfig calldata tokenConfig,
        KraktFactory.LaunchConfig calldata config,
        uint256 amountIn,
        uint256 minTokensOut,
        address referrer
    ) private returns (address token, uint256 quoteSpent, uint256 tokensOut) {
        if (amountIn == 0 && (minTokensOut != 0 || msg.value != 0 || config.lockDuration != 0 || config.vestDuration != 0)) {
            revert InvalidAmount();
        }
        (token,) = factory.launchFor(creator, tokenConfig, config);
        (quoteSpent, tokensOut) =
            _finishLaunchBuy(creator, token, config.lockDuration, config.vestDuration, amountIn, minTokensOut, referrer);
    }

    /// @dev With no purchase, only attempt a referral binding. Otherwise send tokens directly to the creator or the
    /// deterministic lock box before recording the lock.
    function _finishLaunchBuy(
        address creator,
        address token,
        uint32 lockDuration,
        uint32 vestDuration,
        uint256 amountIn,
        uint256 minTokensOut,
        address referrer
    ) private returns (uint256 quoteSpent, uint256 tokensOut) {
        if (amountIn == 0) {
            if (referrer != address(0)) {
                try referrals.tryBind(creator, referrer) {} catch {}
            }
        } else if (lockDuration == 0) {
            if (vestDuration != 0) revert InvalidAmount();
            (quoteSpent, tokensOut) = _buy(BuyReq(msg.sender, creator, token, amountIn, minTokensOut, referrer, creator, 0));
        } else {
            if (address(creatorLock) == address(0)) revert InvalidAmount();
            (quoteSpent, tokensOut) =
                _buy(BuyReq(msg.sender, creatorLock.boxFor(token), token, amountIn, minTokensOut, referrer, creator, 0));
            creatorLock.lock(token, creator, tokensOut, lockDuration, vestDuration);
        }
        emit LaunchAndBuy(token, creator, quoteSpent, tokensOut);
    }

    /// @dev Collect quote input, attempt referral binding and expose the trader during the unlock. Enforce the
    /// requested fill and return unused quote to the payer.
    function _buy(BuyReq memory req) private returns (uint256 quoteSpent, uint256 tokensOut) {
        (address quote, address adapterAddr, uint64 launchTimestamp) = marketCore.tradeRoute(req.token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (req.amountIn == 0 || req.amountIn > uint256(type(int256).max)) revert InvalidAmount();

        if (quote == address(0) ? msg.value != req.amountIn : msg.value != 0) revert InvalidValue();

        if (quote != address(0)) {
            uint256 beforeBal = IERC20(quote).balanceOf(address(this));
            IERC20(quote).safeTransferFrom(req.payer, address(this), req.amountIn);
            if (IERC20(quote).balanceOf(address(this)) - beforeBal != req.amountIn) revert TaxedQuote();
        }

        if (req.referrer != address(0)) {
            try referrals.tryBind(req.trader, req.referrer) {} catch {}
        }

        PoolKey memory key = _poolKey(adapterAddr, req.token, quote);
        bool zeroForOne = Currency.unwrap(key.currency0) == quote;

        uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        _setTrader(req.trader, req.recipient);
        (quoteSpent, tokensOut) = abi.decode(
            poolManager.unlock(abi.encode(key, req.token, quote, true, req.amountIn, req.exactOut, priceLimit, req.recipient, address(0))),
            (uint256, uint256)
        );
        _setTrader(address(0), address(0));
        if (tokensOut == 0 || tokensOut < req.minTokensOut) revert MinimumOutput(tokensOut, req.minTokensOut);
        if (req.exactOut == 0) {
            if (quoteSpent != req.amountIn) revert PartialFill();
        } else {
            _refund(quote, req.payer, req.amountIn - quoteSpent);
        }
    }

    /// @dev Runs one sell for the caller and has the pool manager pay the quote to `recipient`. `exactOut` zero
    /// pulls `amountIn` first and sells all of it or reverts. Otherwise the sell asks for exactly `exactOut` quote
    /// after fees, may use up to `amountIn` tokens, and the pool manager is paid only the tokens used, straight
    /// from the caller after the swap.
    function _sell(address token, uint256 amountIn, uint256 minQuoteOut, address recipient, uint256 exactOut)
        private
        returns (uint256 tokensSpent, uint256 quoteOut)
    {
        if (recipient == address(0) || minQuoteOut == 0) revert InvalidAmount();
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        (address quote, address adapterAddr, uint64 launchTimestamp) = marketCore.tradeRoute(token);
        if (launchTimestamp == 0) revert UnknownMarket();
        if (exactOut == 0) IERC20(token).safeTransferFrom(msg.sender, address(this), amountIn);

        PoolKey memory key = _poolKey(adapterAddr, token, quote);
        bool zeroForOne = Currency.unwrap(key.currency0) == token;
        uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        _setTrader(msg.sender, msg.sender);
        (tokensSpent, quoteOut) = abi.decode(
            poolManager.unlock(
                abi.encode(key, token, quote, false, amountIn, exactOut, priceLimit, recipient, exactOut == 0 ? address(0) : msg.sender)
            ),
            (uint256, uint256)
        );
        _setTrader(address(0), address(0));
        if (quoteOut < minQuoteOut) revert MinimumOutput(quoteOut, minQuoteOut);
        if (exactOut == 0 && tokensSpent != amountIn) revert PartialFill();
    }

    /// @dev Sends `amount` of the quote to `to`. Reverts with `NativeTransferFailed` when `to` refuses native ETH.
    function _refund(address quote, address to, uint256 amount) private {
        if (amount == 0) return;
        if (quote == address(0)) {
            (bool sent,) = payable(to).call{value: amount}("");
            if (!sent) revert NativeTransferFailed();
        } else {
            IERC20(quote).safeTransfer(to, amount);
        }
    }

    /// @dev Markets on the default adapter get their key built locally, matching the adapter's `poolKey`, to save
    /// an external call.
    function _poolKey(address adapterAddr, address token, address quote) private view returns (PoolKey memory) {
        if (defaultAdapter != address(0) && adapterAddr == defaultAdapter) {
            (address c0, address c1) = token < quote ? (token, quote) : (quote, token);
            return PoolKey(Currency.wrap(c0), Currency.wrap(c1), 0, defaultTickSpacing, IHooks(defaultHook));
        }
        return KraktLiquidity(payable(adapterAddr)).poolKey(token);
    }

    /// @dev Writes `msgSender` and `holder` to transient storage. Zeros clear them.
    function _setTrader(address trader, address wallet) private {
        assembly ("memory-safe") {
            tstore(TRADER_SLOT, trader)
            tstore(HOLDER_SLOT, wallet)
        }
    }

    /// @notice Accepts native ETH from the pool manager only.
    receive() external payable {
        if (msg.sender != address(poolManager)) revert Unauthorized();
    }
}
