// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktDualNft} from "../../../src/nft/KraktDualNft.sol";
import {KraktDualProjectModule} from "../../../src/nft/KraktDualProjectModule.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {DualLaunchBase} from "./DualLaunch.t.sol";

contract DualSplitsTest is DualLaunchBase {
    function _project(address token) private view returns (KraktDualProjectModule) {
        return KraktDualProjectModule(payable(d.marketCore.market(token).module));
    }

    function _split(address recipient, uint16 holders) private pure returns (KraktProjectModule.Split memory s) {
        s.rewardBps = holders;
        s.wallets = new address[](1);
        s.walletShares = new uint16[](1);
        s.wallets[0] = recipient;
        s.walletShares[0] = 10_000;
    }

    function _announce(KraktDualProjectModule project, KraktProjectModule.Split memory split) private {
        vm.prank(creator);
        project.announceSplit(split);
        _skip(48 hours);
    }

    function _reserved(KraktDualProjectModule project, address account) private view returns (uint256) {
        return account.balance + project.payoutOwed(account);
    }

    function _incoming(KraktDualProjectModule project, uint256 amount) private {
        vm.prank(bob);
        (bool sent,) = address(project).call{value: amount}("");
        assertTrue(sent);
        vm.prank(address(d.ledger));
        project.onProjectFeeReceived(address(0), amount);
    }

    function test_creatorCanRedirectTheRemainderWithHolderProtectionAndDelay() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        KraktDualProjectModule project = _project(token);
        _buy(token, alice, 0.5 ether);
        KraktProjectModule.Split memory s = _split(carol, 4_000);
        s.walletShares[0] = 5_000;
        s.toolShares = [uint16(3_000), 2_000, 0];
        vm.prank(creator);
        project.announceSplit(s);
        _skip(48 hours - 1);
        vm.prank(creator);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        project.startSplit(s);
        _skip(1);
        vm.prank(creator);
        project.startSplit(s);
        assertTrue(RewardBase(token).rewardsOn());
        assertEq(project.recipientAt(0), address(tool));
        assertEq(project.payoutShare(address(tool)), 0);
        assertEq(project.recipientCount(), 4);
        assertEq(project.payoutShare(creatorWallet), 0);
        uint256 priorNfts = _reserved(project, address(tool));
        uint256 priorTeam = _reserved(project, carol);
        uint256 priorHolder = RewardBase(token).withdrawable(0, alice);
        _incoming(project, 10 ether);
        // Five to NFTs. Two to the sole holder. Three for the wallet, buyback and liquidity.
        assertEq(_reserved(project, address(tool)) - priorNfts, 5 ether);
        assertApproxEqAbs(RewardBase(token).withdrawable(0, alice) - priorHolder, 2 ether, 2);
        assertEq(_reserved(project, carol) - priorTeam, 1.5 ether);
        assertEq(project.payoutOwed(project.tools(0)), 0.9 ether);
        assertEq(project.payoutOwed(project.tools(1)), 0.6 ether);
        assertTrue(tool.fundingFixed());
        s.rewardBps = 3_999;
        _announce(project, s);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        project.startSplit(s);
    }

    function test_allDiscretionaryFeesCanGoToHoldersAndNftAutomaticPaymentsStillWork() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        KraktDualProjectModule project = _project(token);
        _buy(token, alice, 0.5 ether);
        _request(token, tool, alice);
        entropy.deliver(entropy.last(), keccak256("fixed"));
        vm.prank(alice);
        uint256 id = tool.activatePermanent(1);
        KraktProjectModule.Split memory s = _split(creatorWallet, 10_000);
        _announce(project, s);
        vm.prank(creator);
        project.startSplit(s);
        uint256 before = address(tool).balance;
        uint256 team = _reserved(project, creatorWallet);
        for (uint256 i; i < 10; ++i) {
            _next();
            uint256 bought = _buy(token, bob, 1 ether);
            _next();
            _sell(token, bob, bought);
        }
        assertGt(address(tool).balance, before);
        assertEq(_reserved(project, creatorWallet), team);
        _skip(8 days);
        assertGt(tool.claimable(id), 0);
        assertEq(project.nftFeeBps(), 150);
        assertTrue(tool.fundingFixed());
    }

    function test_fixedPayeeCannotBeAddedAgainThroughToolOrWallet() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        KraktDualProjectModule project = _project(token);
        KraktProjectModule.Split memory s = _split(address(tool), 0);
        _announce(project, s);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        project.startSplit(s);
        s.wallets[0] = carol;
        s.walletShares[0] = 9_000;
        s.toolShares[2] = 1_000;
        _announce(project, s);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        project.startSplit(s);
        assertEq(project.nftFeeBps(), 150);
        assertEq(project.recipientCount(), 2);
        assertEq(project.payoutShare(creatorWallet), 10_000);
    }

    function test_invalidLaunchRatesOrDoubleAllocationRevertAtomically() public {
        KraktFactory.LaunchConfig memory c = _dualConfig(address(0), 0);
        vm.prank(creator);
        vm.expectRevert(KraktDualNft.InvalidSettings.selector);
        d.factory.launch(_token("ZERO"), c);
        c = _dualConfig(address(0), 301);
        vm.prank(creator);
        vm.expectRevert(KraktDualProjectModule.BelowNftRate.selector);
        d.factory.launch(_token("HIGH"), c);
        c = _dualConfig(address(0), 150);
        KraktProjectModule.ProjectConfig memory p = abi.decode(c.moduleConfig, (KraktProjectModule.ProjectConfig));
        p.shares[0] = 5_000;
        p.toolShares[2] = 5_000;
        c.moduleConfig = abi.encode(p);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        d.factory.launch(_token("TWICE"), c);
    }

    function test_manySmallCreditsRoundOnceAcrossAnEntireFeeInterval() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 127);
        KraktDualProjectModule project = _project(token);
        uint256 sum;
        for (uint256 i = 1; i <= 32; ++i) {
            sum += i;
            _incoming(project, i);
            uint256 expected = (sum * 127 + 299) / 300;
            assertEq(_reserved(project, address(tool)), expected);
            assertEq(_reserved(project, creatorWallet), sum - expected);
        }
        vm.prank(creator);
        project.setFee(127);
        uint256 locked = _reserved(project, address(tool));
        _incoming(project, 19);
        assertEq(_reserved(project, address(tool)), locked + 19);
    }
}
