// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {LaunchCurve} from "../launch/LaunchCurve.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {RewardBase} from "../tokens/RewardBase.sol";
import {ITokenDeployer} from "../tokens/TokenDeployers.sol";
import {KraktRegistry} from "./KraktRegistry.sol";
import {KraktMarket} from "./KraktMarket.sol";

/// @title IModuleInit
/// @custom:project Krakt
/// @notice One-time initializer the factory calls on a market's freshly cloned fee module.
interface IModuleInit {
    /// @notice Initializes a clone whose immutable arguments identify the market and its payout settings.
    /// @param config ABI-encoded configuration for the selected module implementation.
    function initialize(bytes calldata config) external;
}

/// @title ITokenPredict
/// @custom:project Krakt
/// @notice Predicts the address of a deterministic Krakt token clone.
interface ITokenPredict {
    /// @notice Predicts the address of a token clone for a given caller, salt and metadata.
    /// @param caller Account that calls the deployer, normally the factory.
    /// @param salt The salt the caller will pass.
    /// @param features The token's feature bits.
    /// @param name Token name.
    /// @param symbol Token symbol.
    /// @param contractURI The token's ERC-7572 metadata pointer.
    /// @return The token address.
    function predict(
        address caller,
        bytes32 salt,
        uint8 features,
        string calldata name,
        string calldata symbol,
        string calldata contractURI
    ) external view returns (address);
}

/// @title IHookControl
/// @custom:project Krakt
/// @notice The calls `KraktFactory` makes on the trading hook to set up a new market's pool.
interface IHookControl {
    /// @notice Returns the vault that accounts for fees collected by the hook.
    /// @return The fee ledger's address.
    function feeLedger() external view returns (address);

    /// @notice Returns the platform rate currently charged by this hook.
    /// @return Fee in basis points of quote volume.
    function platformFeeBps() external view returns (uint16);

    /// @notice Sets the module, creator fee and payout threshold once for a registered pool.
    /// @dev Only a registrar may configure the matching token and pool. Configuration opens trading immediately.
    /// @param token The market's token.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param module The market's fee module, or zero for none.
    /// @param projectFeeBps Creator fee, in basis points.
    /// @param maxProjectFeeBps Highest creator fee the market can ever have, in basis points.
    /// @param threshold Waiting creator fees at which the market's automatic job runs, in the market's quote token.
    function configurePool(
        address token,
        bytes32 marketId,
        address module,
        uint16 projectFeeBps,
        uint16 maxProjectFeeBps,
        uint256 threshold
    ) external;
}

/// @title KraktFactory
/// @custom:project Krakt
/// @notice Launches a fixed-supply token and seeds its permanent Uniswap v4 position in one transaction.
/// @dev The registry sets launch policy. The hook supplies the live platform rate for its pools.
/// Pausing new launches leaves existing markets tradable. Only the configured router can launch for a creator.
contract KraktFactory is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Protocol release number, for indexers and SDKs.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Longest token name, in bytes.
    uint256 public constant MAX_NAME_BYTES = 64;
    /// @notice Longest token symbol, in bytes.
    uint256 public constant MAX_SYMBOL_BYTES = 16;
    /// @notice Maximum creator fee of 300 basis points (3%).
    uint16 public constant MAX_PROJECT_FEE_BPS = Types.MAX_PROJECT_FEE_BPS;
    /// @dev Enables holder accounting at launch for rewards or social escrow.
    uint8 private constant FEATURE_REWARDS = 1;
    /// @dev Allows a wallet-managed market to redirect its creator share to holders once.
    uint8 private constant FEATURE_CONVERTIBLE = 2;
    /// @dev Enables the second stream used to account for social escrow.
    uint8 private constant FEATURE_ESCROW_STREAM = 4;
    /// @notice Automatic payout minimum for future markets in 18-decimal USD.
    /// @dev Converted to quote units once at launch using the basis returned by LaunchCurve.minimumsBasis.
    uint256 public holderPayoutMinimumUsd = Types.PAYOUT_MINIMUM_USD;
    /// @notice When true, new launches revert. Trading and claiming on existing markets are never paused.
    bool public launchesPaused;

    /// @notice Whether new markets may specify a social identity for creator payouts. Initially false.
    bool public socialLaunchEnabled;

    /// @notice Emitted when the owner sets the social launch policy.
    /// @param enabled Whether new launches may specify a social identity.
    event SocialLaunchEnabledSet(bool enabled);

    /// @notice A launch supplied a social identity while social launches were disabled.
    error SocialLaunchDisabled();

    /// @notice Sets whether future markets may use social payouts.
    /// @dev Only the owner may change this setting. Existing claim windows remain unchanged.
    /// @param enabled True to accept a nonzero identity hash in the module configuration.
    function setSocialLaunchEnabled(bool enabled) external onlyOwner {
        socialLaunchEnabled = enabled;
        emit SocialLaunchEnabledSet(enabled);
    }

    /// @notice Token name, symbol and metadata.
    struct TokenConfig {
        /// @notice Token name, 1 to `MAX_NAME_BYTES` bytes.
        string name;
        /// @notice Token symbol, 1 to `MAX_SYMBOL_BYTES` bytes.
        string symbol;
        /// @notice ERC-7572 `contractURI`, written once at launch and never changeable afterwards.
        string metadataURI;
    }

    /// @notice A creator's launch choices.
    struct LaunchConfig {
        /// @notice Quote token, or address zero for native ETH. Must be allowed by the registry.
        address quote;
        /// @notice Initial creator fee in basis points of quote volume. The token type must allow this fee band.
        uint16 projectFeeBps;
        /// @notice Permanent ceiling on the creator fee in basis points, at least `projectFeeBps` and at most 300.
        /// The type must also allow the ceiling. A positive ceiling requires a fee module even at a zero initial rate.
        uint16 maxProjectFeeBps;
        /// @notice Token type id in the registry.
        bytes32 typeId;
        /// @notice Adapter id in the registry.
        bytes32 adapterId;
        /// @notice Target value of the full supply in 18-decimal USD, within the active launch cap range.
        uint256 startingMarketCapUsd;
        /// @notice ABI-encoded pair of uint256 values giving the expected quote cap and tolerance in basis points.
        /// Required for routed pricing. The expected cap must be positive and tolerance cannot exceed 10,000.
        bytes targetPin;
        /// @notice ABI-encoded `KraktRewards.Config` or `KraktProjectModule.ProjectConfig` for the selected type.
        /// At a zero fee ceiling, supply configuration only for modules that declare `worksWithoutFee()`.
        bytes moduleConfig;
        /// @notice Initial lock in seconds on the launch buy. Must be zero for direct launches.
        uint32 lockDuration;
        /// @notice Seconds over which the locked buy vests linearly once `lockDuration` ends. Zero releases it all
        /// at once.
        uint32 vestDuration;
        /// @notice Exactly 32 bytes encode a direct start cap in quote base units. Other lengths select curve
        /// valuation and require a target pin.
        bytes quotePrice;
        /// @notice Optional CREATE2 salt scoped to the creator and factory. Zero selects ordinary clone creation.
        bytes32 salt;
    }

    /// @notice Permanent dependencies set by `configure`.
    struct Wiring {
        /// @notice The market record store every launch registers in.
        KraktMarket marketCore;
        /// @notice Registry of token types, adapters and quote policy.
        KraktRegistry registry;
        /// @notice Pricing contract that computes the launch cap in quote units.
        LaunchCurve curves;
        /// @notice The Uniswap v4 pool manager, excluded from holder rewards.
        address poolManager;
    }

    /// @notice Token and module deployment choices derived from the launch settings.
    struct DeployPlan {
        /// @notice Bit mask of reward features encoded in the token clone.
        uint8 features;
        /// @notice Whether this launch also creates a module clone.
        bool deployModule;
    }

    /// @notice Launch dependencies. All addresses are zero until the owner calls `configure`.
    Wiring public wiring;
    /// @notice Only address allowed to launch on behalf of another account.
    address public launchRouter;

    /// @notice Records the token, opening price and initial fee rates at launch.
    /// @param token The new market's token.
    /// @param creator The market's creator.
    /// @param marketId The market's Uniswap v4 pool id.
    /// @param name Token name.
    /// @param symbol Token symbol.
    /// @param metadataURI The token's ERC-7572 `contractURI`.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param adapter The adapter that holds the market's liquidity.
    /// @param module Fee module clone, or zero when the launch creates none.
    /// @param typeId Token type id in the registry.
    /// @param protocolFeeBps Hook platform rate at launch in basis points. Read the hook for the current rate.
    /// @param projectFeeBps Creator fee, in basis points.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param startCap Target value of the full supply in raw quote units before tick rounding.
    /// @param initialSqrtPriceX96 The pool's starting price, as a Uniswap Q64.96 square root price.
    event Launch(
        address indexed token,
        address indexed creator,
        bytes32 indexed marketId,
        string name,
        string symbol,
        string metadataURI,
        address quote,
        address adapter,
        address module,
        bytes32 typeId,
        uint16 protocolFeeBps,
        uint16 projectFeeBps,
        uint256 startingMarketCapUsd,
        uint256 startCap,
        uint160 initialSqrtPriceX96
    );

    /// @notice The payout minimum for new launches changed.
    /// @param usd The new minimum, in USD with 18 decimals.
    event HolderPayoutMinimumSet(uint256 usd);

    /// @notice New launches were paused or resumed.
    /// @param paused True when new launches are paused.
    event LaunchesPausedSet(bool paused);

    /// @notice A launch or configuration input is invalid or the caller may not use this path.
    error InvalidLaunch();
    /// @notice The token name or symbol is empty or too long.
    error InvalidMetadata();
    /// @notice The creator fee is not allowed by the token type, or needs a module the type does not have.
    error InvalidProjectFee();
    /// @notice A token type reserved for the owner is launched by someone else.
    error OwnerOnly();
    /// @notice The registry does not allow the chosen quote.
    error QuoteNotAllowed();
    /// @notice The computed start cap falls outside the creator's `targetPin`.
    error StartCapMoved();
    /// @notice A launch using a valuation route must specify an expected cap and tolerance.
    error StartCapNotStated();
    /// @notice `configure` is called a second time.
    error AlreadyConfigured();
    /// @notice A launch is attempted while new launches are paused.
    error LaunchesPaused();

    /// @notice Creates the factory. It launches nothing until the owner calls `configure`.
    /// @param owner_ Initial owner responsible for wiring and new-market policy.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Sets the contracts the factory works with and the launch router. Callable once. Owner only.
    /// @dev Reverts with `AlreadyConfigured` on a second call, and with `InvalidLaunch` unless `KraktMarket`
    /// already lists this factory as a registrar and the router is non-zero. Each token type brings its own token
    /// deployer, which the registry checks.
    /// @param wiring_ The contracts the factory works with.
    /// @param launchRouter_ Only router authorized to launch on behalf of a creator.
    function configure(Wiring calldata wiring_, address launchRouter_) external onlyOwner {
        if (address(wiring.marketCore) != address(0)) revert AlreadyConfigured();
        if (!wiring_.marketCore.isRegistrar(address(this)) || launchRouter_ == address(0)) revert InvalidLaunch();
        wiring = wiring_;
        launchRouter = launchRouter_;
    }

    /// @notice Sets the payout minimum for future launches. Owner only.
    /// @dev Existing markets keep the quote amount fixed at their launch.
    /// @param usd The new minimum, in USD with 18 decimals.
    function setHolderPayoutMinimumUsd(uint256 usd) external onlyOwner {
        holderPayoutMinimumUsd = usd;
        emit HolderPayoutMinimumSet(usd);
    }

    /// @notice Pauses or resumes new launches. Owner only.
    /// @dev Trading and claiming on existing markets are never paused.
    /// @param paused True to pause new launches, false to resume them.
    function setLaunchesPaused(bool paused) external onlyOwner {
        launchesPaused = paused;
        emit LaunchesPausedSet(paused);
    }

    /// @notice Predicts the deterministic token address for a creator and launch configuration.
    /// @dev The address depends on the creator, factory, salt, metadata and feature bits. Prediction does not
    /// validate all launch conditions.
    /// @param creator The creator the salt is bound to.
    /// @param tokenConfig Token name, symbol and metadata of the launch.
    /// @param config Launch choices. Prediction uses `typeId`, `maxProjectFeeBps`, `moduleConfig` and `salt`.
    /// @return Predicted address, or zero for a zero salt or unsupported token kind.
    function predictToken(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config) external view returns (address) {
        if (config.salt == bytes32(0)) return address(0);
        Wiring memory w = wiring;
        KraktRegistry.TokenType memory tokenType;
        (tokenType.moduleImplementation,,, tokenType.tokenKind,,, tokenType.tokenDeployer) = w.registry.tokenTypes(config.typeId);
        if (tokenType.tokenKind != w.registry.TOKEN_UNIFIED()) return address(0);
        DeployPlan memory plan = _plan(w, tokenType, config);
        return ITokenPredict(tokenType.tokenDeployer)
            .predict(
                address(this),
                keccak256(abi.encode(creator, config.salt)),
                plan.features,
                tokenConfig.name,
                tokenConfig.symbol,
                tokenConfig.metadataURI
            );
    }

    /// @notice Creates a market with the caller as creator.
    /// @dev Direct launches reject lock and vesting periods. Use the router for a bundled purchase. Trading opens
    /// when the pool is configured.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launch(TokenConfig calldata tokenConfig, LaunchConfig calldata config)
        external
        nonReentrant
        returns (address token, bytes32 marketId)
    {
        if (config.lockDuration != 0 || config.vestDuration != 0) revert InvalidLaunch();
        return _launch(msg.sender, tokenConfig, config);
    }

    /// @notice Creates a market for the specified creator through the configured router.
    /// @dev Rejects a zero creator or any other caller. The router handles payment, the optional first buy and the
    /// creator lock.
    /// @param creator The market's creator. Must not be zero.
    /// @param tokenConfig Token name, symbol and metadata.
    /// @param config Launch choices.
    /// @return token The new token.
    /// @return marketId The market's Uniswap v4 pool id.
    function launchFor(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config)
        external
        nonReentrant
        returns (address token, bytes32 marketId)
    {
        if (creator == address(0) || msg.sender != launchRouter) revert InvalidLaunch();
        return _launch(creator, tokenConfig, config);
    }

    /// @dev Mint to the adapter, initialize the pool and register the market before initializing its module. The
    /// clone checks its immutable arguments against the registered record.
    function _launch(address creator, TokenConfig calldata tokenConfig, LaunchConfig calldata config)
        private
        returns (address token, bytes32 marketId)
    {
        if (launchesPaused) revert LaunchesPaused();
        _checkInputs(tokenConfig, config);

        Wiring memory w = wiring;
        KraktRegistry.TokenType memory tokenType = _tokenTypeFor(w, config, creator);
        address adapter = w.registry.adapters(config.adapterId);
        if (adapter == address(0)) revert InvalidLaunch();
        uint256 startCap = _startCap(w, config);
        DeployPlan memory plan = _plan(w, tokenType, config);

        token = _deployToken(tokenType.tokenDeployer, tokenConfig, plan, creator, config, adapter);
        address hook = KraktLiquidity(adapter).hook();
        (uint256 minPayout, uint256 threshold) = _jobSizes(w, config, startCap);

        address module;
        if (plan.deployModule) {
            module = _cloneModule(
                tokenType.moduleImplementation, hook, abi.encode(token, creator, config.quote, startCap, minPayout, uint64(block.timestamp))
            );

            if (plan.features != 0) RewardBase(token).setModule(module);
        }

        uint160 initialSqrtPriceX96;
        (marketId, initialSqrtPriceX96) = KraktLiquidity(adapter).createMarket(token, config.quote, startCap);

        Types.Market memory market_;
        market_.token = token;
        market_.quote = config.quote;
        market_.creator = creator;
        market_.adapter = adapter;
        market_.module = module;
        market_.protocolFeeBps = IHookControl(hook).platformFeeBps();
        market_.projectFeeBps = config.projectFeeBps;
        market_.launchBlock = uint64(block.number);
        market_.launchTimestamp = uint64(block.timestamp);
        market_.marketId = marketId;
        market_.typeId = config.typeId;
        market_.startingMarketCapUsd = uint96(config.startingMarketCapUsd);
        market_.startCap = startCap;
        w.marketCore.register(market_);

        IHookControl(hook).configurePool(token, marketId, module, config.projectFeeBps, config.maxProjectFeeBps, threshold);
        if (module != address(0)) IModuleInit(module).initialize(config.moduleConfig);

        _emitLaunch(token, creator, marketId, tokenConfig, config, adapter, module, market_.protocolFeeBps, startCap, initialSqrtPriceX96);
    }

    /// @dev Reverts with `InvalidMetadata` on an empty or too long name or symbol, and with `InvalidLaunch` on a
    /// starting market cap that does not fit the market record.
    function _checkInputs(TokenConfig calldata tokenConfig, LaunchConfig calldata config) private pure {
        uint256 nameLength = bytes(tokenConfig.name).length;
        uint256 symbolLength = bytes(tokenConfig.symbol).length;
        if (nameLength == 0 || nameLength > MAX_NAME_BYTES || symbolLength == 0 || symbolLength > MAX_SYMBOL_BYTES) {
            revert InvalidMetadata();
        }
        if (config.startingMarketCapUsd > type(uint96).max) revert InvalidLaunch();
    }

    /// @dev The payout minimum uses the valuation floor. The job threshold starts at the larger of that minimum
    /// and the ordinary trigger, capped at the batch limit. Both amounts have a one-unit floor.
    /// @return minPayout Smallest automatic payout the fee module makes, in quote base units.
    /// @return threshold Pending creator fees that trigger a job, in quote base units.
    function _jobSizes(Wiring memory w, LaunchConfig calldata config, uint256 startCap)
        private
        view
        returns (uint256 minPayout, uint256 threshold)
    {
        (uint256 basis, uint256 usd) = w.curves.minimumsBasis(config.startingMarketCapUsd, config.quote, startCap);
        minPayout = usd == 0 ? 1 : basis * holderPayoutMinimumUsd / usd;

        if (minPayout == 0) minPayout = 1;

        uint256 maxBatch = startCap * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        if (maxBatch == 0) maxBatch = 1;
        uint256 byStartCap = startCap * Types.JOB_THRESHOLD_BPS / Types.BPS;
        threshold = byStartCap > minPayout ? byStartCap : minPayout;
        if (threshold > maxBatch) threshold = maxBatch;
        if (threshold == 0) threshold = 1;
    }

    /// @dev Records the launch parameters alongside the actual opening price reported by the adapter.
    function _emitLaunch(
        address token,
        address creator,
        bytes32 marketId,
        TokenConfig calldata tokenConfig,
        LaunchConfig calldata config,
        address adapter,
        address module,
        uint16 protocolFeeBps,
        uint256 startCap,
        uint160 initialSqrtPriceX96
    ) private {
        emit Launch(
            token,
            creator,
            marketId,
            tokenConfig.name,
            tokenConfig.symbol,
            tokenConfig.metadataURI,
            config.quote,
            adapter,
            module,
            config.typeId,
            protocolFeeBps,
            config.projectFeeBps,
            config.startingMarketCapUsd,
            startCap,
            initialSqrtPriceX96
        );
    }

    /// @dev Checks the creator, token type, quote policy and both fee bands before deployment.
    function _tokenTypeFor(Wiring memory w, LaunchConfig calldata config, address creator)
        private
        view
        returns (KraktRegistry.TokenType memory tokenType)
    {
        (
            tokenType.moduleImplementation,
            ,
            tokenType.projectFeeMask,
            tokenType.tokenKind,
            tokenType.ownerOnly,
            tokenType.enabled,
            tokenType.tokenDeployer
        ) = w.registry.tokenTypes(config.typeId);
        if (!tokenType.enabled) revert InvalidLaunch();
        uint16 maxFeeBps = config.maxProjectFeeBps;
        if (
            config.projectFeeBps > maxFeeBps || !_feeAllowed(config.projectFeeBps, tokenType.projectFeeMask)
                || !_feeAllowed(maxFeeBps, tokenType.projectFeeMask)
        ) revert InvalidProjectFee();
        if (maxFeeBps != 0 && tokenType.moduleImplementation == address(0)) revert InvalidProjectFee();
        // At a zero ceiling the configuration must be present exactly when the module still serves the market.
        if (maxFeeBps == 0 && _worksWithoutFee(tokenType.moduleImplementation) != (config.moduleConfig.length != 0)) {
            revert InvalidLaunch();
        }
        if (!w.registry.quoteAllowed(config.quote)) revert QuoteNotAllowed();
        address owner_ = owner();
        if (tokenType.ownerOnly && creator != owner_ && msg.sender != owner_) revert OwnerOnly();
    }

    /// @dev Select reward features before deploying the token. Wallet-managed markets may later convert their
    /// payout share to holder rewards.
    function _plan(Wiring memory w, KraktRegistry.TokenType memory tokenType, LaunchConfig calldata config)
        private
        view
        returns (DeployPlan memory p)
    {
        uint8 kind = tokenType.tokenKind;
        if (kind != w.registry.TOKEN_UNIFIED()) revert InvalidLaunch();
        // A module may be needed at a zero initial fee for future fee changes or NFT features.
        p.deployModule = tokenType.moduleImplementation != address(0) && (config.maxProjectFeeBps != 0 || config.moduleConfig.length != 0);
        if (!p.deployModule) return p;

        if (config.moduleConfig.length < 128) revert InvalidLaunch();
        uint16 payoutBps;
        uint16 rewardBps;
        bytes32 identityHash;
        // Read only the fixed tuple head here. The clone decodes and validates the full configuration.
        bytes calldata raw = config.moduleConfig;
        assembly ("memory-safe") {
            let base := add(raw.offset, calldataload(raw.offset))
            payoutBps := calldataload(base)
            rewardBps := calldataload(add(base, 0x20))
            identityHash := calldataload(add(base, 0x40))
        }
        bool hasSocial = identityHash != bytes32(0);
        if (hasSocial && !socialLaunchEnabled) revert SocialLaunchDisabled();
        if (rewardBps != 0 || hasSocial) p.features |= FEATURE_REWARDS;
        if (hasSocial) p.features |= FEATURE_ESCROW_STREAM;
        if (payoutBps != 0 && !hasSocial) p.features |= FEATURE_CONVERTIBLE;
    }

    /// @dev A direct quote fixes the nominal cap. A routed price requires a pin. When present, the pin bounds
    /// either result relative to the expected amount.
    function _startCap(Wiring memory w, LaunchConfig calldata config) private view returns (uint256 startCap) {
        // A routed valuation can move between signing and execution. Require a pinned result in that case.
        if (config.quotePrice.length != 32 && config.targetPin.length == 0) revert StartCapNotStated();

        (startCap,) = w.curves.startCapForLaunchVia(config.startingMarketCapUsd, config.quote, config.quotePrice);
        if (config.targetPin.length != 0) {
            (uint256 expected, uint256 toleranceBps) = abi.decode(config.targetPin, (uint256, uint256));
            uint256 gap = startCap > expected ? startCap - expected : expected - startCap;
            if (expected == 0 || toleranceBps > Types.BPS || gap * Types.BPS > expected * toleranceBps) revert StartCapMoved();
        }
    }

    /// @dev Deploy through the type's own deployer, scope a nonzero salt to the creator and verify that the adapter
    /// receives the entire supply.
    function _deployToken(
        address deployer,
        TokenConfig calldata tokenConfig,
        DeployPlan memory plan,
        address creator,
        LaunchConfig calldata config,
        address adapter
    ) private returns (address token) {
        bytes32 deploySalt = config.salt == bytes32(0) ? bytes32(0) : keccak256(abi.encode(creator, config.salt));
        bytes memory data = abi.encode(plan.features, tokenConfig.metadataURI, deploySalt);
        token = ITokenDeployer(deployer).deployToken(tokenConfig.name, tokenConfig.symbol, adapter, Types.TOTAL_SUPPLY, data);

        if (IERC20(token).balanceOf(adapter) != Types.TOTAL_SUPPLY) revert InvalidLaunch();
        if (IERC20(token).totalSupply() != Types.TOTAL_SUPPLY) revert InvalidLaunch();
    }

    /// @dev Clones the type's module with its fixed settings as immutable arguments. When the implementation
    /// reports a `hook()`, it must be the adapter's hook, so a module built for another hook cannot be attached to
    /// this market.
    function _cloneModule(address implementation, address hook, bytes memory args) private returns (address module) {
        (bool ok, bytes memory data) = implementation.staticcall(abi.encodeWithSignature("hook()"));
        if (ok && data.length == 32 && abi.decode(data, (address)) != hook) revert InvalidLaunch();
        module = Clones.cloneWithImmutableArgs(implementation, args);
    }

    /// @dev Accepts only a successful one-word response encoding true.
    function _worksWithoutFee(address implementation) private view returns (bool) {
        (bool ok, bytes memory data) = implementation.staticcall(abi.encodeWithSignature("worksWithoutFee()"));
        return ok && data.length == 32 && abi.decode(data, (uint256)) == 1;
    }

    /// @dev Bit zero permits zero fees. Positive rates round up to the next whole percent to select bits 1 to 3.
    function _feeAllowed(uint16 projectFeeBps, uint8 mask) private pure returns (bool) {
        if (projectFeeBps > MAX_PROJECT_FEE_BPS) return false;
        return mask & (uint8(1) << uint8((projectFeeBps + 99) / 100)) != 0;
    }
}
