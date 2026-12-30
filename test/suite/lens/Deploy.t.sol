// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktRegistry} from "../../../src/core/KraktRegistry.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {LaunchCurve} from "../../../src/launch/LaunchCurve.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev An account that runs the deploy script once or more, so a second deploy does not come from the test contract itself.
contract SecondDeployer is Deploy {
    function deploy(ProtocolConfig memory config) external returns (Deployment memory) {
        return _deployAll(config, address(this), address(this));
    }
}

/// @dev The deploy script's result: owners, wiring, hook address bits, the release number, the price guard, removed
///      features and the size of every contract. The fixture itself runs the script, so each test here reads a real deploy.
contract DeployTest is KraktBase {
    ProtocolConfig internal used;

    /// @dev Remembers the config the fixture deployed with, so a second deploy starts from the same chain addresses without
    ///      creating the fork again.
    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        used = config;
    }

    /// @dev The deployer of the second deploys, a fresh account every time. It owns the second deploy while ownership is kept.
    SecondDeployer internal secondDeployer;

    function _second(ProtocolConfig memory config) internal returns (Deployment memory out) {
        secondDeployer = new SecondDeployer();
        out = secondDeployer.deploy(config);
    }

    /// @dev `_requireNear` is internal; this lets a test call it as an external call that can be expected to revert.
    function requireNear(uint256 live, uint256 reviewed) external pure {
        _requireNear(live, reviewed);
    }

    // ---------------------------------------------------------------- owners and release

    function checkFeeWallets(ProtocolConfig memory config) external view {
        _checkFeeWallets(config, address(this));
    }

    function test_feePreflightRejectsSharedAndMissingRoles() public {
        ProtocolConfig memory config = used;
        this.checkFeeWallets(config);
        config.attributionSigner = config.treasury;
        vm.expectRevert(bytes("duplicate fee role"));
        this.checkFeeWallets(config);
        config.attributionSigner = config.conversionOperator;
        vm.expectRevert(bytes("duplicate fee role"));
        this.checkFeeWallets(config);
        config.attributionSigner = address(0);
        vm.expectRevert(bytes("missing fee role"));
        this.checkFeeWallets(config);
    }

    function test_conversionOperatorMustBeIndependentAndNonzero() public {
        ProtocolConfig memory config = used;
        config.conversionOperator = config.attributionSigner;
        vm.expectRevert(bytes("duplicate fee role"));
        this.checkFeeWallets(config);
        config.conversionOperator = config.owner;
        vm.expectRevert(bytes("fee role is a privileged account"));
        this.checkFeeWallets(config);
        config.conversionOperator = address(0);
        vm.expectRevert(bytes("missing fee role"));
        this.checkFeeWallets(config);
    }

    function test_feePreflightSeparatesAuthoritiesFromFeeRoles() public {
        ProtocolConfig memory config = used;
        address[3] memory privileged = [config.owner, config.socialVerifier, address(this)];
        for (uint256 i; i < privileged.length; ++i) {
            config.treasury = privileged[i];
            vm.expectRevert(bytes("fee role is a privileged account"));
            this.checkFeeWallets(config);
        }
    }

    function test_feePreflightRejectsPublicAnvilAccountsOutsideRehearsals() public {
        if (!_writesMainnetManifest()) return;
        ProtocolConfig memory config = used;
        config.treasury = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
        vm.expectRevert(bytes("fee role is a public test account"));
        this.checkFeeWallets(config);
    }

    /// @dev Everyone can launch every type when the deploy ends. Only the owner can pause later.
    function test_everyLaunchTypeIsPublicAfterTheDeploy() public {
        Deployment memory fresh = _second(used);
        assertFalse(fresh.factory.launchesPaused());
        assertTrue(fresh.factory.socialLaunchEnabled());
        assertFalse(fresh.dropFactory.paused());
        assertTrue(fresh.dropFactory.packsAllowed());
        bytes32[6] memory ids = [
            TypeIds.UNIFIED, TypeIds.MEMECOIN, TypeIds.PROJECT, TypeIds.DUAL_NFT, TypeIds.COIN_NFT, TypeIds.KRAKT_404
        ];
        for (uint256 i; i < ids.length; ++i) {
            (address module,,,, bool ownerOnly, bool enabled,) = fresh.registry.tokenTypes(ids[i]);
            assertGt(module.code.length, 0);
            assertTrue(enabled && !ownerOnly);
        }
        vm.prank(alice);
        vm.expectRevert();
        fresh.factory.setLaunchesPaused(true);
        vm.startPrank(owner);
        fresh.factory.acceptOwnership();
        fresh.factory.setLaunchesPaused(true);
        vm.stopPrank();
        assertTrue(fresh.factory.launchesPaused());
    }

    function test_ownerHoldsEveryOwnableContract() public view {
        Ownable[7] memory owned = [
            Ownable(address(d.factory)),
            Ownable(address(d.marketCore)),
            Ownable(address(d.registry)),
            Ownable(address(d.valuation)),
            Ownable(address(d.hook)),
            Ownable(address(d.referrals)),
            Ownable(address(d.ledger))
        ];
        for (uint256 i; i < owned.length; ++i) {
            assertEq(owned[i].owner(), owner, "owner of every ownable contract");
            assertTrue(owned[i].owner() != address(this), "the deployer keeps nothing");
        }
    }

    function test_theDeployerCannotCallOwnerFunctionsAfterTheHandover() public {
        vm.expectRevert();
        d.registry.setOpenQuotes(false);
        vm.expectRevert();
        d.hook.setTrustedRouter(address(0xBEEF), true);
        vm.expectRevert();
        d.ledger.setTreasury(address(0xBEEF));
        vm.expectRevert();
        d.referrals.setAuthorizedBinder(address(0xBEEF), true);
        vm.expectRevert();
        d.marketCore.setRegistrar(address(0xBEEF), true);
        KraktFactory.Wiring memory empty;
        vm.expectRevert();
        d.factory.configure(empty, address(0xBEEF));
    }

    function test_everyContractReportsReleaseFive() public view {
        assertEq(d.factory.PROTOCOL_RELEASE(), 5);
        assertEq(d.marketCore.PROTOCOL_RELEASE(), 5);
        assertEq(d.hook.PROTOCOL_RELEASE(), 5);
        assertEq(d.router.PROTOCOL_RELEASE(), 5);
        assertEq(d.marketModule.PROTOCOL_RELEASE(), 5);
        assertEq(d.lens.PROTOCOL_RELEASE(), 5);
        assertEq(d.profileLens.PROTOCOL_RELEASE(), 5);
    }

    function test_noDeployedAddressIsZero() public view {
        assertTrue(address(d.factory) != address(0));
        assertTrue(address(d.marketCore) != address(0));
        assertTrue(address(d.registry) != address(0));
        assertTrue(address(d.hook) != address(0));
        assertTrue(address(d.adapter) != address(0));
        assertTrue(address(d.router) != address(0));
        assertTrue(address(d.ledger) != address(0));
        assertTrue(address(d.referrals) != address(0));
        assertTrue(address(d.curves) != address(0));
        assertTrue(address(d.valuation) != address(0));
        assertTrue(address(d.marketTokens) != address(0));
        assertTrue(address(d.marketModule) != address(0));
        assertTrue(address(d.lens) != address(0));
        assertTrue(address(d.profileLens) != address(0));
        assertTrue(address(d.quoter) != address(0));
        assertTrue(address(d.creatorLock) != address(0));
    }

    // ---------------------------------------------------------------- wiring

    function test_hookIsWiredToTheLedgerAdapterAndRouter() public view {
        assertEq(address(d.hook.feeLedger()), address(d.ledger));
        assertEq(d.hook.adapter(), address(d.adapter));
        assertEq(address(d.hook.marketCore()), address(d.marketCore));
        assertTrue(d.hook.trustedRouter(address(d.router)), "the router is trusted");
        assertFalse(d.hook.trustedRouter(address(swapper)), "a generic swap contract is not");
        assertEq(d.hook.JOB_GAS(), JOB_GAS);
    }

    function test_referralsLedgerAdapterAndFactoryAreWired() public view {
        assertTrue(d.referrals.authorizedBinder(address(d.router)), "the fixture enables legacy binder tests");
        assertFalse(d.referrals.authorizedBinder(address(d.hook)));
        assertEq(d.ledger.hook(), address(d.hook));
        assertEq(d.ledger.treasury(), treasury);
        assertEq(d.adapter.hook(), address(d.hook));
        assertEq(address(d.adapter.marketCore()), address(d.marketCore));
        assertEq(d.factory.launchRouter(), address(d.router));
        assertTrue(d.marketCore.isRegistrar(address(d.factory)), "the factory registers markets");
        assertFalse(d.marketCore.isRegistrar(address(this)));
        assertFalse(d.marketCore.isRegistrar(address(d.router)));
    }

    function test_registryHoldsTheUnifiedTypeTheAdapterAndTheQuotePolicy() public view {
        (address module, uint16 protocolBps, uint8 mask, uint8 kind, bool ownerOnly, bool enabled, address tokenDeployer) =
            d.registry.tokenTypes(TypeIds.UNIFIED);
        assertEq(module, address(d.marketModule));
        assertEq(protocolBps, 100, "flat 1% protocol fee");
        assertEq(mask, 0x0F, "any creator fee from 0 to 3 percent");
        assertEq(kind, d.registry.TOKEN_UNIFIED());
        assertFalse(ownerOnly);
        assertTrue(enabled);
        assertEq(tokenDeployer, address(d.marketTokens));
        assertEq(d.registry.adapters(ADAPTER_ID), address(d.adapter));
        assertTrue(d.registry.openQuotes(), "any pooled token may be a quote");
        assertTrue(d.registry.listedQuote(address(0)), "the native coin is listed");
        assertTrue(d.registry.listedQuote(d.valuation.usdAsset()), "the dollar asset is listed");
        assertTrue(d.registry.quoteAllowed(address(quote18)), "open quotes allow an unlisted token");
    }

    function test_theLaunchFactoryIsConfiguredWithTheDeployedContracts() public {
        // A launch only works when every wiring step took place: it uses the registry, curves, token deployer, hook and adapter.
        address token = _launchPlain("WIRED");
        assertEq(d.marketCore.market(token).adapter, address(d.adapter));
        (
            KraktMarket wiredCore,
            KraktRegistry wiredRegistry,
            LaunchCurve wiredCurves,
            address wiredPoolManager
        ) = d.factory.wiring();
        assertEq(address(wiredCore), address(d.marketCore));
        assertEq(address(wiredRegistry), address(d.registry));
        assertEq(address(wiredCurves), address(d.curves));
        assertEq(wiredPoolManager, address(manager));
    }

    function test_priceFallbackRateIsSetAndNearTheReviewedOne() public view {
        uint256 rate = d.valuation.fallbackQuotePerUsd(address(0));
        assertGt(rate, 0);
        assertGe(rate * 2, used.fallbackNativePerUsd);
        assertLe(rate, used.fallbackNativePerUsd * 3 / 2);
        assertEq(d.valuation.usdAsset(), used.usdAsset);
        if (!forked) assertEq(rate, used.fallbackNativePerUsd, "with no pool on the local chain the reviewed rate is used");
    }

    function test_configuredPeriodsReachTheContracts() public view {
        assertEq(d.marketModule.claimWindow(), 3 days);
        assertEq(d.marketModule.hook(), address(d.hook));
        assertEq(d.marketModule.feeLedger(), address(d.ledger));
        assertEq(address(d.router.marketCore()), address(d.marketCore));
    }

    // ---------------------------------------------------------------- hook address

    function test_hookAddressHasExactlyTheIntendedPermissionBits() public view {
        uint160 intended = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        assertEq(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK, intended, "no bit more, no bit fewer");
        IHooks hook = IHooks(address(d.hook));
        assertTrue(Hooks.hasPermission(hook, Hooks.BEFORE_SWAP_FLAG));
        assertTrue(Hooks.hasPermission(hook, Hooks.AFTER_SWAP_FLAG));
        assertTrue(Hooks.hasPermission(hook, Hooks.BEFORE_INITIALIZE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_INITIALIZE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_ADD_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_ADD_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_REMOVE_LIQUIDITY_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.BEFORE_DONATE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_DONATE_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG));
        assertFalse(Hooks.hasPermission(hook, Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG));
    }

    function test_aSecondDeployMinesAnotherValidHookAddress() public {
        Deployment memory other = _second(used);
        uint160 intended = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        assertEq(uint160(address(other.hook)) & Hooks.ALL_HOOK_MASK, intended);
        assertTrue(address(other.hook) != address(d.hook));
    }

    // ---------------------------------------------------------------- price guard of the deploy

    function test_requireNearAcceptsTheReviewedRateAndBothEdgesOfItsBand() public view {
        this.requireNearView(1000, 1000);
        this.requireNearView(500, 1000);
        this.requireNearView(1500, 1000);
        this.requireNearView(2_000_000, 1_999_999);
    }

    /// @dev A view wrapper so the passing cases can be called from a view test.
    function requireNearView(uint256 live, uint256 reviewed) external pure {
        _requireNear(live, reviewed);
    }

    function test_requireNearRefusesAPriceBelowHalfOrAboveOneAndAHalfTimes() public {
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(499, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(1501, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(1, 1_000_000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(0, 1000);
        vm.expectRevert(bytes("the gas coin's live price is far from FALLBACK_NATIVE_PER_USD_WEI"));
        this.requireNear(type(uint128).max, 1000);
    }

    function test_requireNearRefusesAnUnsetReviewedRate() public {
        vm.expectRevert(bytes("FALLBACK_NATIVE_PER_USD_WEI is not set"));
        this.requireNear(1000, 0);
    }

    function test_aDeployWithoutAReviewedRateStops() public {
        ProtocolConfig memory config = used;
        config.fallbackNativePerUsd = 0;
        vm.expectRevert();
        this.deploySecond(config);
    }

    function test_aLocalDeployWithNoPoolTakesTheReviewedRateAsGiven() public {
        if (forked) return;
        // Without a pool the live read is not used, so the reviewed rate is accepted as it is; only a pooled price is compared.
        ProtocolConfig memory config = used;
        config.fallbackNativePerUsd = 1;
        Deployment memory other = _second(config);
        assertEq(other.valuation.fallbackQuotePerUsd(address(0)), 1);
    }

    function deploySecond(ProtocolConfig memory config) external returns (Deployment memory) {
        return _second(config);
    }

    // ---------------------------------------------------------------- keepOwnership, payout minimum, periods

    function test_keepOwnershipLeavesEverythingWithTheDeployer() public {
        ProtocolConfig memory config = used;
        config.keepOwnership = true;
        config.owner = address(0);
        Deployment memory other = _second(config);
        address deployer = address(secondDeployer);
        assertEq(other.factory.owner(), deployer);
        assertEq(other.marketCore.owner(), deployer);
        assertEq(other.registry.owner(), deployer);
        assertEq(other.valuation.owner(), deployer);
        assertEq(other.hook.owner(), deployer);
        assertEq(other.referrals.owner(), deployer);
        assertEq(other.ledger.owner(), deployer);
    }

    function test_withoutKeepOwnershipEveryContractIsOfferedToTheOwner() public {
        ProtocolConfig memory config = used;
        config.keepOwnership = false;
        Deployment memory other = _second(config);
        Ownable2Step[10] memory owned = _owned(other);
        for (uint256 i; i < owned.length; ++i) {
            assertEq(owned[i].pendingOwner(), owner);
            assertEq(owned[i].owner(), address(secondDeployer), "nothing moves before the owner accepts");
            vm.prank(owner);
            owned[i].acceptOwnership();
            assertEq(owned[i].owner(), owner);
        }
    }

    /// @dev The first release has no NFTs: none of their contracts exist, their types are unknown, and the rest is complete.
    function test_aDeployWithoutNftsLeavesThemOut() public {
        ProtocolConfig memory config = used;
        config.nfts = false;
        config.keepOwnership = false;
        Deployment memory other = _second(config);
        assertEq(address(other.nftModule), address(0));
        assertEq(address(other.dualModule), address(0));
        assertEq(address(other.module404), address(0));
        assertEq(address(other.tokens404), address(0));
        assertEq(address(other.dropFactory), address(0));
        assertEq(address(other.nftMarket), address(0));
        assertEq(other.projectTools[2], address(0));
        bytes32[3] memory without = [TypeIds.DUAL_NFT, TypeIds.COIN_NFT, TypeIds.KRAKT_404];
        for (uint256 i; i < without.length; ++i) {
            (address implementation,,,,, bool enabled,) = other.registry.tokenTypes(without[i]);
            assertEq(implementation, address(0));
            assertFalse(enabled);
        }
        (address simple,,,,, bool simpleOn,) = other.registry.tokenTypes(TypeIds.MEMECOIN);
        (address project,,,,, bool projectOn,) = other.registry.tokenTypes(TypeIds.PROJECT);
        assertEq(simple, address(other.marketModule));
        assertEq(project, address(other.projectModule));
        assertTrue(simpleOn && projectOn);
        Ownable2Step[10] memory owned = _owned(other);
        uint256 offered;
        for (uint256 i; i < owned.length; ++i) {
            if (address(owned[i]) == address(0)) continue;
            assertEq(owned[i].pendingOwner(), owner);
            ++offered;
        }
        assertEq(offered, 8, "every contract but the two for NFT sales");
    }

    function test_tradeFeesRouteToConfiguredVaultBeforeHandover() public {
        Deployment memory other = _second(used);
        assertEq(address(other.hook.feeLedger()), address(other.ledger));
        assertEq(other.swap.feeTo(), address(other.ledger));
        assertEq(other.ledger.launchRouter(), address(other.router));
        assertEq(other.ledger.swapRouter(), address(other.swap));
        assertEq(other.ledger.treasury(), used.treasury);
        assertEq(other.ledger.attributionSigner(), used.attributionSigner);
        assertEq(other.ledger.buybackWallet(), address(other.burner));
        assertEq(other.dropFactory.treasury(), address(other.ledger), "the vault divides the drop fees");
        assertEq(address(other.dropFactory.feeVault()), address(other.ledger));
        assertEq(address(other.nftMarket.feeVault()), address(other.ledger));
        (uint16 treasuryBps, uint16 referralBps, uint16 creatorBps, uint16 buybackBps) = other.ledger.shares();
        assertEq(treasuryBps, 5_000);
        assertEq(referralBps, 1_000);
        assertEq(creatorBps, 1_000);
        assertEq(buybackBps, 3_000);
        vm.prank(address(secondDeployer));
        vm.expectRevert();
        other.ledger.configureFees(address(other.router), address(other.swap), address(other.burner), used.attributionSigner);
    }

    function test_burnerUsesDeployedVaultAndReviewedInkInputs() public view {
        assertEq(address(d.burner.vault()), address(d.ledger));
        assertEq(d.burner.owner(), d.ledger.owner());
        assertEq(d.ledger.buybackWallet(), address(d.burner));
        assertEq(d.burner.krakt(), forked ? INK_KRAKT : address(0));
        assertEq(d.burner.v1Market(), forked ? INK_V1_MARKET : address(0));
        if (!forked) return;
        _checkInkMarket(used);
        _checkInkFeeWrappers();
        assertTrue(d.swap.chargesPlatformFee(INK_V1_HOOK));
        address[3] memory bridges = _inkFeeBridges();
        for (uint256 i; i < bridges.length; ++i) assertTrue(d.swap.feeBridges(bridges[i]));
        assertTrue(d.swap.feeHooks(INK_DYNAMIC_FEE_HOOK));
        address[2][6] memory pairs = _inkFeeWrappers();
        for (uint256 i; i < pairs.length; ++i) {
            assertEq(d.swap.feeWrappers(pairs[i][0]), pairs[i][1]);
            assertFalse(d.swap.feeBridges(pairs[i][0]));
            assertEq(d.swap.feeBridges(pairs[i][1]), i == 4, "only wSPYx is a stock bridge");
        }
        assertEq(d.valuation.feeDollars(pairs[4][1]), 0);
    }

    function test_converterBindingAndAuthorityFollowTheFeeVault() public {
        Deployment memory other = _second(used);
        assertEq(address(other.ledger.converter()), address(other.converter));
        assertEq(address(other.converter.vault()), address(other.ledger));
        assertEq(address(other.converter.router()), address(other.swap));
        assertEq(address(other.converter.quoter()), address(other.swapQuoter));
        assertEq(other.converter.operator(), used.conversionOperator);
        assertEq(other.converter.owner(), address(secondDeployer));

        vm.prank(owner);
        other.ledger.acceptOwnership();
        assertEq(other.converter.owner(), owner);
        address next = makeAddr("replacement conversion operator");
        vm.prank(address(secondDeployer));
        vm.expectRevert();
        other.converter.setOperator(next);
        vm.prank(used.conversionOperator);
        vm.expectRevert();
        other.converter.setOperator(next);
        vm.prank(owner);
        other.converter.setOperator(next);
        assertEq(other.converter.operator(), next);
    }

    function test_ownerCanRouteAllTradeFeesToTreasury() public {
        Deployment memory other = _second(used);
        vm.startPrank(owner);
        other.ledger.acceptOwnership();
        other.swap.acceptOwnership();
        other.ledger.setShares(10_000, 0, 0, 0);
        (uint16 treasuryBps, uint16 referralBps, uint16 creatorBps, uint16 buybackBps) = other.ledger.shares();
        assertEq(treasuryBps, 10_000);
        assertEq(referralBps + creatorBps + buybackBps, 0);
        assertEq(other.swap.feeTo(), address(other.ledger));
        other.swap.setFeeTo(treasury);
        assertEq(other.swap.feeTo(), treasury);
        vm.stopPrank();
    }

    function test_payoutMinimumReachesTheFactory() public {
        ProtocolConfig memory config = used;
        config.payoutMinimumUsd = 50 ether;
        Deployment memory other = _second(config);
        assertEq(other.factory.holderPayoutMinimumUsd(), 50 ether);
        assertEq(d.factory.holderPayoutMinimumUsd(), 5 ether, "unset keeps the default of 5 dollars");
        assertEq(Types.PAYOUT_MINIMUM_USD, 5 ether);
    }

    /// @dev The script's own default (3 days, `_readConfig`) is private and read from the environment, so it cannot be observed
    ///      here. This pins that the 3 day value the script passes is what the module ends up with, in a fresh deployment and in
    ///      the fixture, which uses the same 3 days.
    function test_socialClaimWindowOfThreeDaysReachesTheModule() public {
        ProtocolConfig memory config = used;
        config.socialClaimWindow = 3 days;
        Deployment memory other = _second(config);
        assertEq(other.marketModule.claimWindow(), 3 days);
        assertEq(d.marketModule.claimWindow(), 3 days, "the fixture config in KraktBase uses the 3 day window");
    }

    function test_theClaimPeriodFollowsTheConfig() public {
        ProtocolConfig memory config = used;
        config.socialClaimWindow = 5 days;
        Deployment memory other = _second(config);
        assertEq(other.marketModule.claimWindow(), 5 days);
    }

    // ---------------------------------------------------------------- features Krakt does not ship

    /// Only simple coins have a takeover, with the periods the docs name.
    function test_takeoverIsWiredToSimpleCoinsOnly() public {
        assertEq(address(d.marketModule.takeover()), address(d.takeover), "the module knows its takeover");
        assertEq(address(d.takeover.marketCore()), address(d.marketCore), "market registry");
        assertEq(address(d.takeover.creatorLock()), address(d.creatorLock), "creator lock");
        assertEq(d.takeover.votingPeriod(), 3 days, "voting");
        assertEq(d.takeover.executionWindow(), 2 days, "execution");
        assertEq(d.takeover.proposerCooldown(), 7 days, "cooldown");
        (bool ok,) = address(d.projectModule).call(abi.encodeWithSignature("takeover()"));
        assertFalse(ok, "no takeover on projects");
        (ok,) = address(d.nftModule).call(abi.encodeWithSignature("takeover()"));
        assertFalse(ok, "no takeover on coins with NFTs");
    }

    function test_noOmnichainSignerOrRelayedOrdersAreDeployed() public {
        (bool ok,) = address(d.factory).call(abi.encodeWithSignature("pveSigner()"));
        assertFalse(ok, "no PvE signer on the factory");
        (ok,) = address(d.router).call(abi.encodeWithSignature("nonces(address)", alice));
        assertFalse(ok, "no signed orders on the router");
    }

    function test_legacyRegistryStartsDisabledWithNoRouterBinders() public {
        Deployment memory fresh = _second(used);
        assertFalse(fresh.referrals.enabled());
        assertFalse(fresh.referrals.authorizedBinder(address(fresh.router)));
        assertFalse(fresh.referrals.authorizedBinder(address(fresh.swap)));
    }

    // ---------------------------------------------------------------- sizes

    function _size(address account, string memory name) internal returns (uint256 size) {
        size = account.code.length;
        emit log_named_uint(name, size);
        assertGt(size, 0, string.concat(name, " has code"));
        assertLt(size, 24_577, string.concat(name, " is under the 24,576 byte limit"));
    }

    function test_everyDeployedContractIsUnderTheContractSizeLimit() public {
        _size(address(d.factory), "KraktFactory");
        _size(address(d.marketCore), "KraktMarket");
        _size(address(d.registry), "KraktRegistry");
        _size(address(d.valuation), "PoolDiscoveryValuation");
        _size(address(d.hook), "KraktHook");
        _size(address(d.adapter), "KraktLiquidity");
        _size(address(d.router), "KraktRouter");
        _size(address(d.ledger), "KraktFeeVault");
        _size(address(d.converter), "KraktFeeConverter");
        _size(address(d.burner), "KraktBurner");
        _size(address(d.swap), "KraktSwap");
        _size(address(d.swapQuoter), "KraktSwapQuoter");
        _size(address(d.referrals), "KraktReferrals");
        _size(address(d.curves), "LaunchCurve");
        _size(address(d.marketTokens), "KraktTokenDeployer");
        _size(KraktTokenDeployer(address(d.marketTokens)).implementation(), "KraktToken implementation");
        _size(address(d.marketModule), "KraktRewards implementation");
        _size(address(d.lens), "KraktLens");
        _size(address(d.profileLens), "KraktProfileLens");
        _size(address(d.quoter), "KraktQuoter");
        _size(address(d.creatorLock), "KraktLock");
    }

    function test_aLaunchedMarketsCloneCodeIsSmall() public {
        address token = _launchLanes("CLONES", 5_000, 5_000);
        // A token clone also carries its name, symbol and metadata link in its code.
        assertLt(token.code.length, 1_000, "a market token is a minimal clone with its arguments");
        assertLt(address(_module(token)).code.length, 1_000, "a module is a minimal clone with its arguments");
    }
}
