// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {KraktFactory} from "../src/core/KraktFactory.sol";
import {KraktRegistry} from "../src/core/KraktRegistry.sol";
import {IHookFee, KraktMarket} from "../src/core/KraktMarket.sol";
import {InkV1} from "../src/fees/InkV1.sol";
import {KraktBurner} from "../src/fees/KraktBurner.sol";
import {KraktFeeConverter} from "../src/fees/KraktFeeConverter.sol";
import {KraktFeeProxy} from "../src/fees/KraktFeeProxy.sol";
import {KraktFeeVault} from "../src/fees/KraktFeeVault.sol";
import {KraktReferrals} from "../src/fees/KraktReferrals.sol";
import {LaunchCurve} from "../src/launch/LaunchCurve.sol";
import {PoolDiscoveryValuation} from "../src/launch/PoolDiscoveryValuation.sol";
import {KraktLens} from "../src/lens/KraktLens.sol";
import {KraktQuoter} from "../src/lens/KraktQuoter.sol";
import {KraktProfileLens} from "../src/lens/KraktProfileLens.sol";
import {KraktSwapQuoter} from "../src/lens/KraktSwapQuoter.sol";
import {TypeIds} from "../src/libraries/TypeIds.sol";
import {KraktHook} from "../src/market/KraktHook.sol";
import {KraktLock} from "../src/market/KraktLock.sol";
import {KraktRouter} from "../src/market/KraktRouter.sol";
import {KraktLiquidity} from "../src/market/KraktLiquidity.sol";
import {ISignatureTransfer, KraktOrders} from "../src/market/KraktOrders.sol";
import {ISignedTransfer, KraktSwap} from "../src/market/KraktSwap.sol";
import {KraktCommunityRewards} from "../src/community/KraktCommunityRewards.sol";
import {KraktTakeover} from "../src/community/KraktTakeover.sol";
import {KraktDualNft} from "../src/nft/KraktDualNft.sol";
import {KraktDualProjectModule} from "../src/nft/KraktDualProjectModule.sol";
import {KraktCoinNft} from "../src/nft/KraktCoinNft.sol";
import {Krakt404Nft} from "../src/nft/Krakt404Nft.sol";
import {KraktDropFactory} from "../src/nft/KraktDropFactory.sol";
import {KraktNftMarket} from "../src/nft/KraktNftMarket.sol";
import {IEntropy} from "../src/project/EntropyUser.sol";
import {KraktAutoLiquidity} from "../src/project/KraktAutoLiquidity.sol";
import {KraktBuyback} from "../src/project/KraktBuyback.sol";
import {KraktProjectModule} from "../src/project/KraktProjectModule.sol";
import {Krakt404Deployer} from "../src/tokens/Krakt404Deployer.sol";
import {KraktTokenDeployer} from "../src/tokens/TokenDeployers.sol";

/// @title Deploy
/// @notice Constructs a Krakt V2 deployment from the selected chain, signer and protocol configuration.
/// @dev On Ink (57073), checks the configured dependencies against the existing KRAKT market before broadcast.
/// The deployer owns the new contracts during setup. A distinct owner must accept each pending transfer.
/// Launches open after configuration. Reading V1 market data does not redirect V1 revenue.
contract Deploy is Script {
    /// @dev Registry id of the Uniswap v4 adapter.
    bytes32 internal constant V4_ADAPTER_ID = keccak256("KRAKT_V4_ADAPTER");
    /// @dev Tick spacing of every market pool.
    int24 internal constant TICK_SPACING = 60;
    /// @dev Canonical Permit2 address. The signed order contract is deployed only if code exists here.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    /// @dev KRAKT traded against native ETH on the original Ink market.
    address internal constant INK_KRAKT = 0xeBAdB0eC09651afc67dB9038393fC7d3FCbA9668;
    /// @dev V1 registry queried for the quote asset and adapter.
    address internal constant INK_V1_MARKET = 0xE2bcDE55174C5029B88A226743B396CA7CF92F4d;
    /// @dev Swaps through this V1 hook pay its fee and bypass the additional router charge.
    address internal constant INK_V1_HOOK = 0xDBB6Eae350374ab9C6b5fc65F00B8f3532CD60cC;
    /// @dev V1 adapter expected to hold the KRAKT market position.
    address internal constant INK_V1_ADAPTER = 0xCa5D923BEaa5396e8802a37E9607b3fa6dE54B0a;
    /// @dev Gas budget for a single automatic payout job.
    uint256 internal constant JOB_GAS = 550_000;
    /// @dev How long holders vote on a new manager of a community coin.
    uint48 internal constant TAKEOVER_VOTING = 3 days;
    /// @dev How long a passed vote can be carried out.
    uint48 internal constant TAKEOVER_EXECUTION = 2 days;
    /// @dev Wait between two proposals of one account on the same coin.
    uint48 internal constant TAKEOVER_COOLDOWN = 7 days;
    /// @dev Bits 0 and 1 admit project fees from 0% through 1%.
    uint8 internal constant PROJECT_FEES_0_TO_1 = 0x03;
    /// @dev Bits 0 through 3 admit project fees from 0% through 3%.
    uint8 internal constant PROJECT_FEES_0_TO_3 = 0x0F;
    /// @dev Initial registry value in basis points. Trades read the current rate from `KraktHook.platformFeeBps`.
    uint16 internal constant PLATFORM_FEE_BPS = 100;
    /// @dev The hook's permissions, encoded in the low bits of its address.
    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    /// @dev One additional venue admitted to KraktSwap at deployment.
    struct SwapVenue {
        /// @notice Factory or pool manager address.
        address venue;

        /// @notice Pool model used to validate and execute swaps.
        KraktSwap.Kind kind;

        /// @notice Fee of its pairs, in millionths, for `Kind.Pair`.
        uint24 pairFee;
    }

    /// @dev Deployment inputs shared by the script and local test fixtures.
    struct ProtocolConfig {
        /// @notice Final owner when handover is enabled.
        address owner;

        /// @notice Leave the owner roles with the operator when true.
        bool keepOwnership;

        /// @notice Recipient of treasury credits and any ETH withdrawn from the burner.
        address treasury;

        /// @notice Signer of the order-specific inviter and creator attribution.
        address attributionSigner;

        /// @notice Account authorized to submit fee sales and KRAKT purchases.
        address conversionOperator;

        /// @notice KRAKT on Ink, or the explicitly selected token on another chain.
        address krakt;

        /// @notice Existing KRAKT market registry on Ink.
        address v1Market;

        /// @notice Initial signing authority for social payout accounts.
        address socialVerifier;

        /// @notice Uniswap v4 PoolManager on this chain.
        address poolManager;

        /// @notice Read-only view over the configured PoolManager.
        address stateView;

        /// @notice Reference token valued at one USD.
        address usdAsset;

        /// @notice Optional V3 factory used for price discovery.
        address v3Factory;

        /// @notice Wrapped ETH used in V3 pairs.
        address wrappedNative;

        /// @notice Earlier hook whose markets charge the platform fee themselves, or zero for none.
        address earlierHook;

        /// @notice Exchanges for `KraktSwap`, besides the configured PoolManager.
        SwapVenue[] swapVenues;

        /// @notice Automatic payout minimum in 18-decimal USD. Zero keeps the factory default.
        uint256 payoutMinimumUsd;

        /// @notice Reviewed wei per USD for native currency valuation.
        uint256 fallbackNativePerUsd;

        /// @notice Gas budget for each hook payout job.
        uint256 jobGas;

        /// @notice Seconds allowed for the initial social claim.
        uint64 socialClaimWindow;

        /// @notice Pyth Entropy v2 contract, or zero on a chain without it. Coins with NFTs and random sales need it.
        address entropy;

        /// @notice Include collection, marketplace and NFT-backed launch contracts when true.
        bool nfts;
    }

    /// @dev References used to configure the system and build the address manifest.
    struct Deployment {
        /// @notice Launch entry point.
        KraktFactory factory;

        /// @notice Market records and lifecycle events.
        KraktMarket marketCore;

        /// @notice Policy for new markets.
        KraktRegistry registry;

        /// @notice V4 fee accounting and payout scheduler.
        KraktHook hook;

        /// @notice Custodian of the permanent launch positions.
        KraktLiquidity adapter;

        /// @notice Bundled purchases and swaps.
        KraktRouter router;

        /// @notice Fixed vault accounting for platform credits, fee sales and each market's pending project fees.
        KraktFeeVault ledger;

        /// @notice Converter proxy. The vault owner sets policy and the factory owner controls upgrades.
        KraktFeeConverter converter;

        /// @notice Burner proxy. The vault owner sets purchase policy and may return funded ETH to treasury.
        KraktBurner burner;

        /// @notice Compatibility registry for the existing lenses. No active binders at deployment.
        KraktReferrals referrals;

        /// @notice Launch valuation bounds and routing.
        LaunchCurve curves;

        /// @notice Pool discovery and quote pricing.
        PoolDiscoveryValuation valuation;

        /// @notice Deployer of immutable token clones.
        KraktTokenDeployer marketTokens;

        /// @notice Shared implementation for reward clones.
        KraktCommunityRewards marketModule;

        /// @notice Votes in which holders of community coins replace the manager.
        KraktTakeover takeover;

        /// @notice Shared implementation of the fee module of Project launches.
        KraktProjectModule projectModule;

        /// @notice Project module configured with the Coin + NFT controller.
        KraktProjectModule nftModule;

        /// @notice Project tool implementations in buyback, liquidity and NFT order.
        address[3] projectTools;

        /// @notice Deployer of Krakt 404 coins and their sealed cards.
        Krakt404Deployer tokens404;

        /// @notice Project module configured with the Krakt 404 controller.
        KraktProjectModule module404;

        /// @notice The Dual project implementation, with its own NFT controller.
        KraktDualProjectModule dualModule;

        /// @notice Launches collections without a coin.
        KraktDropFactory dropFactory;

        /// @notice Secondary market for listings and offers.
        KraktNftMarket nftMarket;

        /// @notice Signed order executor, or zero when Permit2 is unavailable.
        KraktOrders orders;

        /// @notice Multi-venue router for Krakt and external assets.
        KraktSwap swap;

        /// @notice Route quotes for KraktSwap.
        KraktSwapQuoter swapQuoter;

        /// @notice Market and account summaries.
        KraktLens lens;

        /// @notice Holder, liquidity and vesting views.
        KraktProfileLens profileLens;

        /// @notice Read-only swap estimates.
        KraktQuoter quoter;

        /// @notice Factory for creator vesting boxes.
        KraktLock creatorLock;
    }

    /// @notice Reads the chain's configuration, deploys the protocol and records the resulting addresses.
    /// @dev Requires CHAIN_ID to match the connected network and rejects a nonempty PRIVATE_KEY.
    /// KEEP_OWNERSHIP must agree with whether the external sender is the configured final owner.
    /// @return d Deployed contracts and shared implementations.
    function run() external returns (Deployment memory d) {
        ProtocolConfig memory config = _readConfig();
        require(block.chainid == vm.envUint("CHAIN_ID"), "CHAIN_ID does not match the connected chain");
        _checkConfig(config);
        address deployer = msg.sender;
        require(deployer != DEFAULT_SENDER && deployer != address(0), "select an external signer with --sender");
        require(config.owner != address(0) && config.keepOwnership == (config.owner == deployer), "OWNER and KEEP_OWNERSHIP disagree");
        _checkFeeWallets(config, deployer);
        require(config.socialVerifier != deployer && config.socialVerifier != config.owner, "use a separate verifier");
        require(bytes(vm.envOr("PRIVATE_KEY", string(""))).length == 0, "use an external signer");
        if (_writesMainnetManifest()) {
            require(!_isPublicTestAccount(deployer), "invalid deployer");
        }
        vm.startBroadcast(deployer);
        d = _deployAll(config, deployer, CREATE2_FACTORY);
        vm.stopBroadcast();
        _write(config, d);
    }

    /// @dev Reject overlapping treasury, attribution, execution and privileged roles before broadcasting.
    /// @param config Selected wallet roles and chain configuration.
    /// @param deployer Sender that initially owns the protocol contracts.
    function _checkFeeWallets(ProtocolConfig memory config, address deployer) internal view {
        address[3] memory wallets = [config.treasury, config.attributionSigner, config.conversionOperator];
        bool live = _writesMainnetManifest();
        for (uint256 i; i < wallets.length; ++i) {
            address wallet = wallets[i];
            require(wallet != address(0), "missing fee role");
            require(wallet != deployer && wallet != config.owner && wallet != config.socialVerifier, "fee role is a privileged account");
            for (uint256 j; j < i; ++j) {
                require(wallet != wallets[j], "duplicate fee role");
            }
            if (live) require(!_isPublicTestAccount(wallet), "fee role is a public test account");
        }
    }

    /// @dev Validate required dependency code and the chain-specific Ink addresses before deployment.
    /// @param config Proposed protocol configuration.
    function _checkConfig(ProtocolConfig memory config) internal view {
        require(config.socialVerifier != address(0), "SOCIAL_VERIFIER is not set");
        require(config.poolManager.code.length != 0, "POOL_MANAGER has no code on this chain");
        require(config.stateView.code.length != 0, "STATE_VIEW has no code on this chain");
        require(config.usdAsset.code.length != 0, "USD_ASSET has no code on this chain");
        require(config.wrappedNative == address(0) || config.wrappedNative.code.length != 0, "WRAPPED_NATIVE has no code on this chain");
        require(config.v3Factory == address(0) || config.v3Factory.code.length != 0, "V3_FACTORY has no code on this chain");
        require(!config.nfts || config.entropy != address(0), "NFT deployment requires ENTROPY");
        require(config.entropy == address(0) || config.entropy.code.length != 0, "ENTROPY has no code on this chain");
        // Hook permissions depend on the CREATE2 deployer used to derive the address.
        require(CREATE2_FACTORY.code.length != 0, "the CREATE2 deployer has no code on this chain");
        if (block.chainid == 57073) {
            // Require the Ink pool manager and state view used by the existing KRAKT market.
            require(
                config.poolManager == 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32
                    && config.stateView == 0x76Fd297e2D437cd7f76d50F01AfE6160f86e9990,
                "wrong Ink v4 deployment"
            );
            _checkInkMarket(config);
            _checkInkFeeWrappers();
            address[3] memory bridges = _inkFeeBridges();
            for (uint256 i; i < bridges.length; ++i) {
                require(bridges[i].code.length != 0, "missing Ink fee bridge");
            }
            require(config.entropy == 0xD458261E832415CFd3BAE5E416FdF3230ce6F134, "wrong Ink Entropy");
            require(config.usdAsset == 0x2D270e6886d130D724215A266106e6832161EAEd, "wrong Ink USDC");
            require(
                config.wrappedNative == 0x4200000000000000000000000000000000000006 && config.wrappedNative.code.length != 0,
                "wrong Ink WETH"
            );
            require(
                config.v3Factory == 0x640887A9ba3A9C53Ed27D0F7e8246A4F933f3424 && config.v3Factory.code.length != 0, "wrong Ink v3 factory"
            );
        }
        if (_writesMainnetManifest()) {
            require(!_isPublicTestAccount(config.owner), "OWNER is a public test account");
            require(!_isPublicTestAccount(config.socialVerifier), "SOCIAL_VERIFIER is a public test account");
        }
    }

    /// @dev Use the target directory to distinguish live-role validation from a rehearsal.
    /// @return True when DEPLOYMENTS_DIR resolves to the default deployments directory.
    function _writesMainnetManifest() internal view returns (bool) {
        return keccak256(bytes(vm.envOr("DEPLOYMENTS_DIR", string("deployments")))) == keccak256("deployments");
    }

    /// @dev Identify the first ten default Anvil accounts.
    /// @param account Candidate role address.
    /// @return True if the address belongs to the blocked test set.
    function _isPublicTestAccount(address account) internal pure returns (bool) {
        address[10] memory blocked = [
            0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266,
            0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC,
            0x90F79bf6EB2c4f870365E785982E1f101E93b906,
            0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65,
            0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc,
            0x976EA74026E726554dB657fA54763abd0C3a0aa9,
            0x14dC79964da2C08b23698B3D3cc7Ca32193d9955,
            0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f,
            0xa0Ee7A142d267C1f36714E4a8F75612F20a79720
        ];
        for (uint256 i; i < blocked.length; ++i) {
            if (blocked[i] == account) return true;
        }
        return false;
    }

    /// @dev Read environment inputs and scale PAYOUT_MINIMUM_USD from whole dollars to 18 decimals.
    /// @return config Deployment inputs with a three-day social claim window unless overridden.
    function _readConfig() internal view returns (ProtocolConfig memory config) {
        config.keepOwnership = vm.envOr("KEEP_OWNERSHIP", false);
        config.owner = vm.envAddress("OWNER");
        config.treasury = vm.envAddress("TREASURY");
        config.attributionSigner = vm.envAddress("ATTRIBUTION_SIGNER");
        config.conversionOperator = vm.envAddress("CONVERSION_OPERATOR");
        if (block.chainid == 57073) {
            config.krakt = INK_KRAKT;
            config.v1Market = INK_V1_MARKET;
        } else {
            // Never fund a permanently inert test burner from the deployment entry point.
            config.krakt = vm.envAddress("KRAKT");
            config.v1Market = vm.envAddress("V1_MARKET");
            require(
                config.krakt != address(0) && config.v1Market != address(0) && vm.envAddress("EARLIER_HOOK") != address(0),
                "missing buyback market"
            );
        }
        config.socialVerifier = vm.envAddress("SOCIAL_VERIFIER");
        config.poolManager = vm.envAddress("POOL_MANAGER");
        config.stateView = vm.envAddress("STATE_VIEW");
        config.usdAsset = vm.envAddress("USD_ASSET");
        config.v3Factory = vm.envAddress("V3_FACTORY");
        config.wrappedNative = vm.envAddress("WRAPPED_NATIVE");
        config.earlierHook = vm.envOr("EARLIER_HOOK", address(0));
        config.swapVenues = _readSwapVenues();
        config.payoutMinimumUsd = vm.envOr("PAYOUT_MINIMUM_USD", uint256(0)) * 1 ether;
        config.fallbackNativePerUsd = vm.envUint("FALLBACK_NATIVE_PER_USD_WEI");
        config.jobGas = JOB_GAS;
        uint256 window = vm.envOr("SOCIAL_CLAIM_WINDOW", uint256(3 days));
        require(window >= 1 hours && window <= 365 days, "social claim window out of bounds");
        config.socialClaimWindow = uint64(window);
        config.entropy = vm.envOr("ENTROPY", address(0));
        config.nfts = vm.envOr("DEPLOY_NFTS", false);
    }

    /// @dev Decode parallel lists of venue addresses, pool kinds and fees in millionths.
    /// @return list Ordered registrations for the additional swap venues.
    function _readSwapVenues() private view returns (SwapVenue[] memory list) {
        address[] memory venues = vm.envOr("SWAP_VENUES", ",", new address[](0));
        uint256[] memory kinds = vm.envOr("SWAP_KINDS", ",", new uint256[](0));
        uint256[] memory fees = vm.envOr("SWAP_PAIR_FEES", ",", new uint256[](0));
        require(
            venues.length == kinds.length && venues.length == fees.length, "SWAP_VENUES, SWAP_KINDS and SWAP_PAIR_FEES differ in length"
        );
        list = new SwapVenue[](venues.length);
        for (uint256 i; i < list.length; ++i) {
            require(fees[i] < 1e6, "a pair fee is a part of a million");
            list[i] = SwapVenue(venues[i], KraktSwap.Kind(kinds[i]), uint24(fees[i]));
        }
    }

    /// @dev Configure markets, the fixed vault and both fee proxies before opening public launches.
    /// @param config Validated protocol and chain parameters.
    /// @param operator Initial owner of the contracts, distinct from the fee conversion operator.
    /// @param create2Deployer Factory used to derive the permission-encoded hook address.
    /// @return d Deployed addresses, including any optional NFT and order contracts.
    function _deployAll(ProtocolConfig memory config, address operator, address create2Deployer)
        internal
        virtual
        returns (Deployment memory d)
    {
        d.factory = new KraktFactory(operator);
        // Keep the factory paused through registration of launch types, routers and fee destinations.
        d.factory.setLaunchesPaused(true);
        d.marketCore = new KraktMarket(operator, address(d.factory));
        d.registry = new KraktRegistry(operator);
        d.valuation = new PoolDiscoveryValuation(operator, config.stateView, config.usdAsset);
        if (config.v3Factory != address(0) && config.wrappedNative != address(0)) {
            d.valuation.configureV3(config.v3Factory, config.wrappedNative);
        }
        if (block.chainid == 57073) _setInkFeePools(d.valuation);
        (uint256 nativePerUsd, bool live) = _liveNativePerUsd(d.valuation);
        if (!live) nativePerUsd = config.fallbackNativePerUsd;

        _requireNear(nativePerUsd, config.fallbackNativePerUsd);
        d.valuation.setFallbackRate(address(0), nativePerUsd);
        console2.log(
            live ? "gas coin priced from the chain's pools; wei per dollar:" : "no pool prices the gas coin; chain file's wei per dollar:",
            nativePerUsd
        );
        d.curves = new LaunchCurve(address(d.valuation));

        d.hook = _deployHook(config.poolManager, d.marketCore, operator, create2Deployer, config.jobGas);
        d.adapter = new KraktLiquidity(d.marketCore, IPoolManager(config.poolManager), address(d.hook), TICK_SPACING);
        d.referrals = new KraktReferrals(operator);
        d.ledger = new KraktFeeVault(operator, address(d.hook), d.referrals, config.treasury);
        require(d.ledger.owner() == operator && d.ledger.treasury() == config.treasury, "vault initialization");
        d.creatorLock = new KraktLock(d.factory, d.marketCore);
        d.router = new KraktRouter(d.factory, d.marketCore, IPoolManager(config.poolManager), d.referrals, d.creatorLock, d.adapter);
        d.hook.configure(d.ledger, address(d.adapter));
        d.hook.setTrustedRouter(address(d.router), true);
        if (config.payoutMinimumUsd != 0) d.factory.setHolderPayoutMinimumUsd(config.payoutMinimumUsd);
        d.marketTokens = new KraktTokenDeployer(
            address(d.factory), address(d.adapter), config.poolManager, address(d.hook), address(d.ledger), address(d.router)
        );

        d.factory
            .configure(
                KraktFactory.Wiring({marketCore: d.marketCore, registry: d.registry, curves: d.curves, poolManager: config.poolManager}),
                address(d.router)
            );

        _registerTypes(config, d);
        if (config.nfts) _deployNfts(config, d, operator);
        if (PERMIT2.code.length != 0) {
            d.orders = new KraktOrders(IPoolManager(config.poolManager), ISignatureTransfer(PERMIT2), d.marketCore);
            d.hook.setTrustedRouter(address(d.orders), true);
        }
        _deploySwap(config, d, operator, nativePerUsd);
        d.lens = new KraktLens(d.marketCore, d.ledger, d.referrals);
        d.profileLens = new KraktProfileLens(d.marketCore, d.ledger, d.creatorLock);
        d.quoter = new KraktQuoter(d.router);

        _openLaunches(d);
        if (!config.keepOwnership) _handOver(config.owner, operator, d);
        else require(d.factory.owner() == operator, "factory owner mismatch");
        require(!d.factory.launchesPaused(), "launches must be open");
    }

    /// @dev Enable public coin and social launches, plus drops and packs when the drop factory exists.
    function _openLaunches(Deployment memory d) private {
        if (address(d.dropFactory) != address(0)) d.dropFactory.setSettings(false, true);
        d.factory.setSocialLaunchEnabled(true);
        d.factory.setLaunchesPaused(false);
    }

    /// @dev Bind the vault to both routers, the burner and the converter once. Recognized hooks collect their own fees.
    function _deploySwap(ProtocolConfig memory config, Deployment memory d, address operator, uint256 nativePerUsd) private {
        KraktBurner burnerLogic = new KraktBurner(d.ledger, config.krakt, config.v1Market);
        d.burner = KraktBurner(payable(address(new KraktFeeProxy(address(burnerLogic), address(d.factory), address(0), address(0)))));
        require(d.burner.interval() == 30 && d.burner.maxInterval() == 30, "burner initialization");
        d.swap =
            new KraktSwap(operator, IHookFee(address(d.hook)), address(d.ledger), config.wrappedNative, ISignedTransfer(PERMIT2), d.ledger);
        d.ledger.configureFees(address(d.router), address(d.swap), address(d.burner), config.attributionSigner);
        d.swap.setVenue(config.poolManager, KraktSwap.Kind.V4, 0);
        for (uint256 i; i < config.swapVenues.length; ++i) {
            SwapVenue memory item = config.swapVenues[i];
            d.swap.setVenue(item.venue, item.kind, item.pairFee);
        }
        d.swap.setChargesPlatformFee(address(d.hook), true);
        if (config.earlierHook != address(0)) d.swap.setChargesPlatformFee(config.earlierHook, true);
        d.hook.setTrustedRouter(address(d.swap), true);
        d.swapQuoter = new KraktSwapQuoter(d.swap);
        KraktFeeConverter converterLogic = new KraktFeeConverter(d.swapQuoter, config.conversionOperator);
        d.converter = KraktFeeConverter(
            address(new KraktFeeProxy(address(converterLogic), address(d.factory), config.conversionOperator, address(0)))
        );
        require(d.converter.operator() == config.conversionOperator, "converter initialization");
        d.ledger.setConverter(d.converter);
        if (block.chainid == 57073) {
            _setInkFeeRoutes(d.swap);
            d.converter.configureInk(nativePerUsd, address(d.valuation));
        }
    }

    /// @dev Verify the existing KRAKT/ETH pool, hook, adapter and V1 ledger without changing them.
    /// @param config V2 configuration to compare against Ink's live V1 dependencies.
    function _checkInkMarket(ProtocolConfig memory config) internal view {
        require(config.krakt == INK_KRAKT && config.krakt.code.length != 0 && config.v1Market == INK_V1_MARKET, "wrong Ink KRAKT market");
        require(config.earlierHook == INK_V1_HOOK, "wrong Ink V1 hook");
        (address quote, address adapter,,, uint64 launched) = KraktMarket(config.v1Market).tradeInfo(config.krakt);
        require(launched != 0 && quote == address(0) && adapter == INK_V1_ADAPTER, "wrong KRAKT/ETH pool");
        KraktHook hook = KraktHook(payable(config.earlierHook));
        require(address(hook.marketCore()) == config.v1Market && hook.adapter() == adapter, "wrong V1 hook wiring");
        require(address(hook.poolManager()) == config.poolManager, "wrong V1 pool manager");
        require(address(hook.feeLedger()) == address(InkV1.LEDGER) && hook.feeLedger().hook() == config.earlierHook, "wrong V1 ledger");
    }

    /// @return The USDC, USDG and USDT0 routing addresses on Ink, in that order.
    function _inkFeeBridges() internal pure returns (address[3] memory) {
        return [
            0x2D270e6886d130D724215A266106e6832161EAEd, // USDC
            0xe343167631d89B6Ffc58B88d6b7fB0228795491D, // USDG
            0x0200C29006150606B650577BBE7B6248F58470c1 // USDT0
        ];
    }

    /// @dev Pair each supported Ink stock with its approved ERC-4626 wrapper by address.
    /// @return Six pairs, each ordered as underlying token then wrapper.
    function _inkFeeWrappers() internal pure returns (address[2][6] memory) {
        return [
            [0x8aD3c73F833d3F9A523aB01476625F269aEB7Cf0, 0xc3FdBe3A68EE5dE461D30415a8165cf9Aefe1171], // TSLAx
            [0x9d275685dC284C8eB1C79f6ABA7a63Dc75ec890a, 0x943BF64D566c32A2Bcd41AC92FB63C111cC9De8f], // AAPLx
            [0xc845b2894dBddd03858fd2D643B4eF725fE0849d, 0xa8ddb5Cd96b5222AFe198316E9A57CAA642850D5], // NVDAx
            [0x68fa48B1C2FE52b3D776E1953e0E782b5044Ce28, 0x8e2eeD8b8B5E13Ea7BF38e50d7821d2C57309072], // SPCXx
            [0x90A2a4c76b5D8c0bc892A69EA28Aa775a8f2dD48, 0xE7E553Cd128F0011777323A0b44a7b96EA1CB540], // SPYx
            [0xa753A7395cAe905Cd615Da0B82A53E0560f250af, 0x4C1AE29c159838fC1b224636E28E086EB69101f7] // QQQx
        ];
    }

    /// @dev Hook permitted on the configured dynamic-fee v4 pools.
    address internal constant INK_DYNAMIC_FEE_HOOK = 0xe449E013004DB4a5681E9622ca10c5Ba0eA610cc;
    /// @dev Ink kBTC used in fee valuation.
    address internal constant INK_KBTC = 0x73E0C0d45E048D25Fc26Fa3159b0aA04BfA4Db98;
    /// @dev Ink kHYPE used in fee valuation.
    address internal constant INK_KHYPE = 0xAd09Cd20e513E4d8cB78036F77Ab9AfdE8555929;

    /// @dev Canonicalize currency order before storing the v4 key. A zero pool address selects v4.
    function _v4FeePool(address a, address b, uint24 fee, int24 spacing, address hook)
        private
        pure
        returns (PoolDiscoveryValuation.FeePool memory)
    {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return PoolDiscoveryValuation.FeePool(address(0), PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, spacing, IHooks(hook)));
    }

    /// @dev Use the approved dynamic fee hook and its required unit tick spacing.
    function _hookFeePool(address a, address b) private pure returns (PoolDiscoveryValuation.FeePool memory) {
        return _v4FeePool(a, b, LPFeeLibrary.DYNAMIC_FEE_FLAG, 1, INK_DYNAMIC_FEE_HOOK);
    }

    /// @dev A nonzero pool address selects the v3 price reader. Only currency ordering is shared with v4.
    function _v3FeePool(address pool, address a, address b) private pure returns (PoolDiscoveryValuation.FeePool memory item) {
        item = _v4FeePool(a, b, 0, 0, address(0));
        item.pool = pool;
    }

    /// @dev List each asset after the assets needed to price it. The valuation owner can update the lists.
    /// @return assets Ink price targets in dependency order.
    /// @return pools Approved reference pools for the corresponding target at each index.
    function _inkFeePools() internal view returns (address[] memory assets, PoolDiscoveryValuation.FeePool[][] memory pools) {
        address[3] memory dollars = _inkFeeBridges();
        (address usdc, address usdg, address usdt0) = (dollars[0], dollars[1], dollars[2]);
        address weth = 0x4200000000000000000000000000000000000006;
        address[2][6] memory stocks = _inkFeeWrappers();
        address spy = stocks[4][1];
        assets = new address[](9);
        pools = new PoolDiscoveryValuation.FeePool[][](9);
        assets[0] = address(0);
        pools[0] = new PoolDiscoveryValuation.FeePool[](5);
        pools[0][0] = _hookFeePool(usdt0, weth);
        pools[0][1] = _v3FeePool(0x63469B9532E95C3a269D3070A31cf9f5c23204e7, usdt0, weth);
        pools[0][2] = _hookFeePool(usdc, weth);
        pools[0][3] = _v4FeePool(address(0), usdc, 3000, 60, address(0));
        pools[0][4] = _v3FeePool(0x581307ABF9eB238c04B3e83dE5a53C5D1b144ec7, usdc, weth);
        assets[1] = INK_KBTC;
        pools[1] = new PoolDiscoveryValuation.FeePool[](3);
        pools[1][0] = _hookFeePool(usdt0, INK_KBTC);
        pools[1][1] = _v3FeePool(0xf3C750eA813eE9e71f801d68a668fcF9F980f5F4, usdt0, INK_KBTC);
        pools[1][2] = _v3FeePool(0x73E9F7ECA69d7f2F93477757c4a8F34b8f088D0c, weth, INK_KBTC);
        assets[2] = INK_KHYPE;
        pools[2] = new PoolDiscoveryValuation.FeePool[](1);
        pools[2][0] = _v4FeePool(usdc, INK_KHYPE, 2500, 25, address(0));
        assets[3] = spy;
        pools[3] = new PoolDiscoveryValuation.FeePool[](2);
        pools[3][0] = _hookFeePool(usdg, spy);
        pools[3][1] = _v3FeePool(0x06fB000Fe9C6505Eb3b2CdF52445d8C7d5690F47, usdg, spy);
        assets[4] = stocks[5][1]; // wQQQx
        pools[4] = new PoolDiscoveryValuation.FeePool[](1);
        pools[4][0] = _hookFeePool(usdg, assets[4]);
        assets[5] = stocks[0][1]; // wTSLAx
        pools[5] = new PoolDiscoveryValuation.FeePool[](2);
        pools[5][0] = _hookFeePool(spy, assets[5]);
        pools[5][1] = _v3FeePool(0x09444CbDfF5CD4437150a1f26865a3Ed85D8ED5E, usdg, assets[5]);
        assets[6] = stocks[3][1]; // wSPCXx
        pools[6] = new PoolDiscoveryValuation.FeePool[](2);
        pools[6][0] = _hookFeePool(spy, assets[6]);
        pools[6][1] = _v3FeePool(0xDf1531451f6D97f847B27FaC671738D113db1406, usdg, assets[6]);
        assets[7] = stocks[2][1]; // wNVDAx
        pools[7] = new PoolDiscoveryValuation.FeePool[](1);
        pools[7][0] = _hookFeePool(spy, assets[7]);
        assets[8] = stocks[1][1]; // wAAPLx
        pools[8] = new PoolDiscoveryValuation.FeePool[](1);
        pools[8][0] = _v3FeePool(0x8986Bb68391ad5b0aFd7605e8075b273ca0189D6, usdg, assets[8]);
    }

    /// @dev Add USDG and USDT0 alongside USDC before installing the dependent pool lists.
    function _setInkFeePools(PoolDiscoveryValuation valuation) private {
        address[3] memory dollars = _inkFeeBridges();
        valuation.setFeeDollar(dollars[1], true);
        valuation.setFeeDollar(dollars[2], true);
        (address[] memory assets, PoolDiscoveryValuation.FeePool[][] memory pools) = _inkFeePools();
        for (uint256 i; i < assets.length; ++i) {
            valuation.setFeePools(assets[i], pools[i]);
        }
    }

    /// @dev Require deployed code on each side of every pair and verify the wrapper's reported underlying.
    function _checkInkFeeWrappers() internal view {
        address[2][6] memory pairs = _inkFeeWrappers();
        for (uint256 i; i < pairs.length; ++i) {
            address asset = pairs[i][0];
            address vault = pairs[i][1];
            require(asset.code.length != 0 && vault.code.length != 0, "missing Ink stock or wrapper");
            require(IERC4626(vault).asset() == asset, "wrong Ink stock wrapper");
        }
    }

    /// @dev Enable the approved bridges, dynamic hook and stock wrappers, then verify the wrapper assignments.
    function _setInkFeeRoutes(KraktSwap swap) private {
        address[3] memory bridges = _inkFeeBridges();
        for (uint256 i; i < bridges.length; ++i) {
            swap.setFeeBridge(bridges[i], true);
        }
        // The reviewed wNVDAx pool exits through wSPYx. Only the wrapper is a bridge.
        address[2][6] memory pairs = _inkFeeWrappers();
        swap.setFeeBridge(pairs[4][1], true);
        require(swap.feeBridges(pairs[4][1]), "missing wSPYx fee bridge");
        swap.setFeeHook(INK_DYNAMIC_FEE_HOOK, true);
        for (uint256 i; i < pairs.length; ++i) {
            swap.setFeeWrapper(pairs[i][0], pairs[i][1]);
            require(swap.feeWrappers(pairs[i][0]) == pairs[i][1], "Ink fee wrapper mismatch");
        }
    }

    /// @dev Enforce the initial rate check only during setup.
    /// @param live Selected wei per USD, falling back to the reviewed value when no live rate is available.
    /// @param reviewed Nonzero reference in wei per USD. The accepted interval is 50% to 150% of this value.
    function _requireNear(uint256 live, uint256 reviewed) internal pure {
        require(reviewed != 0, "FALLBACK_NATIVE_PER_USD_WEI is not set");
        require(live * 2 >= reviewed && live <= reviewed * 3 / 2, "the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI");
    }

    /// @dev Use the approved fee pools on Ink. Other chains may use the general price reader.
    /// @return nativePerUsd Reported native units per USD, or zero if the general price query reverts.
    /// @return live Whether the selected source qualifies for initial pricing.
    function _liveNativePerUsd(PoolDiscoveryValuation valuation) private view returns (uint256 nativePerUsd, bool live) {
        // Avoid general pool discovery when seeding the Ink fee reference.
        if (block.chainid == 57073) {
            (nativePerUsd,,, live) = valuation.feePriceInfoDetailed(address(0), 1 ether);
            return (nativePerUsd, live);
        }
        try valuation.priceInfo(address(0), 1 ether) returns (uint256 amount, PoolDiscoveryValuation.Source source, uint128) {
            live = amount != 0 && (source == PoolDiscoveryValuation.Source.Pool || source == PoolDiscoveryValuation.Source.Stable);
            nativePerUsd = amount;
        } catch {}
    }

    /// @dev Deploys `KraktHook` at an address whose low bits encode its permissions, found by mining a CREATE2
    /// salt.
    function _deployHook(address poolManager, KraktMarket marketCore, address operator, address create2Deployer, uint256 jobGas)
        private
        returns (KraktHook hook)
    {
        bytes memory args = abi.encode(operator, poolManager, marketCore, jobGas);
        (address expected, bytes32 salt) = HookMiner.find(create2Deployer, HOOK_FLAGS, type(KraktHook).creationCode, args);
        hook = new KraktHook{salt: salt}(operator, IPoolManager(poolManager), marketCore, jobGas);
        require(address(hook) == expected, "hook address mismatch");
    }

    /// @dev Configure the adapter and quote policy before registering the three base launch types.
    function _registerTypes(ProtocolConfig memory config, Deployment memory d) private {
        d.takeover = new KraktTakeover(d.marketCore, d.creatorLock, TAKEOVER_VOTING, TAKEOVER_EXECUTION, TAKEOVER_COOLDOWN);
        d.marketModule = new KraktCommunityRewards(
            d.marketCore,
            address(d.hook),
            address(d.ledger),
            d.adapter,
            config.socialVerifier,
            config.socialClaimWindow,
            d.factory,
            d.takeover
        );
        _deployProjectModule(config, d);
        KraktRegistry registry = d.registry;
        registry.setAdapter(V4_ADAPTER_ID, address(d.adapter));
        registry.setListedQuote(address(0), true);
        registry.setListedQuote(config.usdAsset, true);
        registry.setOpenQuotes(true);
        _registerType(d, TypeIds.UNIFIED, address(d.marketModule), PROJECT_FEES_0_TO_3);
        _registerType(d, TypeIds.MEMECOIN, address(d.marketModule), PROJECT_FEES_0_TO_1);
        _registerType(d, TypeIds.PROJECT, address(d.projectModule), PROJECT_FEES_0_TO_3);
    }

    /// @dev Configure the NFT launch modules, 404 deployer, drop factory and secondary marketplace.
    function _deployNfts(ProtocolConfig memory config, Deployment memory d, address operator) private {
        d.projectTools[2] = address(new KraktCoinNft(d.marketCore, IEntropy(config.entropy)));
        d.nftModule = _newProjectModule(config, d, d.projectTools);
        address[3] memory with404 = [d.projectTools[0], d.projectTools[1], address(new Krakt404Nft(d.marketCore, IEntropy(config.entropy)))];
        d.module404 = _newProjectModule(config, d, with404);
        d.dualModule = new KraktDualProjectModule(
            d.marketCore,
            address(d.hook),
            address(d.ledger),
            d.adapter,
            config.socialVerifier,
            config.socialClaimWindow,
            d.factory,
            [d.projectTools[0], d.projectTools[1], address(new KraktDualNft(d.marketCore, IEntropy(config.entropy)))]
        );
        d.tokens404 = new Krakt404Deployer(
            d.marketCore,
            address(d.factory),
            address(d.adapter),
            config.poolManager,
            address(d.hook),
            address(d.ledger),
            address(d.router),
            d.creatorLock
        );
        d.dropFactory = new KraktDropFactory(operator, d.ledger, IHookFee(address(d.hook)), IEntropy(config.entropy));
        d.nftMarket = new KraktNftMarket(operator, d.ledger, config.wrappedNative);
        // Dual requires a positive project fee.
        _registerType(d, TypeIds.DUAL_NFT, address(d.dualModule), 0x0E);
        _registerType(d, TypeIds.COIN_NFT, address(d.nftModule), PROJECT_FEES_0_TO_3);
        _registerType(d, TypeIds.KRAKT_404, address(d.module404), PROJECT_FEES_0_TO_3);
    }

    /// @dev Initialize the project buyback and liquidity tools. The base project type leaves the NFT slot empty.
    function _deployProjectModule(ProtocolConfig memory config, Deployment memory d) private {
        d.projectTools =
            [address(new KraktBuyback(d.marketCore, d.adapter)), address(new KraktAutoLiquidity(d.marketCore, d.adapter)), address(0)];
        d.projectModule = _newProjectModule(config, d, d.projectTools);
    }

    /// @dev Use the same hook, vault, social verifier and claim window for both project variants.
    function _newProjectModule(ProtocolConfig memory config, Deployment memory d, address[3] memory tools)
        private
        returns (KraktProjectModule)
    {
        return new KraktProjectModule(
            d.marketCore, address(d.hook), address(d.ledger), d.adapter, config.socialVerifier, config.socialClaimWindow, d.factory, tools
        );
    }

    /// @dev Register an enabled public launch type with the specified fee bands and token deployer.
    function _registerType(Deployment memory d, bytes32 typeId, address module, uint8 feeMask) private {
        d.registry
            .setTokenType(
                typeId,
                KraktRegistry.TokenType(
                    module,
                    PLATFORM_FEE_BPS,
                    feeMask,
                    d.registry.TOKEN_UNIFIED(),
                    false,
                    true,
                    typeId == TypeIds.KRAKT_404 ? address(d.tokens404) : address(d.marketTokens)
                )
            );
    }

    /// @dev Offers every owned contract to `owner` and checks each offer. The deployer stays the owner of a contract
    /// until `owner` calls `acceptOwnership` on it.
    function _handOver(address owner, address operator, Deployment memory d) private {
        Ownable2Step[10] memory owned = _owned(d);
        for (uint256 i; i < owned.length; ++i) {
            if (address(owned[i]) == address(0)) continue;
            require(owned[i].owner() == operator, "contract not held by the deployer");
            owned[i].transferOwnership(owner);
            require(owned[i].pendingOwner() == owner, "ownership offer failed");
        }
    }

    /// @dev Enumerate the two-step ownership transfers. Empty NFT slots are skipped during handover.
    /// @param d Configured deployment.
    /// @return Owned contracts in handover order.
    function _owned(Deployment memory d) internal pure returns (Ownable2Step[10] memory) {
        return [
            Ownable2Step(address(d.factory)),
            Ownable2Step(address(d.marketCore)),
            Ownable2Step(address(d.registry)),
            Ownable2Step(address(d.valuation)),
            Ownable2Step(address(d.hook)),
            Ownable2Step(address(d.referrals)),
            Ownable2Step(address(d.ledger)),
            Ownable2Step(address(d.dropFactory)),
            Ownable2Step(address(d.nftMarket)),
            Ownable2Step(address(d.swap))
        ];
    }

    /// @dev Report the fixed vault, proxy and logic addresses separately. Write the address record only on broadcast.
    function _write(ProtocolConfig memory config, Deployment memory d) private {
        string memory lines = string.concat(
            _line("CHAIN_ID", address(0), vm.toString(block.chainid)),
            _line("START_BLOCK", address(0), vm.toString(block.number)),
            _line("LAUNCH_FACTORY", address(d.factory), ""),
            _line("LAUNCH_REGISTRY", address(d.registry), ""),
            _line("MARKET_CORE", address(d.marketCore), ""),
            _line("KRAKT_HOOK", address(d.hook), ""),
            _line("KRAKT_ROUTER", address(d.router), ""),
            _line("V4_ADAPTER", address(d.adapter), ""),
            _line("FEE_LEDGER", address(d.ledger), ""),
            _line("FEE_CONVERTER", address(d.converter), ""),
            _line("KRAKT_BURNER", address(d.burner), ""),
            _line("FEE_CONVERTER_IMPLEMENTATION", KraktFeeProxy(payable(address(d.converter))).feeImplementation(), ""),
            _line("KRAKT_BURNER_IMPLEMENTATION", KraktFeeProxy(payable(address(d.burner))).feeImplementation(), ""),
            _line("REFERRALS", address(d.referrals), "")
        );
        lines = string.concat(
            lines,
            _line("MARKET_MODULE", address(d.marketModule), ""),
            _line("PROJECT_MODULE", address(d.projectModule), ""),
            _line("NFT_MODULE", address(d.nftModule), ""),
            _line("DUAL_MODULE", address(d.dualModule), ""),
            _line("MODULE_404", address(d.module404), ""),
            _line("TOKEN_DEPLOYER_404", address(d.tokens404), ""),
            _line("DROP_FACTORY", address(d.dropFactory), ""),
            _line("NFT_MARKET", address(d.nftMarket), ""),
            _line("KRAKT_ORDERS", address(d.orders), ""),
            _line("TAKEOVER", address(d.takeover), ""),
            _line("KRAKT_SWAP", address(d.swap), ""),
            _line("SWAP_QUOTER", address(d.swapQuoter), ""),
            _line("CURVES", address(d.curves), ""),
            _line("VALUATION", address(d.valuation), ""),
            _line("MARKET_TOKEN_DEPLOYER", address(d.marketTokens), ""),
            _line("MARKET_LENS", address(d.lens), ""),
            _line("PROFILE_LENS", address(d.profileLens), ""),
            _line("MARKET_QUOTER", address(d.quoter), ""),
            _line("CREATOR_LOCK", address(d.creatorLock), "")
        );
        lines = string.concat(
            lines,
            _line("POOL_MANAGER", config.poolManager, ""),
            _line("STATE_VIEW", config.stateView, ""),
            _line("USD_ASSET", config.usdAsset, ""),
            _line("V3_FACTORY", config.v3Factory, ""),
            _line("WRAPPED_NATIVE", config.wrappedNative, ""),
            _line("REHEARSAL", address(0), _writesMainnetManifest() ? "false" : "true"),
            _line("KEEP_OWNERSHIP", address(0), config.keepOwnership ? "true" : "false"),
            _line("OWNER", config.owner, "")
        );
        console2.log(lines);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            string memory dir = vm.envOr("DEPLOYMENTS_DIR", string("deployments"));
            require(
                keccak256(bytes(dir)) == keccak256("deployments") || _startsWith(dir, "deployments/rehearsal/"),
                "DEPLOYMENTS_DIR must be deployments or under deployments/rehearsal/"
            );
            vm.writeFile(string.concat(dir, "/", vm.toString(block.chainid), ".env"), lines);
        }
    }

    /// @dev Require a nonempty subdirectory under the rehearsal path.
    function _startsWith(string memory text, string memory prefix) private pure returns (bool) {
        bytes memory t = bytes(text);
        bytes memory p = bytes(prefix);
        if (t.length <= p.length) return false;
        for (uint256 i; i < p.length; ++i) {
            if (t[i] != p[i]) return false;
        }
        return true;
    }

    /// @dev Encode a single NAME=value line, formatting the address when no explicit value is supplied.
    function _line(string memory name, address account, string memory value) private pure returns (string memory) {
        return string.concat(name, "=", bytes(value).length != 0 ? value : vm.toString(account), "\n");
    }
}
