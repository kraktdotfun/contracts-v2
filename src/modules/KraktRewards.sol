// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {NonzeroDeltaCount} from "@uniswap/v4-core/src/libraries/NonzeroDeltaCount.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title IHookWake
/// @custom:project Krakt
/// @notice Schedules automatic payout work on the trading hook.
interface IHookWake {
    /// @notice Asks the hook to check whether the market module has work ready or needs a later wake-up.
    /// @param token The market token.
    function wakeModule(address token) external;
}

/// @title IFeeLedgerFlush
/// @custom:project Krakt
/// @notice Redeems creator fees recorded by the platform vault.
interface IFeeLedgerFlush {
    /// @notice Sends all pending creator fees for `token` to its registered module without a minimum.
    /// @dev Anyone may call. Opens its own pool manager unlock, so it cannot run inside a trade.
    /// @param token The market token.
    /// @return amount Quote amount sent, in quote base units. Zero when nothing is pending or the market has no
    /// module.
    function flushProjectFees(address token) external returns (uint256 amount);
}

/// @title KraktRewards
/// @custom:project Krakt
/// @notice Allocates creator fees to payout wallets, token holders or a verified social account in the market quote.
/// @dev Each clone holds one market's credits in raw quote units. Automatic payouts use bounded batches.
/// Beneficiaries can claim smaller balances directly. Platform fee distributions are accounted for separately.
contract KraktRewards is ReentrancyGuardTransient {
    /// @notice Protocol release this module belongs to.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Maximum distinct payout wallets in the base rewards configuration.
    uint256 public constant MAX_RECIPIENTS = 5;
    /// @dev Minimum time from launch to a change of recipients or a permanent conversion to holder rewards.
    uint256 private constant REDIRECT_DELAY = 24 hours;
    /// @dev Byte offset immediately after the minimal proxy runtime.
    uint256 private constant ARGS_OFFSET = 0x2d;
    /// @dev Expected runtime size of the proxy and its six immutable argument words.
    uint256 private constant CLONE_SIZE = 0xed;
    /// @dev Maximum holders paid in a round with at least `LARGE_ROUND_GAS` remaining.
    uint256 private constant AUTO_HOLDERS = 25;
    /// @dev New distributions totaling this multiple of `minPayout` restart an idle stream's holder scan.
    /// Manual claims remain available below the automatic threshold.
    uint256 private constant HOLDER_ROUND_RESTART = 10;
    /// @dev Maximum holders paid in a lower-gas round, including jobs run during trades.
    uint256 private constant TRADE_HOLDERS = 2;
    /// @dev Maximum holder entries scanned in a lower-gas round.
    uint256 private constant TRADE_SCAN = 6;
    /// @dev Remaining gas required to use the larger scan and payment limits.
    uint256 private constant LARGE_ROUND_GAS = 1_500_000;
    /// @dev Gas kept available for each holder added to a round, so the payments that follow can complete.
    uint256 private constant GAS_PER_HOLDER = 60_000;
    /// @dev Budget for an ETH transfer, including possible account creation and failed-payment accounting.
    uint256 private constant GAS_PER_NATIVE_HOLDER = 120_000;
    /// @dev Most holder-list entries scanned in one automatic round that has at least `LARGE_ROUND_GAS` to spend.
    uint256 private constant AUTO_SCAN = 40;
    /// @dev Gas kept back so a bounded loop can finish its bookkeeping and return.
    uint256 private constant AUTO_GAS_RESERVE = 140_000;
    /// @dev Forward only the EVM value-transfer stipend during automatic ETH payouts. A wallet needing more gas can
    /// claim separately.
    uint256 private constant AUTO_NATIVE_GAS = 0;
    /// @dev Gas forwarded to the token for an automatic ERC-20 payment.
    uint256 private constant AUTO_TOKEN_GAS = 250_000;
    /// @dev Delay in seconds before retrying a failed automatic wallet or verified social payment.
    uint48 private constant AUTO_PAY_COOLDOWN = 1 hours;
    /// @dev Initial target for wallet or social payouts.
    uint8 internal constant TARGET_WALLETS = 0;
    /// @dev Permanent destination after conversion to holder rewards.
    uint8 internal constant TARGET_HOLDERS = 3;
    /// @dev Reward stream that holds the social identity escrow. Stream 0 is the main holder reward stream.
    uint8 private constant ESCROW_STREAM = 1;
    /// @dev Half the secp256k1 curve order. Signatures with a larger `s` are rejected as malleable.
    uint256 private constant SECP256K1_HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    /// @dev Type tag of the social identity claim message signed by the verifier.
    bytes32 private constant CLAIM_TYPEHASH = keccak256(
        "SocialClaim(uint256 chainId,address module,bytes32 identityHash,address payoutAccount,uint256 verificationNonce,uint64 validUntil)"
    );

    /// @notice Payout instructions encoded as a single tuple in LaunchConfig.moduleConfig.
    /// @dev The factory reads the fixed fields before the clone decodes the arrays. Social payouts and wallet
    /// payouts are mutually exclusive.
    struct Config {
        /// @notice Share of creator fees assigned to wallets or a social identity, in basis points.
        uint16 payoutBps;
        /// @notice Share of creator fees assigned to holders. Together with payoutBps this must total 10,000.
        uint16 rewardBps;
        /// @notice Hash of the social identity to verify, or zero for a market without social payouts.
        bytes32 identityHash;
        /// @notice Up to five distinct payout wallets. Empty for social and holder-only payouts.
        address[] recipients;
        /// @notice Wallet shares of the payout portion in recipient order. Must total 10,000 when wallets are
        /// configured.
        uint16[] shares;
    }

    /// @notice Allocation of new fees after any fixed payment.
    /// @dev A project split can increase `rewardBps`. Redirecting the creator share to holders instead
    /// changes `creatorTarget` while preserving the configured percentages.
    struct LaneConfig {
        /// @notice Portion of creator fees assigned to the creator target, in basis points.
        uint16 payoutBps;
        /// @notice Portion of creator fees assigned directly to holders, in basis points.
        uint16 rewardBps;
        /// @notice Whether the token supports active holder accounting, including social escrow.
        bool hasRewardToken;
        /// @notice Destination of the creator portion. Zero selects the initial configuration and 3 permanently
        /// selects holders.
        uint8 creatorTarget;
    }

    /// @notice State of the social identity payout lane.
    struct SocialState {
        /// @notice Identity bound to the launch and the verification digest.
        bytes32 identityHash;
        /// @notice Last Unix second for the first verification. Later account changes use a new signature.
        uint64 claimDeadline;
        /// @notice Earliest Unix second for another automatic creator payout attempt.
        uint48 retryAfter;
        /// @notice Most recently verified wallet, or zero before the first successful claim.
        address payoutAccount;
        /// @notice Claim sequence number included in the signed digest and incremented on success.
        uint256 verificationNonce;
    }

    /// @notice Unpaid liabilities in raw quote units.
    /// @dev The holder reserve includes amounts credited to the escrow stream. Count `escrowWaiting`
    /// separately, since these amounts have yet to enter that stream.
    struct Reserves {
        /// @notice Unpaid holder distributions across both streams, including failed holder payments.
        uint256 holder;
        /// @notice Outstanding credits to payout wallets, including former recipients.
        uint256 payout;
        /// @notice Ordinary rewards awaiting distribution to eligible supply.
        uint256 rewardWaiting;
        /// @notice Cumulative credits to the escrow stream, cleared on verification. After expiry, holder payments
        /// reduce `holder` directly and leave this counter unchanged.
        uint256 escrowTotal;
        /// @notice Social escrow awaiting distribution to eligible supply.
        uint256 escrowWaiting;
        /// @notice Unpaid quote owed to the verified social account.
        uint256 creatorOwed;
    }

    /// @notice Candidate payments and cursor position from one bounded scan of the holder list.
    struct HolderRound {
        /// @notice Candidate wallets selected for this batch.
        address[] accounts;
        /// @notice Payable quote amounts in the same order as accounts.
        uint256[] owed;
        /// @notice Number of populated entries in accounts and owed.
        uint256 found;
        /// @notice Number of holder entries examined, including those below the payout threshold.
        uint256 scanned;
        /// @notice Next holder index to examine on this stream.
        uint256 cursor;
    }

    /// @notice The singleton market registry and event emitter.
    KraktMarket public immutable marketCore;
    /// @notice The `KraktHook`. The only caller of `work`.
    address public immutable hook;
    /// @notice The `KraktFeeVault` that sends creator fees to this module.
    address public immutable feeLedger;
    /// @notice The Uniswap v4 adapter that holds the market's launch position.
    KraktLiquidity public immutable adapter;
    /// @dev The adapter's Uniswap v4 pool manager, read once at deployment. `autoPay` checks its open debts.
    address private immutable _poolManager;
    /// @notice Contract whose owner may change the verifier and the claim window on the implementation.
    Ownable public immutable governor;
    /// @dev Signer of social identity claims. Read from the implementation. A clone's own copy is unused.
    address private _verifier;
    /// @notice Manager of the wallet payout lane. Zero for a social identity lane, no payout lane, or after
    /// renouncing.
    address public manager;
    /// @notice How incoming fees are split.
    LaneConfig public laneConfig;
    /// @notice State of the social identity payout lane.
    SocialState public social;
    /// @notice Quote amounts held for each purpose.
    Reserves public reserves;
    /// @dev The first batch to attempt on the next call. Zero selects wallets or the social account and one selects
    /// holders.
    uint8 private _nextLane;
    /// @dev Position in the recipient list where the next automatic wallet payment starts searching.
    uint8 private _walletCursor;
    /// @dev Alternate ordinary and expired escrow distributions so both streams can make progress.
    bool private _payEscrowNext;
    /// @dev Set on the implementation by the constructor and on a clone by `initialize`.
    bool private _initialized;
    /// @notice Seconds to verify the first social payout account. The implementation sets the default for new
    /// markets. Each clone records the window it received at launch.
    uint64 public claimWindow;
    /// @notice Quote owed to each payout wallet, in quote base units.
    mapping(address account => uint256 amount) public payoutOwed;
    /// @notice Share of each current payout wallet, in basis points of the payout lane.
    mapping(address account => uint16 shareBps) public payoutShare;
    /// @notice Unix time, in seconds, before which a failed automatic payment to a payout wallet is not retried.
    mapping(address account => uint48 time) public payoutRetryAfter;
    /// @notice Failed automatic holder payouts available for withdrawal by account and quote asset.
    mapping(address account => mapping(address asset => uint256 amount)) public assetOwed;
    /// @dev Current payout wallets, in configuration order.
    address[] private _recipients;
    /// @dev Next holder-list index each reward stream scans.
    mapping(uint8 stream => uint256 cursor) private _holderCursor;
    /// @dev Consecutive entries scanned without finding a payable balance on each reward stream.
    mapping(uint8 stream => uint256 scans) private _quietScans;
    /// @dev New distribution counter per stream, in quote base units. Reaching `HOLDER_ROUND_RESTART`
    /// times `minPayout` resets the quiet scan count and leaves one unit in this counter.
    mapping(uint8 stream => uint256 amount) private _freshRewards;

    /// @notice The verifier that signs social identity claims changed. Emitted by the implementation only.
    /// @param previous The verifier replaced.
    /// @param next The new verifier.
    event VerifierUpdated(address indexed previous, address indexed next);
    /// @notice The implementation's claim window for future launches changed.
    /// @param previous Previous window in seconds.
    /// @param next New window in seconds.
    event ClaimWindowUpdated(uint64 previous, uint64 next);

    /// @notice `initialize` is called a second time, or on the implementation.
    error AlreadyInitialized();
    /// @notice Invalid settings, destination or recipient list, or a social claim on a market without an identity.
    error InvalidModuleConfig();
    /// @notice A hook-only function is called by another account.
    error NotHook();
    /// @notice The market record does not name this module, or does not match the settings in the clone's code.
    error NotMarket();
    /// @notice The caller is not the current payout manager.
    error NotManager();
    /// @notice An allocation change was attempted during the first 24 hours after launch.
    error StrategyLocked();
    /// @notice No eligible credit was found or `payCreator` was called before verification.
    error NothingToClaim();
    /// @notice A transfer failed or an automatic token transfer changed the count of open pool deltas.
    error TransferFailed();
    /// @notice A claim signature is malformed, malleable, or not from the verifier.
    error InvalidSignature();
    /// @notice A claim signature is past its `validUntil` time.
    error VerificationExpired();
    /// @notice A first social identity claim comes after the claim deadline.
    /// @param deadline The claim deadline, as Unix time in seconds.
    error ClaimWindowClosed(uint64 deadline);
    /// @notice Unauthorized implementation update or external attempt to call the module-only payment helper.
    error Unauthorized();

    /// @dev Restricts a function to the hook.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Deploys the implementation shared by market reward clones.
    /// @dev Marks the implementation initialized so it can never be set up as a market's module. Reverts with
    /// `InvalidModuleConfig` for a zero address or a claim window outside 1 hour to 365 days.
    /// @param marketCore_ The singleton market registry.
    /// @param hook_ The `KraktHook`.
    /// @param feeLedger_ The `KraktFeeVault`.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param verifier_ Initial signer of social identity claims.
    /// @param claimWindow_ Social identity claim window, in seconds.
    /// @param governor_ Contract whose owner may change the verifier and the claim window.
    constructor(
        KraktMarket marketCore_,
        address hook_,
        address feeLedger_,
        KraktLiquidity adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_
    ) {
        if (
            address(marketCore_) == address(0) || hook_ == address(0) || feeLedger_ == address(0)
                || address(adapter_) == address(0) || verifier_ == address(0) || address(governor_) == address(0)
        ) revert InvalidModuleConfig();
        marketCore = marketCore_;
        hook = hook_;
        feeLedger = feeLedger_;
        adapter = adapter_;
        _poolManager = address(adapter_.poolManager());
        _verifier = verifier_;
        _setClaimWindow(claimWindow_);
        governor = governor_;
        _initialized = true;
    }

    /// @notice Initializes a market's payout split and optional social claim window.
    /// @dev The clone checks its immutable arguments against the registered market before accepting the
    /// configuration. Initialization is single-use and disabled on the implementation.
    /// @param config ABI-encoded `Config`.
    function initialize(bytes calldata config) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        address market_ = market();
        address creator_ = creator();
        Types.Market memory record = marketCore.market(market_);
        if (
            record.token != market_ || record.module != address(this) || record.creator != creator_ || record.quote != quote()
                || record.startCap != startCap() || record.launchTimestamp != launchedAt()
        ) revert NotMarket();
        // A registered quote can distribute holder rewards. Exclude balances held on behalf of beneficiaries.
        if (marketCore.market(quote()).token != address(0)) RewardBase(quote()).leaveRewards();

        Config memory cfg = _readConfig(config);
        if (uint256(cfg.payoutBps) + cfg.rewardBps != Types.BPS) revert InvalidModuleConfig();

        claimWindow = KraktRewards(payable(_implementation())).claimWindow();
        bool hasSocial = cfg.identityHash != bytes32(0);
        uint64 deadline;
        if (cfg.payoutBps == 0) {
            if (hasSocial || cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
        } else if (hasSocial) {
            if (cfg.recipients.length != 0 || cfg.shares.length != 0) revert InvalidModuleConfig();
            deadline = uint64(block.timestamp) + claimWindow;
            social.identityHash = cfg.identityHash;
            social.claimDeadline = deadline;
        } else {
            manager = creator_;
            _setRecipients(cfg.recipients, cfg.shares);
        }

        laneConfig = LaneConfig({
            payoutBps: cfg.payoutBps,
            rewardBps: cfg.rewardBps,
            hasRewardToken: cfg.rewardBps != 0 || hasSocial,
            creatorTarget: TARGET_WALLETS
        });

        marketCore.emitMarketConfigured(
            market_, manager, cfg.payoutBps, cfg.rewardBps, TARGET_WALLETS, cfg.recipients, cfg.shares, cfg.identityHash, deadline
        );
    }

    /// @dev Decodes the common allocation tuple. Derived modules may initialize additional settings here.
    function _readConfig(bytes calldata config) internal virtual returns (Config memory) {
        return abi.decode(config, (Config));
    }

    /// @notice Returns the market token that tracks each holder's share of quote rewards.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The market token.
    function market() public view returns (address) {
        return address(uint160(_arg(0)));
    }

    /// @notice The account that launched the market.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return Original launch account, independent of later management changes.
    function creator() public view returns (address) {
        return address(uint160(_arg(1)));
    }

    /// @notice The market's quote. Zero means native ETH.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return Quote token address or zero for native ETH.
    function quote() public view returns (address) {
        return address(uint160(_arg(2)));
    }

    /// @notice Returns the launch cap in raw quote units before tick rounding.
    /// @return The start cap, in quote base units.
    function startCap() public view returns (uint256) {
        return _arg(3);
    }

    /// @notice Minimum automatic transfer in quote base units. Wallet payouts leave one unit credited,
    /// so they require a balance above the minimum. Direct claims have no minimum.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The payout minimum, in quote base units.
    function minPayout() public view returns (uint256) {
        return _arg(4);
    }

    /// @notice Unix launch timestamp used to enforce the initial 24-hour restriction on payout changes.
    /// @dev Read from the clone's code. Zero on the implementation.
    /// @return The launch time, as Unix time in seconds.
    function launchedAt() public view returns (uint64) {
        return uint64(_arg(5));
    }

    /// @notice Returns the signer authorized to verify social payout accounts.
    /// @dev Clones read the current signer from their implementation at verification time.
    /// @return The verifier address.
    function verifier() public view returns (address) {
        return market() == address(0) ? _verifier : KraktRewards(payable(_implementation())).verifier();
    }

    /// @notice Rotates the signer used by all clones of this implementation.
    /// @dev Only the governor's owner may call the implementation directly. Clones resolve the current signer at
    /// verification time.
    /// @param next The new verifier. Must not be zero.
    function setVerifier(address next) external {
        _requireGovernor();
        if (next == address(0)) revert InvalidModuleConfig();
        emit VerifierUpdated(_verifier, next);
        _verifier = next;
    }

    /// @notice Sets the first-verification window for future launches using this implementation.
    /// @dev Only the governor's owner may call the implementation directly. Existing deadlines remain fixed.
    /// @param next Window in seconds, between 1 hour and 365 days inclusive.
    function setClaimWindow(uint64 next) external {
        _requireGovernor();
        emit ClaimWindowUpdated(claimWindow, next);
        _setClaimWindow(next);
    }

    /// @dev Applies the same duration bounds at construction and on later implementation updates.
    function _setClaimWindow(uint64 next) private {
        if (next < 1 hours || next > 365 days) revert InvalidModuleConfig();
        claimWindow = next;
    }

    /// @dev Restricts configuration to calls by the governor owner on the implementation itself.
    function _requireGovernor() private view {
        if (market() != address(0) || msg.sender != governor.owner()) revert Unauthorized();
    }

    /// @notice Accounts for newly received quote funds.
    /// @dev Anyone may trigger accounting. The supplied asset and amount are ignored. Only the measured
    /// balance above reserves counts as income. A callback nested in a guarded operation returns immediately.
    function onProjectFeeReceived(address, uint256) external {
        if (_reentrancyGuardEntered()) return;
        _accountFeesGuarded();
    }

    /// @dev `_accountFees` under the reentrancy guard, for the unguarded fee callback.
    function _accountFeesGuarded() private nonReentrant {
        _accountFees();
    }

    /// @notice Transfers management authority without changing recipients or existing credits.
    /// @dev Only the manager. Reverts if `next` is zero or the market token.
    /// @param next The new manager.
    function setManager(address next) external {
        if (msg.sender != manager) revert NotManager();
        _setManager(next);
    }

    /// @notice Permanently ends management without changing the payout split.
    /// @dev The current manager may renounce immediately. No successor can be appointed afterward.
    function renounceManager() public virtual {
        if (msg.sender != manager) revert NotManager();
        _endManagement(market());
    }

    /// @notice Sets the creator fee for subsequent trades. Only the current manager may call.
    /// @dev The hook enforces the permanent launch ceiling. A fee update has no delay. The module tries
    /// to collect accrued fees first. If redemption fails, the vault retains the pending fees for a later flush.
    /// @param projectFeeBps New creator fee in basis points of quote volume.
    function setFee(uint16 projectFeeBps) external virtual {
        if (msg.sender != manager) revert NotManager();
        address market_ = market();
        try IFeeLedgerFlush(feeLedger).flushProjectFees(market_) {} catch {}
        marketCore.setProjectFee(market_, projectFeeBps);
    }

    /// @notice Replaces the payout wallets and their shares for future fees.
    /// @dev Only the manager may redirect fees, beginning 24 hours after launch. Pending fees settle under the old
    /// split and prior credits remain claimable.
    /// @param recipients One to five distinct, nonzero payout wallets.
    /// @param shares Positive wallet shares in basis points, in recipient order, totaling 10,000.
    function setRecipients(address[] calldata recipients, uint16[] calldata shares) public virtual nonReentrant {
        _settleForManager();
        _setRecipients(recipients, shares);
        marketCore.emitCreatorTargetChanged(market(), TARGET_WALLETS, recipients, shares);
    }

    /// @notice Permanently redirects the creator portion to holders and ends management.
    /// @dev Only the manager may call after the 24-hour delay. Prior credits remain claimable. Rewards activate
    /// once if the market started with wallet payouts only.
    function giveCreatorShareToHolders() public virtual nonReentrant {
        _settleForManager();
        address market_ = market();
        _holderRewardsOn();
        laneConfig.creatorTarget = TARGET_HOLDERS;
        laneConfig.hasRewardToken = true;
        _clearRecipients();
        marketCore.emitCreatorTargetChanged(market_, TARGET_HOLDERS, new address[](0), new uint16[](0));

        _endManagement(market_);
    }

    /// @dev Turns the token's holder rewards on if they are off.
    function _holderRewardsOn() internal {
        RewardBase token = RewardBase(market());
        if (!token.rewardsOn()) token.activateRewards();
    }

    /// @dev Clear the sole authority that can appoint a successor or change wallet allocations.
    function _endManagement(address market_) private {
        manager = address(0);
        marketCore.emitManagerChanged(market_, msg.sender, address(0));
    }

    /// @dev Require a successful flush under the current split before redirecting future fees.
    function _settleForManager() internal {
        if (msg.sender != manager) revert NotManager();
        if (block.timestamp < launchedAt() + REDIRECT_DELAY) revert StrategyLocked();
        _flushAndAccount(true);
    }

    /// @notice Returns the final EIP-191 digest for a social payout account.
    /// @dev The digest binds the chain, module, identity, wallet, nonce and expiry. It already includes the
    /// Ethereum signed-message prefix.
    /// @param account The payout account being verified.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @return The digest to sign.
    function verificationDigest(address account, uint64 validUntil) public view returns (bytes32) {
        bytes32 hash = keccak256(
            abi.encode(CLAIM_TYPEHASH, block.chainid, address(this), social.identityHash, account, social.verificationNonce, validUntil)
        );
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash));
    }

    /// @notice Verifies the caller as the payout account for a social identity.
    /// @dev First verification must occur by the inclusive claim deadline. It converts escrow into creator credit.
    /// Subsequent signatures may rotate the account controlling unpaid balances, including after the deadline.
    /// Every success consumes one nonce. Payment requires a separate call or automatic payout.
    /// @param validUntil Last Unix time, in seconds, at which the signature is accepted.
    /// @param signature 65-byte verifier signature over `verificationDigest(msg.sender, validUntil)`.
    function claimCreator(uint64 validUntil, bytes calldata signature) external virtual nonReentrant {
        SocialState storage s = social;
        if (s.identityHash == bytes32(0)) revert InvalidModuleConfig();
        if (s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) revert ClaimWindowClosed(s.claimDeadline);
        if (block.timestamp > validUntil) revert VerificationExpired();
        if (_recover(verificationDigest(msg.sender, validUntil), signature) != verifier()) revert InvalidSignature();
        _flushAndAccount(false);
        ++s.verificationNonce;
        if (s.payoutAccount == address(0)) {
            uint256 esc = reserves.escrowTotal;
            reserves.creatorOwed += esc + reserves.escrowWaiting;
            // Move the escrow liability out of the holder reserve exactly once on first verification.
            reserves.holder -= esc;
            reserves.escrowTotal = 0;
            reserves.escrowWaiting = 0;
        }
        s.payoutAccount = msg.sender;
        s.retryAfter = 0;
        address market_ = market();
        marketCore.emitPayoutAccountVerified(market_, msg.sender, s.verificationNonce);

        IHookWake(hook).wakeModule(market_);
    }

    /// @notice Pays the verified social account its entire creator balance without a minimum.
    /// @dev Anyone may call. Attempts to collect pending fees first and pays only the verified account.
    /// Reverts before verification or on transfer failure. A zero balance requires no transfer.
    function payCreator() external nonReentrant {
        if (social.payoutAccount == address(0)) revert NothingToClaim();
        _flushAndAccount(false);
        _paySocialCreator();
    }

    /// @notice Withdraws the caller's outstanding quote credits to a chosen recipient.
    /// @dev Attempts to collect pending fees first. Includes holder rewards, wallet credits, verified creator
    /// balances and failed quote payments. Escrow becomes claimable by holders only after an unclaimed deadline.
    /// @param to Receiver of the payment.
    /// @return quotePaid Quote sent, in quote base units.
    function claimAll(address to) external nonReentrant returns (uint256 quotePaid) {
        if (to == address(0)) revert InvalidModuleConfig();
        _flushAndAccount(false);

        address caller = msg.sender;
        address quote_ = quote();
        address market_ = market();
        SocialState storage s = social;

        quotePaid = _takeHolderCredits(caller, quote_);

        uint256 pOwed = payoutOwed[caller];
        if (pOwed != 0) {
            payoutOwed[caller] = 0;
            reserves.payout -= pOwed;
            quotePaid += pOwed;
            marketCore.emitPayoutPaid(market_, caller, to, pOwed);
        }

        if (s.identityHash != bytes32(0) && caller == s.payoutAccount && reserves.creatorOwed != 0) {
            uint256 cOwed = reserves.creatorOwed;
            reserves.creatorOwed = 0;
            quotePaid += cOwed;
            marketCore.emitCreatorPaid(market_, caller, cOwed);
        }

        if (quotePaid == 0) revert NothingToClaim();
        _send(quote_, to, quotePaid);
    }

    /// @notice Pays all available holder credits directly to `account`, including balances below `minPayout`.
    /// @dev Anyone may trigger payment to a current or former holder. Reverts if no credit is available or
    /// if the transfer fails.
    /// @param account The holder to pay.
    /// @return quotePaid Quote sent, in quote base units.
    function payHolder(address account) external nonReentrant returns (uint256 quotePaid) {
        _flushAndAccount(false);
        address quote_ = quote();
        quotePaid = _takeHolderCredits(account, quote_);
        if (quotePaid == 0) revert NothingToClaim();
        _send(quote_, account, quotePaid);
        address[] memory accounts = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        (accounts[0], amounts[0]) = (account, quotePaid);
        marketCore.emitHoldersPaid(market(), quote_, accounts, amounts);
    }

    /// @notice Pays all accrued wallet credits to a current or former recipient, including a project tool.
    /// @dev Anyone may trigger payment to the credited account. The transfer uses the automatic gas limit.
    /// A recipient that needs more gas may call `claimAll`. Zero credit or transfer failure reverts.
    /// @param account The wallet or tool to pay.
    function payWallet(address account) external nonReentrant {
        _flushAndAccount(false);
        if (payoutOwed[account] == 0) revert NothingToClaim();
        if (!_payWallet(account)) revert TransferFailed();
    }

    /// @dev Debits the wallet credit before attempting transfer and restores it on failure.
    function _payWallet(address account) internal returns (bool paid) {
        uint256 owed = payoutOwed[account];
        delete payoutOwed[account];
        reserves.payout -= owed;
        paid = _trySend(quote(), account, owed);
        if (paid) {
            marketCore.emitPayoutPaid(market(), account, account, owed);
        } else {
            payoutOwed[account] = owed;
            reserves.payout += owed;
        }
    }

    /// @notice Returns whether social verification permanently removed escrow from holder rewards.
    /// @dev The token uses this flag when deciding whether an account can leave the holder list.
    /// @return True once the identity is verified.
    function escrowGone() external view returns (bool) {
        return social.payoutAccount != address(0);
    }

    /// @dev Debits ordinary rewards, eligible expired escrow and failed automatic transfers before payment.
    function _takeHolderCredits(address account, address quote_) private returns (uint256 amount) {
        if (laneConfig.hasRewardToken) {
            amount = _claimStream(0, account);
            SocialState storage s = social;
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
                amount += _claimStream(ESCROW_STREAM, account);
            }
        }
        uint256 failed = assetOwed[account][quote_];
        if (failed != 0) {
            assetOwed[account][quote_] = 0;
            reserves.holder -= failed;
            amount += failed;
        }
    }

    /// @notice Withdraws the caller's failed automatic holder payments for one asset.
    /// @dev Reads credits without flushing the vault. A zero recipient, empty credit or failed transfer reverts.
    /// @param asset The quote (zero for native ETH).
    /// @param to Receiver of the payment.
    /// @return amount Amount of `asset` sent, in its base units.
    function claimAsset(address asset, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert InvalidModuleConfig();
        amount = assetOwed[msg.sender][asset];
        if (amount == 0) revert NothingToClaim();
        assetOwed[msg.sender][asset] = 0;
        reserves.holder -= amount;
        _send(asset, to, amount);
    }

    /// @notice Checks whether fees, waiting distributions or eligible balances may require a payout job.
    /// @return True when `work` may make progress.
    function hasReadyWork() public view virtual returns (bool) {
        Reserves storage r = reserves;
        if (_unaccounted() != 0) return true;
        if (r.escrowWaiting != 0 || r.rewardWaiting != 0) return true;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 minP = minPayout();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount != address(0)) {
                if (r.creatorOwed >= minP && block.timestamp >= s.retryAfter) return true;
            } else if (block.timestamp > s.claimDeadline && lc.hasRewardToken) {
                if (r.holder >= minP && ((r.escrowTotal != 0 && !_streamIdle(ESCROW_STREAM)) || !_streamIdle(0))) return true;
            }
        } else if (r.payout >= minP) {
            uint256 count = _recipients.length;
            for (uint256 i; i < count; ++i) {
                address acc = _recipients[i];
                if (payoutOwed[acc] > minP && block.timestamp >= payoutRetryAfter[acc]) return true;
            }
        }
        return lc.hasRewardToken && _mainHolderReserve() >= minP && !_streamIdle(0);
    }

    /// @notice Accounts for new fees and advances one automatic payout batch.
    /// @dev Only the hook may call. Wallet and holder batches alternate priority. During a nested callback, report
    /// pending work so the hook can retry after the current payment finishes.
    /// @return more True when more work may remain, so the hook keeps the module marked busy.
    function work() external onlyHook returns (bool more) {
        if (_reentrancyGuardEntered()) return true;
        return _work();
    }

    /// @dev `work` under the reentrancy guard.
    function _work() internal virtual nonReentrant returns (bool) {
        _accountFees();
        uint8 first = _nextLane;
        _nextLane = first ^ 1;
        for (uint8 i; i < 2; ++i) {
            uint8 lane = first ^ i;
            if (lane == 0 && _payRecipientLane()) return true;
            if (lane == 1 && _payRewards()) return true;
        }
        return false;
    }

    /// @notice Number of current payout wallets.
    /// @return The number of wallets.
    function recipientCount() external view returns (uint256) {
        return _recipients.length;
    }

    /// @notice Payout wallet at `index`, in configuration order.
    /// @dev Reverts when `index` is not below `recipientCount()`.
    /// @param index Position in the wallet list, from zero.
    /// @return The wallet address.
    function recipientAt(uint256 index) external view returns (address) {
        return _recipients[index];
    }

    /// @dev Claims can proceed from existing reserves if redemption fails. A split change requires a successful
    /// flush so pending income cannot move to new recipients.
    function _flushAndAccount(bool strict) internal {
        address market_ = market();
        if (strict) IFeeLedgerFlush(feeLedger).flushProjectFees(market_);
        else try IFeeLedgerFlush(feeLedger).flushProjectFees(market_) {} catch {}
        _accountFees();
    }

    /// @dev Optional fixed allocation before the ordinary holder and wallet split.
    function _afterFixedAllocation(uint256 incoming) internal virtual returns (uint256) {
        return incoming;
    }

    /// @dev Optional payee with a separate credit and no share of the discretionary split.
    function _fixedPayee() internal view virtual returns (address) {
        return address(0);
    }

    /// @dev Split only the balance above existing liabilities. Round the holder portion down and assign the
    /// remainder to the payout destination. Retry waiting distributions even when no new fees have arrived.
    function _accountFees() private {
        Reserves storage r = reserves;
        LaneConfig memory lc = laneConfig;
        SocialState storage s = social;
        uint256 incoming = _afterFixedAllocation(_unaccounted());

        if (incoming == 0) {
            if (lc.hasRewardToken) {
                if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && r.escrowWaiting != 0) {
                    uint256 w = r.escrowWaiting;
                    if (block.timestamp > s.claimDeadline) {
                        r.escrowWaiting = 0;
                        _shareRewards(w);
                        return;
                    } else if (_shareWithHolders(ESCROW_STREAM, w)) {
                        r.escrowTotal += w;
                        r.escrowWaiting = 0;
                    }
                }
                _shareRewards(0);
            }
            return;
        }

        uint256 reward = incoming * lc.rewardBps / Types.BPS;
        uint256 payout = incoming - reward;

        if (lc.payoutBps == 0) {
            reward = incoming;
            payout = 0;
        }

        if (payout != 0) {
            if (s.identityHash != bytes32(0)) {
                if (s.payoutAccount != address(0)) {
                    r.creatorOwed += payout;
                } else if (block.timestamp <= s.claimDeadline) {
                    uint256 totalEscrow = r.escrowWaiting + payout;
                    if (_shareWithHolders(ESCROW_STREAM, totalEscrow)) {
                        r.escrowTotal += totalEscrow;
                        r.escrowWaiting = 0;
                        marketCore.emitFeesHeld(market(), payout, s.claimDeadline);
                    } else {
                        r.escrowWaiting = totalEscrow;
                    }
                } else {
                    reward += payout;
                }
            } else {
                if (lc.creatorTarget == TARGET_WALLETS) _creditRecipients(payout);
                else reward += payout;
            }
        }

        if (lc.hasRewardToken) {
            if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline && r.escrowWaiting != 0)
            {
                reward += r.escrowWaiting;
                r.escrowWaiting = 0;
            }
            _shareRewards(reward);
        }
    }

    /// @dev Distributes `reward` plus earlier undistributed rewards on stream 0, or keeps the total waiting if the
    /// token cannot distribute it yet.
    function _shareRewards(uint256 reward) private {
        uint256 amount = reserves.rewardWaiting + reward;
        if (amount == 0) return;
        reserves.rewardWaiting = _shareWithHolders(0, amount) ? 0 : amount;
    }

    /// @dev Moves a successful distribution into the holder reserve. If the token cannot distribute the funds,
    /// the caller retains them for another attempt. A stream resumes automatic scans only when its distribution
    /// counter reaches the restart threshold.
    function _shareWithHolders(uint8 stream, uint256 amount) private returns (bool shared) {
        if (amount == 0) return false;
        shared = RewardBase(market()).distribute(stream, amount);
        if (shared) {
            reserves.holder += amount;
            uint256 fresh = _freshRewards[stream] + amount;
            if (fresh >= minPayout() * HOLDER_ROUND_RESTART) {
                _quietScans[stream] = 0;

                fresh = 1;
            }
            _freshRewards[stream] = fresh;
        }
    }

    /// @dev Allocate by wallet share and assign any rounding remainder to the final recipient.
    function _creditRecipients(uint256 amount) private {
        uint256 count = _recipients.length;
        uint256 assigned;
        for (uint256 i; i < count; ++i) {
            address account = _recipients[i];
            uint256 share = i + 1 == count ? amount - assigned : amount * payoutShare[account] / Types.BPS;
            payoutOwed[account] += share;
            assigned += share;
        }
        reserves.payout += amount;
    }

    /// @dev Pay the verified social account in full or rotate among eligible wallets. Automatic wallet payments
    /// leave one base unit credited. Failed transfers remain claimable and enter a retry cooldown.
    function _payRecipientLane() private returns (bool) {
        SocialState storage s = social;
        uint256 minimum = minPayout();
        address quote_ = quote();
        address market_ = market();
        if (s.identityHash != bytes32(0)) {
            if (s.payoutAccount == address(0) || reserves.creatorOwed < minimum || block.timestamp < s.retryAfter) return false;

            uint256 amount = reserves.creatorOwed;
            if (_trySend(quote_, s.payoutAccount, amount)) {
                reserves.creatorOwed = 0;
                marketCore.emitCreatorPaid(market_, s.payoutAccount, amount);
                return true;
            }
            s.retryAfter = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
            marketCore.emitAutoPayFailed(market_, s.payoutAccount, quote_, amount);
            return false;
        }
        uint256 count = _recipients.length;
        uint256 start = _walletCursor;
        for (uint256 i; i < count; ++i) {
            uint256 index = (start + i) % count;
            address account = _recipients[index];
            uint256 owed = payoutOwed[account];

            if (owed <= minimum || block.timestamp < payoutRetryAfter[account]) continue;
            _walletCursor = uint8((index + 1) % count);

            // Keep the wallet credit slot nonzero between automated payments. A direct claim clears it.
            uint256 amount = owed - 1;
            if (_trySend(quote_, account, amount)) {
                payoutOwed[account] = 1;
                reserves.payout -= amount;
                marketCore.emitPayoutPaid(market_, account, account, amount);
            } else {
                payoutRetryAfter[account] = uint48(block.timestamp) + AUTO_PAY_COOLDOWN;
                marketCore.emitAutoPayFailed(market_, account, quote_, amount);
            }
            return true;
        }
        return false;
    }

    /// @dev Pays the social identity payout account its full balance with all remaining gas. Reverts if the
    /// transfer fails.
    function _paySocialCreator() private {
        uint256 amount = reserves.creatorOwed;
        if (amount == 0) return;
        reserves.creatorOwed = 0;
        address to = social.payoutAccount;
        marketCore.emitCreatorPaid(market(), to, amount);
        _send(quote(), to, amount);
    }

    /// @dev Runs one holder reward round. After an unclaimed social identity's deadline, rounds alternate between
    /// stream 0 and the escrow stream, and the lane reports more work while either stream still has holders to
    /// scan.
    function _payRewards() private returns (bool) {
        LaneConfig memory lc = laneConfig;

        if (!lc.hasRewardToken || _mainHolderReserve() < minPayout()) return false;
        SocialState storage s = social;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp > s.claimDeadline) {
            bool escrowOn = !_streamIdle(ESCROW_STREAM);
            bool mainOn = !_streamIdle(0);
            bool escrowNext = escrowOn && (!mainOn || !_payEscrowNext);
            if (!escrowNext && !mainOn) return false;
            _payEscrowNext = escrowNext;
            bool more = _payHolders(escrowNext ? ESCROW_STREAM : 0);
            return more || (escrowNext ? mainOn : escrowOn);
        }

        return !_streamIdle(0) && _payHolders(0);
    }

    /// @dev Scans part of the holder list from the stream's cursor, records the payouts of holders owed at least
    /// `minPayout`, and pays them in the quote. A failed transfer is kept in `assetOwed` for the holder to claim.
    /// Returns false when the token has no holders, or once a full pass of the list has found nothing to pay.
    function _payHolders(uint8 stream) private returns (bool more) {
        address market_ = market();
        address quote_ = quote();
        RewardBase token = RewardBase(market_);
        uint256 count = token.holderCount();
        if (count == 0) return false;
        HolderRound memory round = _findHolders(stream, count, AUTO_GAS_RESERVE);
        if (round.scanned == 0) return true;
        _holderCursor[stream] = round.cursor;
        uint256 found = round.found;
        if (found == 0) {
            uint256 quiet = _quietScans[stream] + round.scanned;
            _quietScans[stream] = quiet;
            return quiet < count;
        }
        _quietScans[stream] = 0;

        uint256 total;
        for (uint256 i; i < found; ++i) {
            token.recordPayout(stream, round.accounts[i], round.owed[i]);
            total += round.owed[i];
        }
        reserves.holder -= total;

        address[] memory paidAccounts = new address[](found);
        uint256[] memory paidAmounts = new uint256[](found);
        uint256 paidCount;
        for (uint256 i; i < found; ++i) {
            uint256 share = round.owed[i];
            address account = round.accounts[i];
            if (_trySend(quote_, account, share)) {
                paidAccounts[paidCount] = account;
                paidAmounts[paidCount] = share;
                ++paidCount;
            } else {
                assetOwed[account][quote_] += share;
                reserves.holder += share;
                marketCore.emitAutoPayFailed(market_, account, quote_, share);
            }
        }
        if (paidCount != 0) {
            assembly ("memory-safe") {
                mstore(paidAccounts, paidCount)
                mstore(paidAmounts, paidCount)
            }
            marketCore.emitHoldersPaid(market_, quote_, paidAccounts, paidAmounts);
        }
        return true;
    }

    /// @dev Scan from the saved cursor and wrap at the end. Bound both the number of entries inspected and the
    /// number of transfers, reserving enough gas to finish settlement.
    function _findHolders(uint8 stream, uint256 count, uint256 overhead) private view returns (HolderRound memory round) {
        RewardBase token = RewardBase(market());
        bool large = gasleft() >= LARGE_ROUND_GAS;
        uint256 maxFound = large ? AUTO_HOLDERS : TRADE_HOLDERS;
        uint256 maxScan = large ? AUTO_SCAN : TRADE_SCAN;
        if (count < maxScan) maxScan = count;
        round.accounts = new address[](maxFound);
        round.owed = new uint256[](maxFound);
        uint256 minimum = minPayout();
        uint256 cursor = _holderCursor[stream] % count;
        uint256 perHolder = quote() == address(0) ? GAS_PER_NATIVE_HOLDER : GAS_PER_HOLDER;
        uint256 scanned;
        uint256 found;
        for (; scanned < maxScan && found < maxFound && gasleft() > overhead + (found + 1) * perHolder; ++scanned) {
            address account = token.holderAt(cursor);
            cursor = cursor + 1 == count ? 0 : cursor + 1;
            uint256 amount = token.withdrawable(stream, account);
            if (amount == 0 || amount < minimum) continue;
            round.accounts[found] = account;
            round.owed[found] = amount;
            ++found;
        }
        round.found = found;
        round.scanned = scanned;
        round.cursor = cursor;
    }

    /// @dev Marks a stream credit as paid and reduces the holder reserve before the caller transfers the funds.
    function _claimStream(uint8 stream, address account) private returns (uint256 amount) {
        RewardBase token = RewardBase(market());
        amount = token.withdrawable(stream, account);
        if (amount == 0) return 0;
        token.recordPayout(stream, account, amount);
        reserves.holder -= amount;
    }

    /// @dev Excludes unverified escrow from spendable holder reserves through the inclusive claim deadline.
    function _mainHolderReserve() private view returns (uint256) {
        SocialState storage s = social;
        uint256 held = reserves.holder;
        if (s.identityHash != bytes32(0) && s.payoutAccount == address(0) && block.timestamp <= s.claimDeadline) {
            return held - reserves.escrowTotal;
        }
        return held;
    }

    /// @dev A stream is idle if rewards are inactive, the holder list is empty or a full scan found no payable
    /// balances.
    function _streamIdle(uint8 stream) private view returns (bool) {
        if (!laneConfig.hasRewardToken) return true;
        uint256 count = RewardBase(market()).holderCount();
        return count == 0 || _quietScans[stream] >= count;
    }

    /// @dev Balance available to split after subtracting all outstanding liabilities.
    function _unaccounted() private view returns (uint256) {
        Reserves storage r = reserves;
        // Escrow already assigned to holders is included in r.holder.
        uint256 reserved = r.holder + r.payout + r.rewardWaiting + r.escrowWaiting + r.creatorOwed;
        uint256 bal = _quoteBalance();
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev Current balance of ETH or the configured ERC-20 quote.
    function _quoteBalance() private view returns (uint256) {
        address quote_ = quote();
        return quote_ == address(0) ? address(this).balance : IERC20(quote_).balanceOf(address(this));
    }

    /// @dev Sets the manager and emits the change through `KraktMarket`. Reverts if `next` is zero or the market
    /// token.
    function _setManager(address next) internal {
        address market_ = market();
        if (next == address(0) || next == market_) revert InvalidModuleConfig();
        address prev = manager;
        manager = next;
        marketCore.emitManagerChanged(market_, prev, next);
    }

    /// @dev Most entries in the payout list.
    function _maxRecipients() internal view virtual returns (uint256) {
        return MAX_RECIPIENTS;
    }

    /// @dev Replaces the payout wallets. Reverts unless there are 1 to `_maxRecipients()` distinct non-zero wallets,
    /// each with a non-zero share, and the shares add up to 10,000. Balances already owed to wallets are kept.
    function _setRecipients(address[] memory recipients, uint16[] memory shares) internal {
        uint256 count = recipients.length;
        if (count == 0 || count != shares.length || count > _maxRecipients()) revert InvalidModuleConfig();
        _clearRecipients();
        // The last ordinary recipient still receives any rounding remainder. A fixed payee is
        // first, with zero wallet share, so it participates in the automatic payout rotation.
        address fixedPayee = _fixedPayee();
        if (fixedPayee != address(0)) _recipients.push(fixedPayee);
        uint256 total;
        for (uint256 i; i < count; ++i) {
            address account = recipients[i];
            if (account == address(0) || account == fixedPayee || shares[i] == 0 || payoutShare[account] != 0) revert InvalidModuleConfig();
            payoutShare[account] = shares[i];
            _recipients.push(account);
            total += shares[i];
        }
        if (total != Types.BPS) revert InvalidModuleConfig();
    }

    /// @dev Removes every payout wallet and its share. Balances in `payoutOwed` are kept.
    function _clearRecipients() private {
        for (uint256 i; i < _recipients.length; ++i) {
            payoutShare[_recipients[i]] = 0;
        }
        delete _recipients;
    }

    /// @dev Automatic payment with capped gas, so a recipient that reverts or burns gas cannot block the work
    /// round. An ERC-20 payment runs as a separate call (`autoPay`) that is undone when the recipient leaves a debt
    /// open in the pool manager.
    function _trySend(address asset, address to, uint256 amount) private returns (bool ok) {
        if (asset == address(0)) return _rawSend(asset, to, amount, _autoNativeGas(to));
        try this.autoPay(asset, to, amount) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Gas an automatic ETH payment to `to` gets on top of the transfer stipend.
    function _autoNativeGas(address to) internal view virtual returns (uint256) {
        to;
        return AUTO_NATIVE_GAS;
    }

    /// @notice Executes one ERC-20 payout in an isolated call from this module.
    /// @dev Only the module itself may call. Reverts if the number of unsettled PoolManager deltas changes,
    /// allowing the outer call to preserve the credit for a manual claim.
    /// @param asset The ERC-20 to pay.
    /// @param to Beneficiary of this automatic payout.
    /// @param amount Amount, in the token's base units.
    function autoPay(address asset, address to, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        IExttload pool = IExttload(_poolManager);
        bytes32 openBefore = pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT);
        if (!_rawSend(asset, to, amount, AUTO_TOKEN_GAS) || pool.exttload(NonzeroDeltaCount.NONZERO_DELTA_COUNT_SLOT) != openBefore) {
            revert TransferFailed();
        }
    }

    /// @dev Payment with all remaining gas. Reverts if it fails.
    function _send(address asset, address to, uint256 amount) private {
        if (!_rawSend(asset, to, amount, gasleft())) revert TransferFailed();
    }

    /// @dev Send ETH or call ERC-20 transfer with a gas budget. Accept empty return data only from a contract.
    /// Malformed Boolean data reverts so an ambiguous transfer cannot leave a duplicate credit.
    function _rawSend(address asset, address to, uint256 amount, uint256 gasLimit) private returns (bool ok) {
        if (asset == address(0)) {
            assembly ("memory-safe") {
                ok := call(gasLimit, to, amount, 0, 0, 0, 0)
            }
            return ok;
        }
        bytes memory data;
        (ok, data) = asset.call{gas: gasLimit}(abi.encodeCall(IERC20.transfer, (to, amount)));
        ok = ok && (data.length == 0 ? asset.code.length != 0 : abi.decode(data, (bool)));
    }

    /// @dev Recovers the signer of a 65-byte (r, s, v) signature. Rejects high-`s` (malleable) signatures, a `v`
    /// other than 27 or 28, and a zero result.
    function _recover(bytes32 digest, bytes calldata sig) private pure returns (address signer) {
        if (sig.length != 65) revert InvalidSignature();
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (uint256(s) > SECP256K1_HALF_N || (v != 27 && v != 28)) revert InvalidSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert InvalidSignature();
    }

    /// @dev The implementation this clone delegates to, read from the clone's code, where the 20-byte address
    /// starts at byte 10.
    function _implementation() private view returns (address implementation) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0, 10, 20)
            implementation := shr(96, mload(0))
        }
    }

    /// @dev Read one immutable word from the clone. The arguments are market, creator, quote, launch cap, payout
    /// minimum and launch timestamp, in that order.
    function _arg(uint256 index) private view returns (uint256 word) {
        if (address(this).code.length != CLONE_SIZE) return 0;
        assembly ("memory-safe") {
            extcodecopy(address(), 0, add(ARGS_OFFSET, shl(5, index)), 0x20)
            word := mload(0)
        }
    }

    /// @notice Accepts native-coin fees and pool manager payments. Any native ETH received counts as fee income on
    /// a native-quote market.
    receive() external payable {}
}
