// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FeeImplementation} from "../../../src/fees/FeeImplementation.sol";
import {KraktBurner} from "../../../src/fees/KraktBurner.sol";
import {KraktFeeConverter} from "../../../src/fees/KraktFeeConverter.sol";
import {KraktFeeProxy} from "../../../src/fees/KraktFeeProxy.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktSwapQuoter} from "../../../src/lens/KraktSwapQuoter.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {FeeVaultBase, RewardTradeFixture} from "./FeeVaultBase.sol";

/// @dev Use the deploy script's fixed vault and converter and burner proxies. Constructor arguments that
/// only set storage on the fresh logic deliberately differ from the live proxy's settings.
contract FeeUpgradesTest is FeeVaultBase, RewardTradeFixture {
    function _proxy(address target) private pure returns (KraktFeeProxy) {
        return KraktFeeProxy(payable(target));
    }

    function _checkProxy(address target) private {
        KraktFeeProxy proxy = _proxy(target);
        address logic = proxy.feeImplementation();
        assertTrue(logic != target && logic.code.length != 0);
        assertEq(address(proxy.upgradeGovernor()), address(d.factory));
        assertNotEq(proxy.requiredBinding(), bytes32(0));
        assertEq(proxy.requiredBinding(), FeeImplementation(logic).feeBinding());
        vm.expectRevert(FeeImplementation.InvalidFeeContext.selector);
        FeeImplementation(target).feeBinding();
        vm.startPrank(owner);
        vm.expectRevert(FeeImplementation.InvalidFeeContext.selector);
        FeeImplementation(target).initializeFeeProxy(alice, bob);
        vm.expectRevert(FeeImplementation.InvalidFeeContext.selector);
        FeeImplementation(logic).initializeFeeProxy(alice, bob);
        vm.stopPrank();
    }

    function _upgrade(address target, address next) private {
        KraktFeeProxy proxy = _proxy(target);
        address previous = proxy.feeImplementation();
        vm.prank(d.converter.operator());
        vm.expectRevert(KraktFeeProxy.UnauthorizedUpgrade.selector);
        proxy.upgradeFeeImplementation(next, next.codehash);
        assertEq(proxy.feeImplementation(), previous);
        vm.prank(owner);
        proxy.upgradeFeeImplementation(next, next.codehash);
        assertEq(proxy.feeImplementation(), next);
        _checkProxy(target);
    }

    function _shares(uint16 treasuryBps, uint16 referralBps, uint16 creatorBps, uint16 buybackBps) private view {
        (uint16 t, uint16 r, uint16 c, uint16 b) = d.ledger.shares();
        assertEq(abi.encode(t, r, c, b), abi.encode(treasuryBps, referralBps, creatorBps, buybackBps));
    }

    function _checkWiring() private view {
        assertEq(d.ledger.owner(), owner);
        assertEq(d.ledger.hook(), address(d.hook));
        assertEq(address(d.hook.feeLedger()), address(d.ledger));
        assertEq(address(d.swap.feeVault()), address(d.ledger));
        assertEq(d.ledger.launchRouter(), address(d.router));
        assertEq(d.ledger.swapRouter(), address(d.swap));
        assertEq(d.ledger.buybackWallet(), address(d.burner));
        assertEq(address(d.ledger.converter()), address(d.converter));
        assertEq(address(d.converter.vault()), address(d.ledger));
        assertEq(address(d.converter.quoter()), address(d.swapQuoter));
        assertEq(address(d.burner.vault()), address(d.ledger));
    }

    function test_fixedVaultRejectsInitializationAndUpgradesEvenByOwner() public {
        address vault = address(d.ledger);
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        bytes32 originalCodeHash = vault.codehash;
        address replacement = address(new KraktFeeVault(owner, address(d.hook), d.referrals, treasury));
        assertEq(vm.load(vault, slot), bytes32(0));
        vm.startPrank(owner);
        vm.expectRevert();
        _proxy(vault).feeImplementation();
        vm.expectRevert();
        FeeImplementation(vault).feeBinding();
        vm.expectRevert();
        FeeImplementation(vault).initializeFeeProxy(alice, bob);
        vm.expectRevert();
        _proxy(vault).upgradeFeeImplementation(replacement, replacement.codehash);
        vm.stopPrank();
        assertEq(vm.load(vault, slot), bytes32(0));
        assertEq(vault.codehash, originalCodeHash);
        assertEq(d.ledger.treasury(), treasury);
        _checkWiring();
    }

    function test_deploymentKeepsEconomicDefaultsAndProxiesCannotBeReinitialized() public {
        _checkProxy(address(d.converter));
        _checkProxy(address(d.burner));
        _checkWiring();
        assertEq(d.ledger.treasury(), treasury);
        _shares(5_000, 1_000, 1_000, 3_000);
        assertEq(d.converter.operator(), makeAddr("conversion operator"));
        (uint32 interval, uint32 target, uint32 base, uint16 depth) = d.converter.salePace();
        assertEq(abi.encode(interval, target, base, depth), abi.encode(30, 300, 20, 2_000));
        (uint16 impact, uint16 move) = d.converter.saleGuard();
        assertEq(abi.encode(impact, move), abi.encode(100, 500));
        (uint16 deviation, uint16 market, uint16 krakt) = d.converter.priceRange();
        assertEq(abi.encode(deviation, market, krakt), abi.encode(500, 300, 700));
        (uint16 reserve, uint16 slippage) = d.converter.saleStep();
        assertEq(abi.encode(reserve, slippage), abi.encode(20, 200));
        (uint32 pace, uint32 maxStep) = d.converter.ratePace();
        assertEq(abi.encode(pace, maxStep), abi.encode(42, 50_000));
        assertEq(d.burner.maxIn(), uint128(type(int128).max));
        assertEq(d.burner.baseUsd(), 20);
        assertEq(d.burner.backlogBps(), 1_000);
        assertEq(d.burner.maxImpactBps(), 200);
        assertEq(d.burner.interval(), 30);
        assertEq(d.burner.maxInterval(), 30);
        assertEq(d.burner.nextBuyAt(), d.burner.steppedAt() + 30);
    }

    function test_invalidInitializationInputsRevertDuringConstruction() public {
        address converter = _proxy(address(d.converter)).feeImplementation();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new KraktFeeVault(address(0), address(d.hook), d.referrals, treasury);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        new KraktFeeVault(owner, address(d.hook), d.referrals, address(0));
        vm.expectRevert(KraktFeeConverter.InvalidValue.selector);
        new KraktFeeProxy(converter, address(d.factory), treasury, address(0));
    }

    function test_helperUpgradesKeepSignedRewardsNativeBackingAndPendingTokenBatchesInFixedVault() public {
        address token = _launchPlain("UPGRADE");
        _enableRewards(d, bob);
        _rewardTrade(d, token, alice, 1 ether, true);
        uint256 earned = d.ledger.nativeOwed(bob);
        assertGt(earned, 0);
        vm.prank(owner);
        d.ledger.setShares(4_000, 1_500, 500, 4_000);
        d.ledger.depositFee{value: 1 ether}(ETH, 1 ether);
        quote6.approve(address(d.ledger), 100e6);
        d.ledger.depositFee(usd, 100e6);
        uint256 previousDue = d.ledger.nativeOwed(treasury);
        vm.prank(owner);
        d.ledger.setTreasury(carol);
        uint256 version = d.ledger.version();
        KraktFeeVault.Attribution memory a = KraktFeeVault.Attribution(bob, creator, ETH, 2, block.timestamp + 1 hours);
        bytes32 digest = d.ledger.attributionDigest(address(d.router), alice, bytes32(0), a);

        _upgrade(address(d.converter), address(new KraktFeeConverter(d.swapQuoter, alice)));
        _upgrade(address(d.burner), address(new KraktBurner(d.ledger, d.burner.krakt(), d.burner.v1Market())));

        _checkWiring();
        assertEq(d.ledger.treasury(), carol);
        _shares(4_000, 1_500, 500, 4_000);
        assertEq(d.ledger.version(), version);
        assertEq(d.ledger.attributionSigner(), makeAddr("attribution signer"));
        assertTrue(d.ledger.usedAttribution(alice, 1));
        assertEq(d.ledger.attributionDigest(address(d.router), alice, bytes32(0), a), digest);
        assertEq(quote6.balanceOf(address(d.ledger)), 100e6);
        assertEq(d.ledger.directReserves(usd), 100e6);
        assertEq(d.ledger.pendingSale(usd), 100e6);
        assertEq(d.ledger.batchUnits(usd, 0, treasury), 60e6);
        assertEq(d.ledger.batchUnits(usd, 0, address(d.burner)), 40e6);
        assertEq(address(d.ledger).balance, 1 ether);
        assertEq(d.ledger.nativeOwed(carol), 0);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(ETH, treasury), previousDue);
        uint256 before = bob.balance;
        vm.prank(bob);
        assertEq(d.ledger.claimQuote(ETH, bob), earned);
        assertEq(bob.balance - before, earned);
        assertEq(d.ledger.nativeOwed(bob), 0);
        assertEq(d.ledger.payBuyback(ETH), 0.4 ether);
        assertEq(address(d.ledger).balance, 0);
    }

    function test_converterUpgradeKeepsOperatorPolicyAndRunningSaleClock() public {
        vm.startPrank(owner);
        d.converter.setOperator(bob);
        d.converter.setSalePace(45, 600, 35, 1_500);
        d.converter.setSaleGuard(70, 450);
        d.converter.setLimits(usd, 1e6, 120, 100, 1, type(uint160).max);
        vm.stopPrank();
        quote6.approve(address(d.ledger), 1e6);
        d.ledger.depositFee(usd, 1e6);
        KraktSwap.Path[] memory paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), usd, ETH, usdKey.fee, usdKey.tickSpacing, ETH);
        vm.prank(bob);
        assertEq(d.ledger.convertBatch(usd, 0, 1e6, 1, block.timestamp, paths), 0);
        (uint160 price, uint48 updated) = d.converter.feeReference(usd);
        assertGt(price, 0);
        vm.prank(owner);
        d.converter.setPaused(true);

        _upgrade(address(d.converter), address(new KraktFeeConverter(d.swapQuoter, alice)));

        _checkWiring();
        assertTrue(d.converter.paused());
        assertTrue(d.converter.manual(usd));
        assertEq(d.converter.operator(), bob);
        (uint32 interval, uint32 target, uint32 base, uint16 depth) = d.converter.salePace();
        assertEq(abi.encode(interval, target, base, depth), abi.encode(45, 600, 35, 1_500));
        (uint16 impact, uint16 move) = d.converter.saleGuard();
        assertEq(abi.encode(impact, move), abi.encode(70, 450));
        (uint160 newPrice, uint48 newUpdated) = d.converter.feeReference(usd);
        assertEq(newPrice, price);
        assertEq(newUpdated, updated);
        vm.prank(owner);
        d.converter.setPaused(false);
        vm.prank(bob);
        vm.expectRevert(KraktFeeConverter.TooSoon.selector);
        d.ledger.convertBatch(usd, 0, 1e6, 1, block.timestamp, paths);
        _skip(121);
        vm.prank(bob);
        assertGt(d.ledger.convertBatch(usd, 0, 1e6, 1, vm.getBlockTimestamp(), paths), 0);
    }

    function test_burnerUpgradeKeepsFundedBalancePolicyAndExistingSchedule() public {
        d.ledger.depositFee{value: 1 ether}(ETH, 1 ether);
        assertEq(d.ledger.payBuyback(ETH), 0.3 ether);
        uint48 scheduled = d.burner.nextBuyAt();
        vm.startPrank(owner);
        d.burner.setBuybackPolicy(0.1 ether, 40, 500, 30, 30);
        d.burner.setMaxImpact(125);
        d.burner.setPaused(true);
        vm.stopPrank();
        _upgrade(address(d.burner), address(new KraktBurner(d.ledger, d.burner.krakt(), d.burner.v1Market())));
        _checkWiring();
        assertEq(address(d.burner).balance, 0.3 ether);
        assertEq(d.burner.nextBuyAt(), scheduled);
        assertEq(d.burner.maxIn(), 0.1 ether);
        assertEq(d.burner.baseUsd(), 40);
        assertEq(d.burner.backlogBps(), 500);
        assertEq(d.burner.maxImpactBps(), 125);
        assertTrue(d.burner.paused());
    }

    function test_wrongRoleDependencyCodeHashAndRecursiveTargetsAreRejected() public {
        KraktFeeProxy proxy = _proxy(address(d.converter));
        address original = proxy.feeImplementation();
        address wrongRole = _proxy(address(d.burner)).feeImplementation();
        address wrongQuoter = address(new KraktFeeConverter(new KraktSwapQuoter(d.swap), alice));
        address valid = address(new KraktFeeConverter(d.swapQuoter, alice));
        vm.startPrank(owner);
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(valid, bytes32(0));
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(wrongRole, wrongRole.codehash);
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(wrongQuoter, wrongQuoter.codehash);
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(original, original.codehash);
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(address(proxy), address(proxy).codehash);
        vm.expectRevert(KraktFeeProxy.IncompatibleImplementation.selector);
        proxy.upgradeFeeImplementation(alice, alice.codehash);
        vm.expectRevert(FeeImplementation.InvalidFeeContext.selector);
        proxy.upgradeFeeImplementation(address(d.burner), address(d.burner).codehash);
        vm.stopPrank();
        assertEq(proxy.feeImplementation(), original);
    }

    function test_upgradeAuthorityFollowsAcceptedFactoryOwnershipImmediately() public {
        KraktFeeProxy proxy = _proxy(address(d.converter));
        address next = address(new KraktFeeConverter(d.swapQuoter, alice));
        vm.prank(owner);
        d.factory.transferOwnership(alice);
        vm.prank(alice);
        vm.expectRevert(KraktFeeProxy.UnauthorizedUpgrade.selector);
        proxy.upgradeFeeImplementation(next, next.codehash);
        vm.prank(alice);
        d.factory.acceptOwnership();
        vm.prank(owner);
        vm.expectRevert(KraktFeeProxy.UnauthorizedUpgrade.selector);
        proxy.upgradeFeeImplementation(next, next.codehash);
        vm.prank(alice);
        proxy.upgradeFeeImplementation(next, next.codehash);
        assertEq(proxy.feeImplementation(), next);
        assertEq(d.ledger.owner(), owner, "separate vault governance stays unchanged");
    }
}
