// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Types} from "../libraries/Types.sol";

/// @title IAdapterHook
/// @custom:project Krakt
/// @notice Exposes the hook associated with a liquidity adapter.
interface IAdapterHook {
    /// @notice Returns the hook shared by the adapter's pools.
    /// @return Address of the pool hook.
    function hook() external view returns (address);
}

/// @title IHookFee
/// @custom:project Krakt
/// @notice Reads the hook platform rate and updates per-market creator fees.
interface IHookFee {
    /// @notice Returns the current platform fee for this hook.
    /// @return Fee in basis points of quote volume.
    function platformFeeBps() external view returns (uint16);

    /// @notice Changes the creator fee the hook charges on `token`, up to the limit set at its launch.
    /// @param token The market's token.
    /// @param projectFeeBps The new rate, in basis points.
    function setProjectFee(address token, uint16 projectFeeBps) external;
}

/// @title KraktMarket
/// @custom:project Krakt
/// @notice Stores launch records and publishes market lifecycle events for indexers.
/// @dev A registrar can register each token once. The record stores the platform rate at launch.
/// `market` and `tradeInfo` report the live rate from the adapter's hook. Only the registered module
/// may update its creator fee within the launch ceiling or publish its reward and management events.
contract KraktMarket is Ownable2Step {
    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Whether a launch factory may register new markets.
    mapping(address registrar => bool allowed) public isRegistrar;
    /// @dev Market record by token. A zero `token` field means no market is registered.
    mapping(address token => Types.Market market) private _markets;
    /// @dev Every market's token, in registration order.
    address[] private _allTokens;
    /// @dev Each creator's market tokens, in registration order.
    mapping(address creator => address[] tokens) private _tokensByCreator;
    /// @notice Duration in seconds for the next funded NFT reward period in each market.
    uint32 public nftRewardDuration = 7 days;

    /// @notice A market was registered at launch.
    /// @param token The market's token.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param creator The market's creator.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param adapter The adapter that holds the market's liquidity.
    /// @param module The market's fee module, or zero for none.
    /// @param protocolFeeBps Platform fee at the launch, in basis points (1/10,000). The hook announces later changes.
    /// @param projectFeeBps Creator fee, in basis points (1/10,000).
    /// @param typeId Token type id in `KraktRegistry`.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param startCap The starting market cap in quote base units.
    event MarketRegistered(
        address indexed token,
        address indexed quote,
        address indexed creator,
        bytes32 marketId,
        address adapter,
        address module,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        bytes32 typeId,
        uint256 startingMarketCapUsd,
        uint256 startCap
    );

    /// @notice Records the creator fee allocation at module initialization or when a project activates a new split.
    /// @dev The payout and holder shares divide the creator fee and sum to 10,000 basis points.
    /// @param token The market's token.
    /// @param module Registered module that reported the configuration.
    /// @param manager Payout manager, or zero for an unmanaged split.
    /// @param payoutBps Share of the creator fee assigned to payouts in basis points.
    /// @param rewardBps Share of the creator fee paid to holders, in basis points.
    /// @param creatorTarget Payout target code. Zero is the initial setting. `identityHash` identifies social escrow.
    /// @param recipients Payout wallets. Empty for a social identity payout or no payout.
    /// @param shares Each recipient's share of the payout, in basis points.
    /// @param identityHash Social identity hash. Zero when there is no social identity payout.
    /// @param claimDeadline Last Unix second for initial social verification, or zero without social escrow.
    event MarketConfigured(
        address indexed token,
        address indexed module,
        address manager,
        uint16 payoutBps,
        uint16 rewardBps,
        uint8 creatorTarget,
        address[] recipients,
        uint16[] shares,
        bytes32 identityHash,
        uint64 claimDeadline
    );

    /// @notice A market's fee module paid a batch of holders in one round.
    /// @param token The market's token.
    /// @param asset Market quote asset, with address zero denoting native ETH.
    /// @param accounts Holders paid.
    /// @param amounts Amount paid to each account, in `asset` units.
    event HoldersPaid(address indexed token, address indexed asset, address[] accounts, uint256[] amounts);

    /// @notice A payout recipient withdrew or received accrued creator fees.
    /// @param token The market's token.
    /// @param recipient Account whose payout balance was debited.
    /// @param to The address that received the funds.
    /// @param amount Amount paid, in the market's quote token.
    event PayoutPaid(address indexed token, address indexed recipient, address indexed to, uint256 amount);

    /// @notice A market's payout manager changed.
    /// @param token The market's token.
    /// @param previous The previous manager.
    /// @param next The new manager. Zero when the manager renounced.
    event ManagerChanged(address indexed token, address indexed previous, address indexed next);

    /// @notice A market's payout share was redirected or its payout wallets replaced.
    /// @param token The market's token.
    /// @param target New destination for the payout share, 0 for wallets or 3 for holders.
    /// @param recipients Payout wallets. Empty unless the target is payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points (1/10,000).
    event CreatorTargetChanged(address indexed token, uint8 target, address[] recipients, uint16[] shares);

    /// @notice A social identity owner verified their payout wallet.
    /// @param token The market's token.
    /// @param payoutAccount The verified payout wallet.
    /// @param verificationNonce Updated nonce after verification, used for the next signature.
    event PayoutAccountVerified(address indexed token, address indexed payoutAccount, uint256 verificationNonce);

    /// @notice The module transferred a social identity payout.
    /// @param token The market's token.
    /// @param payoutAccount Verified social account whose credit was debited. A direct claim may pay another address.
    /// @param amount Amount paid, in the market's quote token.
    event CreatorPaid(address indexed token, address indexed payoutAccount, uint256 amount);

    /// @notice Social identity fees were escrowed on reward stream 1 until `deadline`.
    /// @param token The market's token.
    /// @param amount This round's payout share added to the escrow, in the market's quote token.
    /// @param deadline Unix time, in seconds, at which the escrow claim window closes.
    event FeesHeld(address indexed token, uint256 amount, uint64 deadline);

    /// @notice An automatic fee module payment failed. The amount stays claimable by `account`.
    /// @param token The market's token.
    /// @param account The account whose payment failed.
    /// @param asset Asset still owed, with address zero denoting native ETH.
    /// @param amount Amount that stays claimable, in `asset` units.
    event AutoPayFailed(address indexed token, address indexed account, address indexed asset, uint256 amount);

    /// @notice Emitted when the module sets the creator fee for a market.
    /// @param token The market's token.
    /// @param previous Previous creator fee in basis points.
    /// @param next Updated creator fee in basis points.
    event ProjectFeeChanged(address indexed token, uint16 previous, uint16 next);

    /// @notice Emitted when the owner grants or revokes registration authority.
    /// @param registrar The launch factory.
    /// @param allowed True when the factory may register new markets.
    event RegistrarSet(address indexed registrar, bool allowed);

    /// @notice The owner changed the duration used for new NFT reward periods.
    /// @param duration The new duration, in seconds.
    event NftRewardDurationSet(uint32 duration);

    /// @notice An NFT reward period must last at least an hour and at most a year.
    error InvalidNftRewardDuration();
    /// @notice `register` is called by an account that is not an allowed launch factory.
    error NotRegistrar();
    /// @notice The caller is not the market's registered fee module, or the market has no module.
    error NotModule();
    /// @notice Missing market field, zero registrar address or attempt to authorize an address without code.
    error InvalidMarket();
    /// @notice A market is already registered for the token.
    error AlreadyRegistered();

    /// @notice Creates the core with `registrar_` as its first launch factory.
    /// @param owner_ Owner responsible for registrar permissions and NFT reward duration.
    /// @param registrar_ The first launch factory. Must be a contract.
    constructor(address owner_, address registrar_) Ownable(owner_) {
        _setRegistrar(registrar_, true);
    }

    /// @notice Grants or revokes a factory's permission to register new markets. Owner only.
    /// @dev Reverts with `InvalidMarket` on address zero, or when allowing an address with no code.
    /// @param registrar The launch factory.
    /// @param allowed True to allow new registrations, false to stop them.
    function setRegistrar(address registrar, bool allowed) external onlyOwner {
        _setRegistrar(registrar, allowed);
    }

    /// @notice Sets the duration of future NFT reward periods across new and existing markets. Owner only.
    /// @dev Active schedules continue unchanged until the stream incorporates an eligible deposit.
    /// @param duration The duration in seconds, from one hour through 365 days.
    function setNftRewardDuration(uint32 duration) external onlyOwner {
        if (duration < 1 hours || duration > 365 days) revert InvalidNftRewardDuration();
        nftRewardDuration = duration;
        emit NftRewardDurationSet(duration);
    }

    /// @notice Stores a new market. Allowed launch factories only.
    /// @dev Reverts with `InvalidMarket` when the token, creator, adapter, market id, type id, launch time or start
    /// cap is zero, and with `AlreadyRegistered` for a known token.
    /// @param market_ The full market record.
    function register(Types.Market calldata market_) external {
        if (!isRegistrar[msg.sender]) revert NotRegistrar();
        if (
            market_.token == address(0) || market_.creator == address(0) || market_.adapter == address(0) || market_.marketId == bytes32(0)
                || market_.typeId == bytes32(0) || market_.startCap == 0 || market_.launchTimestamp == 0
        ) revert InvalidMarket();
        if (_markets[market_.token].token != address(0)) revert AlreadyRegistered();

        _markets[market_.token] = market_;
        _allTokens.push(market_.token);
        _tokensByCreator[market_.creator].push(market_.token);
        emit MarketRegistered(
            market_.token,
            market_.quote,
            market_.creator,
            market_.marketId,
            market_.adapter,
            market_.module,
            market_.protocolFeeBps,
            market_.projectFeeBps,
            market_.typeId,
            market_.startingMarketCapUsd,
            market_.startCap
        );
    }

    /// @notice Updates the creator fee in both the market record and its hook.
    /// @dev Only the registered module may call. The hook enforces the ceiling set at launch.
    /// @param token The market's token.
    /// @param projectFeeBps The new creator fee, in basis points.
    function setProjectFee(address token, uint16 projectFeeBps) external {
        _onlyModule(token);
        Types.Market storage m = _markets[token];
        emit ProjectFeeChanged(token, m.projectFeeBps, projectFeeBps);
        m.projectFeeBps = projectFeeBps;
        IHookFee(IAdapterHook(m.adapter).hook()).setProjectFee(token, projectFeeBps);
    }

    /// @notice Emits `MarketConfigured` for `token`. The market's fee module only.
    /// @dev The event's `module` field is the caller.
    /// @param token The market's token.
    /// @param manager The payout manager, or zero.
    /// @param payoutBps Payout share of the creator fee, in basis points (1/10,000).
    /// @param rewardBps Holder rewards share of the creator fee, in basis points.
    /// @param creatorTarget Module target code for the payout share, 0 for wallets or 3 for holders.
    /// @param recipients Payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points.
    /// @param identityHash Social identity hash, or zero.
    /// @param claimDeadline Last Unix second for initial social verification, or zero without social escrow.
    function emitMarketConfigured(
        address token,
        address manager,
        uint16 payoutBps,
        uint16 rewardBps,
        uint8 creatorTarget,
        address[] calldata recipients,
        uint16[] calldata shares,
        bytes32 identityHash,
        uint64 claimDeadline
    ) external {
        _onlyModule(token);
        emit MarketConfigured(
            token, msg.sender, manager, payoutBps, rewardBps, creatorTarget, recipients, shares, identityHash, claimDeadline
        );
    }

    /// @notice Emits `HoldersPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param asset Market quote asset, with address zero denoting native ETH.
    /// @param accounts Holders paid.
    /// @param amounts Amount paid to each holder, in `asset` units.
    function emitHoldersPaid(address token, address asset, address[] calldata accounts, uint256[] calldata amounts) external {
        _onlyModule(token);
        emit HoldersPaid(token, asset, accounts, amounts);
    }

    /// @notice Emits `PayoutPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param recipient Account whose payout balance was debited.
    /// @param to The address that received the funds.
    /// @param amount Amount paid, in the market's quote token.
    function emitPayoutPaid(address token, address recipient, address to, uint256 amount) external {
        _onlyModule(token);
        emit PayoutPaid(token, recipient, to, amount);
    }

    /// @notice Emits `ManagerChanged` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param previous The previous manager.
    /// @param next The new manager, or zero when renounced.
    function emitManagerChanged(address token, address previous, address next) external {
        _onlyModule(token);
        emit ManagerChanged(token, previous, next);
    }

    /// @notice Emits `CreatorTargetChanged` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param target Destination of the payout share, 0 for wallets or 3 for holders.
    /// @param recipients Payout wallets. Empty unless the target is payout wallets.
    /// @param shares Each recipient's share of the payout, in basis points (1/10,000).
    function emitCreatorTargetChanged(address token, uint8 target, address[] calldata recipients, uint16[] calldata shares) external {
        _onlyModule(token);
        emit CreatorTargetChanged(token, target, recipients, shares);
    }

    /// @notice Emits `PayoutAccountVerified` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param payoutAccount The verified social identity payout wallet.
    /// @param verificationNonce Updated nonce after verification, used for the next signature.
    function emitPayoutAccountVerified(address token, address payoutAccount, uint256 verificationNonce) external {
        _onlyModule(token);
        emit PayoutAccountVerified(token, payoutAccount, verificationNonce);
    }

    /// @notice Emits `CreatorPaid` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param payoutAccount Verified social account whose credit was debited. A direct claim may pay another address.
    /// @param amount Amount paid, in the market's quote token.
    function emitCreatorPaid(address token, address payoutAccount, uint256 amount) external {
        _onlyModule(token);
        emit CreatorPaid(token, payoutAccount, amount);
    }

    /// @notice Emits `FeesHeld` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param amount Amount added to the escrow, in the market's quote token.
    /// @param deadline Unix time, in seconds, at which the escrow claim window closes.
    function emitFeesHeld(address token, uint256 amount, uint64 deadline) external {
        _onlyModule(token);
        emit FeesHeld(token, amount, deadline);
    }

    /// @notice Emits `AutoPayFailed` for `token`. The market's fee module only.
    /// @param token The market's token.
    /// @param account The account whose payment failed.
    /// @param asset Asset still owed, with address zero denoting native ETH.
    /// @param amount Amount that stays claimable, in `asset` units.
    function emitAutoPayFailed(address token, address account, address asset, uint256 amount) external {
        _onlyModule(token);
        emit AutoPayFailed(token, account, asset, amount);
    }

    /// @notice Returns the market record with the live platform fee from its hook.
    /// @param token The market's token.
    /// @return m The market record. A zero `token` field means no market was registered for it.
    function market(address token) external view returns (Types.Market memory m) {
        m = _markets[token];
        if (m.token != address(0)) m.protocolFeeBps = _platformFeeBps(m.adapter);
    }

    /// @notice Returns routing data without querying the hook for current fees.
    /// @dev Returns all zeros for an unknown token or address zero, like `tradeInfo`.
    /// @param token The market's token.
    /// @return quote The quote token, or address zero for native ETH.
    /// @return adapter The market's adapter.
    /// @return launchTimestamp Launch time, as Unix time in seconds.
    function tradeRoute(address token) external view returns (address quote, address adapter, uint64 launchTimestamp) {
        Types.Market storage m = _markets[token];
        if (m.token != token || token == address(0)) return (address(0), address(0), 0);
        return (m.quote, m.adapter, m.launchTimestamp);
    }

    /// @notice The quote, adapter, launch time and current fees of `token`, read in one call.
    /// @dev Returns all zeros, with a zero `launchTimestamp`, for an unknown token or address zero. A registered
    /// market always has a non-zero `launchTimestamp`.
    /// @param token The market's token.
    /// @return quote The quote token, or address zero for native ETH.
    /// @return adapter The market's adapter.
    /// @return protocolFeeBps Platform fee charged now, in basis points (1/10,000).
    /// @return projectFeeBps Creator fee, in basis points.
    /// @return launchTimestamp Launch time, as Unix time in seconds.
    function tradeInfo(address token)
        external
        view
        returns (address quote, address adapter, uint16 protocolFeeBps, uint16 projectFeeBps, uint64 launchTimestamp)
    {
        Types.Market storage m = _markets[token];
        if (m.token != token || token == address(0)) return (address(0), address(0), 0, 0, 0);
        adapter = m.adapter;
        return (m.quote, adapter, _platformFeeBps(adapter), m.projectFeeBps, m.launchTimestamp);
    }

    /// @notice Number of markets registered across all factories.
    /// @return The number of markets.
    function marketCount() external view returns (uint256) {
        return _allTokens.length;
    }

    /// @notice Token at `index` in registration order.
    /// @dev Reverts when `index` is not below `marketCount()`.
    /// @param index Position in the list, from zero.
    /// @return The market's token.
    function marketAt(uint256 index) external view returns (address) {
        return _allTokens[index];
    }

    /// @notice Counts markets launched by `creator` across all registered factories.
    /// @param creator Launch account whose markets are counted.
    /// @return The number of markets.
    function creatorMarketCount(address creator) external view returns (uint256) {
        return _tokensByCreator[creator].length;
    }

    /// @notice Returns a token from the creator's markets in registration order.
    /// @dev Reverts when `index` is not below `creatorMarketCount(creator)`.
    /// @param creator Launch account whose market list is indexed.
    /// @param index Position in the list, from zero.
    /// @return The market's token.
    function creatorMarketAt(address creator, uint256 index) external view returns (address) {
        return _tokensByCreator[creator][index];
    }

    /// @dev Reads the current platform rate through the market's adapter.
    function _platformFeeBps(address adapter) private view returns (uint16) {
        return IHookFee(IAdapterHook(adapter).hook()).platformFeeBps();
    }

    /// @dev Reverts with `NotModule` unless the caller is the fee module registered for `token`.
    function _onlyModule(address token) private view {
        address mod = _markets[token].module;
        if (mod == address(0) || msg.sender != mod) revert NotModule();
    }

    /// @dev Shared by the constructor and `setRegistrar`. An address being allowed must have code.
    function _setRegistrar(address registrar, bool allowed) private {
        if (registrar == address(0) || (allowed && registrar.code.length == 0)) revert InvalidMarket();
        isRegistrar[registrar] = allowed;
        emit RegistrarSet(registrar, allowed);
    }
}
