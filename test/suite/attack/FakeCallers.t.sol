// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktReferrals} from "../../../src/fees/KraktReferrals.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktLock} from "../../../src/market/KraktLock.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktLiquidity} from "../../../src/market/KraktLiquidity.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {KraktToken} from "../../../src/tokens/KraktToken.sol";
import {AttackBase} from "./AttackBase.sol";

/// @dev Every entry point that is meant for one caller only, called by someone else.
contract FakeCallersTest is AttackBase {
    address internal token;
    KraktRewards internal module;
    PoolKey internal key;

    function setUp() public override {
        super.setUp();
        token = _launchLanes("FAKE", 5_000, 5_000);
        module = _module(token);
        key = d.adapter.poolKey(token);
    }

    function test_routerAndHookUnlockCallbacksAreForThePoolManagerOnly() public {
        vm.startPrank(attacker);
        vm.expectRevert(KraktRouter.Unauthorized.selector);
        d.router.unlockCallback("");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        d.hook.unlockCallback("");
        vm.expectRevert(KraktLiquidity.Unauthorized.selector);
        d.adapter.unlockCallback("");
        vm.stopPrank();
    }

    function test_hookCallbacksRefuseEveryoneButThePoolManager() public {
        SwapParams memory params = SwapParams(true, -1 ether, 0);
        vm.startPrank(attacker);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).beforeInitialize(attacker, key, 1);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).beforeSwap(attacker, key, params, "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        IHooks(address(d.hook)).afterSwap(attacker, key, params, BalanceDelta.wrap(0), "");
        vm.stopPrank();
    }

    function test_hookInternalEntryPointsRefuseOutsiders() public {
        bytes32 marketId = d.hook.marketIdByToken(token);
        vm.startPrank(attacker);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.runJob(token, marketId);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.registerOfficialPool(token, address(0), key);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.configurePool(token, marketId, address(0), 0, 0, 1);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.setProjectFee(token, 0);
        vm.expectRevert(KraktMarket.NotModule.selector);
        d.marketCore.setProjectFee(token, 0);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.redeem(address(0), 1, attacker);
        address[] memory quotes = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        vm.expectRevert(KraktHook.Unauthorized.selector);
        d.hook.redeemManyUnlocking(quotes, amounts, attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.hook.setTrustedRouter(attacker, true);
        vm.stopPrank();
    }

    function test_ledgerRefusesEveryoneButTheHook() public {
        vm.startPrank(attacker);
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.record(token, address(0), attacker, attacker, 1 ether, 1 ether, 1);
        vm.expectRevert(KraktFeeVault.NotHook.selector);
        d.ledger.payModule(token, address(0), attacker, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.ledger.setTreasury(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.ledger.setShares(5_000, 5_000, 0, 0);
        vm.stopPrank();
    }

    function test_moduleEntryPointsRefuseOutsiders() public {
        vm.startPrank(attacker);
        vm.expectRevert(KraktRewards.NotHook.selector);
        module.work();
        vm.expectRevert(KraktRewards.AlreadyInitialized.selector);
        module.initialize("");
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.setManager(attacker);
        vm.expectRevert(KraktRewards.NotManager.selector);
        module.renounceManager();
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        module.claimCreator(type(uint64).max, new bytes(65));
        vm.expectRevert(KraktRewards.Unauthorized.selector);
        module.setVerifier(attacker);
        vm.stopPrank();
        // The implementation itself can never be set up as a market's module.
        vm.expectRevert(KraktRewards.AlreadyInitialized.selector);
        d.marketModule.initialize("");
    }

    function test_tokenInternalEntryPointsRefuseOutsiders() public {
        RewardBase t = RewardBase(token);
        vm.startPrank(attacker);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        KraktToken(token).initialize(attacker, 1 ether);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.distribute(0, 1 ether);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.recordPayout(0, attacker, 1);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.activateRewards();
        vm.expectRevert(RewardBase.NotFactory.selector);
        t.setModule(attacker);
        vm.stopPrank();
        // Not even the owner can use them.
        vm.prank(owner);
        vm.expectRevert(RewardBase.NotModule.selector);
        t.distribute(0, 1 ether);
    }

    function test_coreRegistriesRefuseOutsiders() public {
        Types.Market memory record = d.marketCore.market(token);
        vm.startPrank(attacker);
        vm.expectRevert(KraktMarket.NotModule.selector);
        d.marketCore.emitHoldersPaid(token, address(0), new address[](0), new uint256[](0));
        vm.expectRevert(KraktMarket.NotModule.selector);
        d.marketCore.emitManagerChanged(token, attacker, attacker);
        vm.expectRevert(KraktMarket.NotModule.selector);
        d.marketCore.emitPayoutPaid(token, attacker, attacker, 1);
        vm.expectRevert(KraktMarket.NotRegistrar.selector);
        d.marketCore.register(record);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.marketCore.setRegistrar(attacker, true);
        vm.expectRevert(KraktLiquidity.Unauthorized.selector);
        d.adapter.createMarket(token, address(0), 1 ether);
        vm.expectRevert(KraktLock.Unauthorized.selector);
        d.creatorLock.lock(token, attacker, 1, 1, 0);
        vm.expectRevert(KraktLock.Unauthorized.selector);
        d.creatorLock.emitClaimed(token, attacker, 1);
        assertFalse(d.referrals.tryBind(victim, attacker), "an outsider cannot bind for someone else");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        d.referrals.setAuthorizedBinder(attacker, true);
        vm.stopPrank();
    }

    function test_factorySetupIsOneTimeAndOwnerOnly() public {
        KraktFactory.Wiring memory empty;
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.configure(empty, attacker);
        vm.prank(owner);
        vm.expectRevert(KraktFactory.AlreadyConfigured.selector);
        d.factory.configure(empty, attacker);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.setSocialLaunchEnabled(true);
        vm.prank(attacker);
        vm.expectRevert(notOwner);
        d.factory.setLaunchesPaused(true);
    }
}
