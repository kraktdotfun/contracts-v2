// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardTradeFixture} from "../fees/FeeVaultBase.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktRegistry} from "../../../src/core/KraktRegistry.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev A registrar that tries to rewrite a market that is already live.
contract RogueRegistrar {
    function overwritePool(KraktHook hook, address token, bytes32 marketId) external {
        hook.configurePool(token, marketId, address(0), 0, 0, 1);
    }

    function overwriteMarket(KraktMarket core, Types.Market calldata record) external {
        core.register(record);
    }
}

/// @dev What a malicious or compromised owner can and cannot do to markets that already exist.
contract OwnerPowersTest is AttackBase, RewardTradeFixture {
    /// @dev Platform fee credited to the treasury plus all creator fee recorded for `token`, whether it still waits in the ledger or a
    ///      fee job inside a trade has already paid it on to the module.
    function _recorded(address token) internal returns (uint256 platform, uint256 project) {
        platform = d.ledger.nativeOwed(treasury) + treasury.balance;
        project = _creatorFeeRecorded(token);
    }

    function test_ownerCannotRemoveTheLockedLiquidity() public {
        address token = _launchLanes("OWN1", 5_000, 5_000);
        KraktLiquidity.MarketLiquidity memory liquidity = d.adapter.marketLiquidity(token);
        bytes32 launchSalt = d.adapter.positionSalt(token);
        PoolKey memory key = d.adapter.poolKey(token);
        PoolModifyLiquidityTest helper = new PoolModifyLiquidityTest(manager);
        // A position belongs to the account that opened it, here the adapter, which has no way to remove it. The owner, going
        // through any helper, addresses a different (empty) position and removing from it fails.
        vm.prank(owner);
        vm.expectRevert();
        helper.modifyLiquidity(
            key,
            ModifyLiquidityParams(liquidity.launch.lower, liquidity.launch.upper, -int256(uint256(liquidity.launch.liquidity)), launchSalt),
            ""
        );
        // The owner has no other lever on the adapter either.
        vm.startPrank(owner);
        vm.expectRevert(KraktLiquidity.Unauthorized.selector);
        d.adapter.createMarket(token, address(0), 1 ether);
        vm.stopPrank();
        // The launch position holds the whole supply; rounding leaves a few base units (under 1e4) with the adapter.
        assertApproxEqAbs(ERC20(token).balanceOf(address(manager)), 1_000_000_000 ether, 1e4, "the supply is still in the pool manager");
    }

    /// @dev The one lever of the owner on a live market is Krakt's own fee, from 0% to 1%. The creator's fee is out of reach.
    function test_ownerCannotRaiseKraktsFeeAboveOnePercentOrTouchTheCreatorFee() public {
        address token = _launchLanes("OWN3", 5_000, 5_000);
        vm.startPrank(owner);
        vm.expectRevert(KraktHook.InvalidConfig.selector);
        d.hook.setPlatformFeeBps(101);
        d.hook.setPlatformFeeBps(0);
        vm.stopPrank();
        (uint256 platformBefore, uint256 projectBefore) = _recorded(token);
        _swapBuy(token, alice, 1 ether);
        (uint256 platformAfter, uint256 projectAfter) = _recorded(token);
        assertEq(platformAfter, platformBefore);
        assertEq(projectAfter - projectBefore, 0.02 ether);
    }

    function test_ownerCannotChangeALiveMarketsCreatorFeeOrLanes() public {
        address token = _launchLanes("OWN2", 5_000, 5_000);
        (uint256 platformBefore, uint256 projectBefore) = _recorded(token);
        // The fee value stored with a token type has no effect on any market.
        (address moduleImplementation,, uint8 mask, uint8 kind, bool ownerOnly, bool enabled, address deployer) =
            d.registry.tokenTypes(TypeIds.UNIFIED);
        vm.prank(owner);
        d.registry
            .setTokenType(TypeIds.UNIFIED, KraktRegistry.TokenType(moduleImplementation, 0, mask, kind, ownerOnly, enabled, deployer));
        _swapBuy(token, alice, 1 ether);
        (uint256 platformAfter, uint256 projectAfter) = _recorded(token);
        // 1% for Krakt and 2% for the creator on 1 ether.
        assertEq(platformAfter - platformBefore, 0.01 ether, "the live market still pays Krakt's one fee");
        assertEq(projectAfter - projectBefore, 0.02 ether);
        // The pool's configuration cannot be written again, even by an owner who makes themselves a registrar.
        // A registrar must be a contract, so the owner appoints one that tries to write over the live market.
        RogueRegistrar rogue = new RogueRegistrar();
        vm.prank(owner);
        d.marketCore.setRegistrar(address(rogue), true);
        bytes32 marketId = d.hook.marketIdByToken(token);
        vm.expectRevert(KraktHook.InvalidPool.selector);
        rogue.overwritePool(d.hook, token, marketId);
        Types.Market memory record = d.marketCore.market(token);
        vm.expectRevert(KraktMarket.AlreadyRegistered.selector);
        rogue.overwriteMarket(d.marketCore, record);
        assertEq(d.marketCore.market(token).protocolFeeBps, 100);
        assertEq(d.marketCore.market(token).projectFeeBps, 200);
    }

    function test_ownerCannotReconfigureTheHookOrMintTokens() public {
        address token = _launchLanes("OWN3", 5_000, 5_000);
        vm.startPrank(owner);
        vm.expectRevert(KraktHook.InvalidConfig.selector);
        d.hook.configure(d.ledger, address(d.adapter));
        vm.stopPrank();
        // There is no mint: the supply only ever falls, and the owner holds no market tokens.
        assertEq(ERC20(token).totalSupply(), 1_000_000_000 ether);
        assertEq(ERC20(token).balanceOf(owner), 0);
        (bool ok,) = token.call(abi.encodeWithSignature("mint(address,uint256)", owner, 1 ether));
        assertFalse(ok, "the token has no mint function");
        assertEq(ERC20(token).totalSupply(), 1_000_000_000 ether);
    }

    function test_pausingLaunchesNeverPausesTradingOrPayouts() public {
        address token = _launchLanes("OWN4", 5_000, 5_000);
        vm.prank(owner);
        d.factory.setLaunchesPaused(true);
        vm.prank(alice);
        vm.expectRevert(KraktFactory.LaunchesPaused.selector);
        d.factory.launch(_token("NEW"), _cfg(0, ""));
        uint256 got = _buy(token, alice, 1 ether);
        _next();
        assertGt(_sell(token, alice, got / 2), 0);
        _trade(token, 4, 0.5 ether);
        d.hook.poke(token);
        _assertModuleCovers(token);
    }

    function test_newTreasuryOnlyReceivesFeesFromThenOnAndNeverTheCreatorShare() public {
        address token = _launchLanes("OWN5", 5_000, 5_000);
        _swapBuy(token, alice, 1 ether);
        uint256 oldTreasuryOwed = d.ledger.nativeOwed(treasury);
        assertEq(oldTreasuryOwed, 0.01 ether);
        address thief = makeAddr("new treasury");
        vm.prank(owner);
        d.ledger.setTreasury(thief);
        _next();
        _swapBuy(token, alice, 1 ether);
        assertEq(d.ledger.nativeOwed(treasury), oldTreasuryOwed, "what the old treasury was owed stays with it");
        assertEq(d.ledger.nativeOwed(thief), 0.01 ether, "only the platform fee follows the new treasury");
    }

    function test_ownerChangesThePayoutMinimumForLaterLaunchesOnly() public {
        address live = _launchLanes("OWN7", 5_000, 5_000);
        uint256 minimumBefore = _module(live).minPayout();
        assertGt(minimumBefore, 1);
        assertEq(d.factory.holderPayoutMinimumUsd(), Types.PAYOUT_MINIMUM_USD, "$5 from the start");
        // Only the owner may change it.
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.factory.setHolderPayoutMinimumUsd(1 ether);
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(2 * Types.PAYOUT_MINIMUM_USD);
        // The live market keeps the amount fixed at its launch; a market launched now gets twice the amount in the same quote.
        assertEq(_module(live).minPayout(), minimumBefore, "a live market's minimum is fixed at launch");
        address later = _launchLanes("OWN8", 5_000, 5_000);
        assertApproxEqAbs(_module(later).minPayout(), 2 * minimumBefore, minimumBefore / 100, "a later launch uses the new minimum");
        // Even an absurd value cannot make a minimum of zero (which would keep jobs running for nothing).
        vm.prank(owner);
        d.factory.setHolderPayoutMinimumUsd(0);
        address zero = _launchLanes("OWN9", 5_000, 5_000);
        assertEq(_module(zero).minPayout(), 1, "a zero setting becomes the smallest minimum, never zero");
        assertEq(_module(live).minPayout(), minimumBefore);
    }

    function test_ownerHasNoLeverOverALiveMarketsPayouts() public {
        address token = _launchLanes("OWN10", 10_000, 0);
        KraktRewards module = _module(token);
        // The owner tries every setting it has: an enormous payout minimum, a new treasury, no referral share.
        vm.startPrank(owner);
        d.factory.setHolderPayoutMinimumUsd(1_000_000 ether);
        d.ledger.setTreasury(makeAddr("another treasury"));
        d.ledger.routeAllToTreasury();
        vm.stopPrank();
        // The Creator Wallet is still paid automatically at the minimum the market launched with.
        _trade(token, 8, 0.5 ether);
        for (uint256 i; i < 6; ++i) {
            d.hook.poke(token);
            _next();
        }
        assertGt(creatorWallet.balance, 0, "the wallet was paid automatically, whatever the owner set afterwards");
        // The owner cannot reach into the module or the hook's payment paths either.
        vm.startPrank(owner);
        vm.expectRevert(KraktRewards.Unauthorized.selector);
        module.autoPay(address(quote18), owner, 1);
        vm.expectRevert(KraktRewards.NotHook.selector);
        module.work();
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.redeem(address(0), 1, owner);
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.payModule(token, address(0), owner, 0);
        vm.stopPrank();
        _assertModuleCovers(token);
    }

    function test_ownerCannotReduceWhatIsAlreadyOwed() public {
        address token = _launchLanes("OWN11", 5_000, 5_000);
        address beneficiary = makeAddr("beneficiary");
        _enableRewards(d, beneficiary);
        _rewardTrade(d, token, alice, 1 ether, true);
        _next();
        _trade(token, 2, 0.5 ether);
        uint256 owedBeneficiary = d.ledger.nativeOwed(beneficiary);
        uint256 owedTreasury = d.ledger.nativeOwed(treasury);
        assertGt(owedBeneficiary, 0);
        assertGt(owedTreasury, 0);
        vm.startPrank(owner);
        d.ledger.routeAllToTreasury();
        d.ledger.setTreasury(makeAddr("another treasury"));
        vm.stopPrank();
        assertEq(d.ledger.nativeOwed(beneficiary), owedBeneficiary, "what a beneficiary earned stays theirs");
        assertEq(d.ledger.nativeOwed(treasury), owedTreasury, "so does what the old treasury was owed");
        vm.prank(beneficiary);
        assertEq(d.ledger.claimQuote(address(0), beneficiary), owedBeneficiary);
        vm.prank(treasury);
        assertEq(d.ledger.claimQuote(address(0), treasury), owedTreasury);
    }

    function test_ownerCannotTakeOverTheManagerRoleOrTheLanes() public {
        address token = _launchLanes("OWN6", 5_000, 5_000);
        KraktRewards module = _module(token);
        _skip(25 hours);
        vm.startPrank(owner);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setManager(owner);
        address[] memory r = new address[](1);
        uint16[] memory s = new uint16[](1);
        (r[0], s[0]) = (owner, 10_000);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setRecipients(r, s);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.giveCreatorShareToHolders();
        vm.expectRevert(KraktRewards.Unauthorized.selector);
        module.setVerifier(owner);
        vm.stopPrank();
        assertEq(module.manager(), creator);
        // The verifier can be changed only on the implementation, never on a market's own clone.
        vm.prank(owner);
        vm.expectRevert(KraktRewards.Unauthorized.selector);
        module.setVerifier(owner);
    }
}
