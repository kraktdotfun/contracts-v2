// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktRegistry} from "../../../src/core/KraktRegistry.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {KraktTokenDeployer} from "../../../src/tokens/TokenDeployers.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev What a launch may choose: token types, creator fees, quotes, adapters, and who may change those lists.
contract LaunchRegistryTest is LaunchBase {
    bytes32 internal constant OTHER_TYPE = keccak256("OTHER_TEST_TYPE");

    function _unauthorized(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _type(address module, uint16 protocolFee, uint8 mask, bool ownerOnly, bool enabled)
        internal
        view
        returns (KraktRegistry.TokenType memory)
    {
        return KraktRegistry.TokenType(module, protocolFee, mask, d.registry.TOKEN_UNIFIED(), ownerOnly, enabled, address(d.marketTokens));
    }

    function _setType(bytes32 id, KraktRegistry.TokenType memory t) internal {
        vm.prank(owner);
        d.registry.setTokenType(id, t);
    }

    function _launchExpecting(address who, KraktFactory.LaunchConfig memory config, bytes memory error) internal {
        vm.prank(who);
        vm.expectRevert(error);
        d.factory.launch(_token("REG"), config);
    }

    // ---------------------------------------------------------------- what the deploy registers

    function test_deployRegistersTheUnifiedTypeAndTheAdapter() public view {
        (address module, uint16 protocolFee, uint8 mask, uint8 kind, bool ownerOnly, bool enabled, address deployer) =
            d.registry.tokenTypes(TypeIds.UNIFIED);
        assertEq(module, address(d.marketModule));
        assertEq(protocolFee, 100);
        assertEq(mask, 0x0F);
        assertEq(kind, d.registry.TOKEN_UNIFIED());
        assertFalse(ownerOnly);
        assertTrue(enabled);
        assertEq(deployer, address(d.marketTokens));
        assertEq(d.registry.adapters(ADAPTER_ID), address(d.adapter));
        assertTrue(d.registry.openQuotes());
        assertTrue(d.registry.listedQuote(address(0)));
        assertTrue(d.registry.quoteAllowed(address(0)));
    }

    // ---------------------------------------------------------------- creator fee mask

    function _lanesFor(uint16 fee) internal view returns (bytes memory) {
        return fee == 0 ? bytes("") : _lanes(10_000, 0);
    }

    function test_anyCreatorFeeUpToThreePercentIsAccepted() public {
        uint16[14] memory fees = [uint16(0), 1, 10, 20, 30, 50, 99, 100, 101, 170, 200, 201, 299, 300];
        for (uint256 i; i < fees.length; ++i) {
            address token = _launch(creator, "FEE", _cfg(fees[i], _lanesFor(fees[i])));
            assertEq(d.marketCore.market(token).projectFeeBps, fees[i]);
            assertEq(d.marketCore.market(token).protocolFeeBps, 100, "1% whatever the creator fee");
        }
    }

    function test_creatorFeesAboveThreePercentAreRefused() public {
        uint16[5] memory fees = [uint16(301), 350, 400, 10_000, type(uint16).max];
        for (uint256 i; i < fees.length; ++i) {
            _launchExpecting(creator, _cfg(fees[i], _lanes(10_000, 0)), abi.encodeWithSelector(KraktFactory.InvalidProjectFee.selector));
        }
    }

    function test_aMemecoinTakesAnyFeeUpToOnePercentAndAProjectUpToThree() public {
        uint16[6] memory low = [uint16(0), 1, 10, 30, 50, 100];
        for (uint256 i; i < low.length; ++i) {
            KraktFactory.LaunchConfig memory config = _cfg(low[i], _lanesFor(low[i]));
            config.typeId = TypeIds.MEMECOIN;
            address token = _launch(creator, "MEME", config);
            assertEq(d.marketCore.market(token).projectFeeBps, low[i]);
            assertEq(d.marketCore.market(token).typeId, TypeIds.MEMECOIN);
        }
        uint16[5] memory high = [uint16(101), 170, 200, 250, 300];
        for (uint256 i; i < high.length; ++i) {
            KraktFactory.LaunchConfig memory config = _cfg(high[i], _lanes(10_000, 0));
            config.typeId = TypeIds.MEMECOIN;
            _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidProjectFee.selector));
            config.typeId = TypeIds.PROJECT;
            config.moduleConfig = abi.encode(
                KraktProjectModule.ProjectConfig(
                    10_000, 0, bytes32(0), new address[](0), new uint16[](0), [uint16(10_000), 0, 0], ""
                )
            );
            assertEq(d.marketCore.market(_launch(creator, "PROJ", config)).projectFeeBps, high[i]);
        }
    }

    /// @dev Each type's tokens come from the deployer registered for it, and the predicted address follows it.
    function test_aTypeCreatesItsTokensThroughItsOwnDeployer() public {
        KraktTokenDeployer other = new KraktTokenDeployer(
            address(d.factory), address(d.adapter), address(manager), address(d.hook), address(d.ledger), address(d.router)
        );
        KraktRegistry.TokenType memory t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.tokenDeployer = address(other);
        _setType(OTHER_TYPE, t);
        KraktFactory.LaunchConfig memory config = _cfg(30, _lanes(5_000, 5_000));
        config.salt = bytes32(uint256(7));
        address usual = d.factory.predictToken(creator, _token("DEP"), config);
        config.typeId = OTHER_TYPE;
        address predicted = d.factory.predictToken(creator, _token("DEP"), config);
        assertTrue(predicted != usual, "another deployer, another address");
        address token = _launch(creator, "DEP", config);
        assertEq(token, predicted);
        // An EIP-1167 clone names its implementation in its code, right after the 10-byte prefix.
        bytes memory code = token.code;
        address implementation;
        assembly ("memory-safe") {
            implementation := shr(96, mload(add(code, 42)))
        }
        assertEq(implementation, other.implementation());
    }

    function test_aTypeMaskLimitsWhichCreatorFeesItAllows() public {
        // Mask 0b0101 allows no fee, and rates above 1% up to 2%.
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x05, false, true));
        KraktFactory.LaunchConfig memory config;
        uint16[2] memory allowed = [uint16(101), 200];
        for (uint256 i; i < allowed.length; ++i) {
            config = _cfg(allowed[i], _lanes(10_000, 0));
            config.typeId = OTHER_TYPE;
            _launch(creator, "M2", config);
        }
        config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launch(creator, "M0", config);
        uint16[4] memory refused = [uint16(1), 100, 201, 300];
        for (uint256 i; i < refused.length; ++i) {
            config = _cfg(refused[i], _lanes(10_000, 0));
            config.typeId = OTHER_TYPE;
            _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidProjectFee.selector));
        }
    }

    function test_aTypeWithNoModuleAllowsOnlyAZeroCreatorFee() public {
        _setType(OTHER_TYPE, _type(address(0), 100, 0x0F, false, true));
        KraktFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidProjectFee.selector));
        config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        address token = _launch(creator, "NOM", config);
        assertEq(d.marketCore.market(token).module, address(0));
    }

    /// @dev Krakt's fee is one setting on the hook. The value stored with a type is kept for its shape only.
    function test_aTypesProtocolFeeHasNoEffectOnTheMarket() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 40, 0x0F, false, true));
        KraktFactory.LaunchConfig memory config = _cfg(100, _lanes(10_000, 0));
        config.typeId = OTHER_TYPE;
        address token = _launch(creator, "PF", config);
        assertEq(d.marketCore.market(token).protocolFeeBps, 100);
        assertEq(d.marketCore.market(token).typeId, OTHER_TYPE);
        _setType(OTHER_TYPE, _type(address(d.marketModule), 90, 0x0F, false, true));
        assertEq(d.marketCore.market(token).protocolFeeBps, 100);
    }

    // ---------------------------------------------------------------- type state

    function test_unknownAndDisabledTypesAreRefused() public {
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = keccak256("NOT A TYPE");
        _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        // Krakt registers only the unified type.
        config.typeId = keccak256("OMNICHAIN");
        _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
    }

    function test_aDisabledTypeIsRefusedUntilItIsEnabledAgain() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, false, false));
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, false, true));
        _launch(creator, "ENA", config);
    }

    function test_anOwnerOnlyTypeLaunchesForTheOwnerAndNobodyElse() public {
        _setType(OTHER_TYPE, _type(address(d.marketModule), 100, 0x0F, true, true));
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.typeId = OTHER_TYPE;
        _launchExpecting(creator, config, abi.encodeWithSelector(KraktFactory.OwnerOnly.selector));
        address token = _launch(owner, "OWN", config);
        assertEq(d.marketCore.market(token).creator, owner);
        // In Krakt only the router may launch for someone else, so not even the owner can use `launchFor`.
        vm.prank(owner);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launchFor(creator, _token("OWF"), config);
    }

    function test_setTokenTypeRefusesInvalidDefinitions() public {
        vm.startPrank(owner);
        KraktRegistry.TokenType memory good = _type(address(d.marketModule), 100, 0x0F, false, true);
        bytes memory invalid = abi.encodeWithSelector(KraktRegistry.InvalidValue.selector);

        vm.expectRevert(invalid);
        d.registry.setTokenType(bytes32(0), good);

        KraktRegistry.TokenType memory t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.protocolFeeBps = 101;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.projectFeeMask = 0;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.projectFeeMask = 0x10;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.tokenKind = 5;
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.tokenDeployer = makeAddr("no code");
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.moduleImplementation = makeAddr("no code");
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        // A module implementation that cannot receive the native coin would never be paid its fees.
        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.moduleImplementation = address(d.registry);
        vm.expectRevert(invalid);
        d.registry.setTokenType(OTHER_TYPE, t);

        // The limits themselves are accepted.
        t = _type(address(d.marketModule), 100, 0x0F, false, true);
        t.protocolFeeBps = 100;
        t.projectFeeMask = 0x0F;
        t.tokenKind = d.registry.TOKEN_UNIFIED();
        d.registry.setTokenType(OTHER_TYPE, t);
        vm.stopPrank();
    }

    function test_setTokenTypeEmitsTheTypeEvent() public {
        KraktRegistry.TokenType memory t = _type(address(d.marketModule), 70, 0x03, true, true);
        vm.expectEmit(true, false, false, true, address(d.registry));
        emit KraktRegistry.TokenTypeSet(
            OTHER_TYPE, address(d.marketModule), 70, 0x03, d.registry.TOKEN_UNIFIED(), true, true, address(d.marketTokens)
        );
        _setType(OTHER_TYPE, t);
    }

    // ---------------------------------------------------------------- quotes

    function test_listedAndOpenQuotesAreAllowedAndTheNativeCoinOnlyWhenListed() public {
        assertTrue(d.registry.quoteAllowed(address(quote18)), "open quotes allow any contract");
        vm.startPrank(owner);
        d.registry.setOpenQuotes(false);
        assertFalse(d.registry.quoteAllowed(address(quote18)));
        d.registry.setListedQuote(address(quote18), true);
        assertTrue(d.registry.quoteAllowed(address(quote18)));
        d.registry.setListedQuote(address(0), false);
        assertFalse(d.registry.quoteAllowed(address(0)));
        d.registry.setOpenQuotes(true);
        assertFalse(d.registry.quoteAllowed(address(0)), "the native coin is never an open quote");
        vm.stopPrank();
    }

    function test_launchWithAQuoteTheRegistryDoesNotAllowIsRefused() public {
        vm.prank(owner);
        d.registry.setOpenQuotes(false);
        _launchExpecting(
            creator, _cfgFor(address(quote18), 5_000 ether, 0, ""), abi.encodeWithSelector(KraktFactory.QuoteNotAllowed.selector)
        );
        vm.prank(owner);
        d.registry.setListedQuote(address(quote18), true);
        _launch(creator, "LST", _cfgFor(address(quote18), 5_000 ether, 0, ""));
    }

    function test_aDeniedQuoteIsRefusedWhetherListedOrOpen() public {
        vm.startPrank(owner);
        d.registry.setListedQuote(address(quote18), true);
        d.registry.setDeniedQuote(address(quote18), true);
        d.registry.setDeniedQuote(address(0), true);
        vm.stopPrank();
        assertFalse(d.registry.quoteAllowed(address(quote18)));
        assertFalse(d.registry.quoteAllowed(address(0)));
        _launchExpecting(
            creator, _cfgFor(address(quote18), 5_000 ether, 0, ""), abi.encodeWithSelector(KraktFactory.QuoteNotAllowed.selector)
        );
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(KraktFactory.QuoteNotAllowed.selector));
        vm.prank(owner);
        d.registry.setDeniedQuote(address(quote18), false);
        _launch(creator, "UND", _cfgFor(address(quote18), 5_000 ether, 0, ""));
    }

    function test_anAddressWithoutCodeIsNeverAnOpenQuoteAndCannotBeListed() public {
        address eoa = makeAddr("not a token");
        assertFalse(d.registry.quoteAllowed(eoa));
        _launchExpecting(creator, _cfgFor(eoa, 5_000 ether, 0, ""), abi.encodeWithSelector(KraktFactory.QuoteNotAllowed.selector));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(KraktRegistry.InvalidValue.selector));
        d.registry.setListedQuote(eoa, true);
        // Unlisting and listing the native coin need no code.
        vm.startPrank(owner);
        d.registry.setListedQuote(eoa, false);
        d.registry.setListedQuote(address(0), true);
        vm.stopPrank();
    }

    function test_aLiveMarketKeepsTradingWhenItsQuoteIsDeniedLater() public {
        address token = _launch(creator, "LIV", _cfgFor(address(quote18), 5_000 ether, 0, ""));
        _pastLaunchLimits();
        vm.prank(owner);
        d.registry.setDeniedQuote(address(quote18), true);
        assertGt(_buy(token, alice, 10 ether), 0);
    }

    // ---------------------------------------------------------------- adapters

    function test_adapterIdsPointAtAdaptersAndRemovingOneStopsNewLaunches() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(KraktRegistry.InvalidValue.selector));
        d.registry.setAdapter(bytes32(0), address(d.adapter));
        d.registry.setAdapter(ADAPTER_ID, address(0));
        vm.stopPrank();
        assertEq(d.registry.adapters(ADAPTER_ID), address(0));
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        vm.prank(owner);
        d.registry.setAdapter(ADAPTER_ID, address(d.adapter));
        _launch(creator, "ADP", _cfg(0, ""));
    }

    // ---------------------------------------------------------------- owner only

    function test_everyRegistrySetterIsOwnerOnly() public {
        KraktRegistry r = d.registry;
        KraktRegistry.TokenType memory t = _type(address(d.marketModule), 100, 0x0F, false, true);
        address[2] memory callers = [alice, creator];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setTokenType(OTHER_TYPE, t);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setAdapter(ADAPTER_ID, address(d.adapter));
            vm.expectRevert(_unauthorized(callers[i]));
            r.setListedQuote(address(quote18), true);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setDeniedQuote(address(quote18), true);
            vm.expectRevert(_unauthorized(callers[i]));
            r.setOpenQuotes(false);
            vm.stopPrank();
        }
        assertTrue(r.openQuotes());
    }

    function test_factorySettersAreOwnerOnlyAndPauseStopsLaunchesOnly() public {
        KraktFactory f = d.factory;
        vm.startPrank(alice);
        vm.expectRevert(_unauthorized(alice));
        f.setLaunchesPaused(true);
        vm.expectRevert(_unauthorized(alice));
        f.setSocialLaunchEnabled(true);
        vm.expectRevert(_unauthorized(alice));
        f.setHolderPayoutMinimumUsd(1);
        vm.stopPrank();

        address live = _launchPlain("LIV");
        vm.prank(owner);
        f.setLaunchesPaused(true);
        _launchExpecting(creator, _cfg(0, ""), abi.encodeWithSelector(KraktFactory.LaunchesPaused.selector));
        assertGt(_buy(live, alice, 1 ether), 0, "trading on a live market is never paused");
        vm.prank(owner);
        f.setLaunchesPaused(false);
        _launch(creator, "RES", _cfg(0, ""));
    }

    function test_factoryConfigureWorksOnceOnly() public {
        KraktFactory f = d.factory;
        (address mc, address reg, address cur, address pm) = _wiring();
        assertEq(mc, address(d.marketCore));
        assertEq(reg, address(d.registry));
        assertEq(cur, address(d.curves));
        assertEq(pm, address(manager));
        assertEq(f.launchRouter(), address(d.router));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(KraktFactory.AlreadyConfigured.selector));
        f.configure(_wire(), address(d.router));
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        f.configure(_wire(), address(d.router));
    }

    function _wire() internal view returns (KraktFactory.Wiring memory) {
        return KraktFactory.Wiring(d.marketCore, d.registry, d.curves, address(manager));
    }

    function test_factoryConfigureRefusesIncompleteWiring() public {
        KraktFactory fresh = new KraktFactory(owner);
        vm.startPrank(owner);
        // The core does not list this factory as a registrar.
        vm.expectRevert(abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        fresh.configure(_wire(), address(d.router));
        d.marketCore.setRegistrar(address(fresh), true);
        vm.expectRevert(abi.encodeWithSelector(KraktFactory.InvalidLaunch.selector));
        fresh.configure(_wire(), address(0));
        fresh.configure(_wire(), address(d.router));
        vm.stopPrank();
    }

    function _wiring() internal view returns (address, address, address, address) {
        (bool ok, bytes memory data) = address(d.factory).staticcall(abi.encodeWithSignature("wiring()"));
        require(ok, "wiring() reverted");
        return abi.decode(data, (address, address, address, address));
    }

    function test_theAdapterIsBoundToTheFactoryOnce() public view {
        assertEq(address(d.adapter.marketCore()), address(d.marketCore));
        KraktLiquidity a = d.adapter;
        assertEq(address(a.poolManager()), address(manager));
        assertEq(a.hook(), address(d.hook));
        assertEq(a.tickSpacing(), 60);
    }
}
