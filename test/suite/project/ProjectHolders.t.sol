// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev The example of `docs/DEVELOPERS.md`: a developer's own contract as a payout wallet. Its share arrives inside
/// trades, and it does something with the money when the developer's app calls it.
contract GamePrizes {
    address public immutable game;

    constructor(address game_) {
        game = game_;
    }

    /// @dev Empty, so the automatic payment always has enough gas.
    receive() external payable {}

    function payWinner(address winner, uint256 amount) external {
        require(msg.sender == game, "not the game");
        (bool sent,) = winner.call{value: amount}("");
        require(sent, "not sent");
    }

    function payWinnerIn(ERC20 asset, address winner, uint256 amount) external {
        require(msg.sender == game, "not the game");
        asset.transfer(winner, amount);
    }
}

/// @dev Needs more gas to receive ETH than an automatic payment carries, so it collects its credit itself.
contract CountingWallet {
    uint256 public received;
    uint256 public payments;

    receive() external payable {
        received += msg.value;
        ++payments;
    }

    function collect(KraktRewards module) external {
        module.claimAll(address(this));
    }
}

/// @dev A Project's holder part, which a new split can raise, and payout wallets that are contracts.
contract ProjectHoldersTest is KraktBase {
    function _project(address quote, uint256 cap, address wallet, uint16 holders) internal returns (address token, KraktProjectModule module) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (wallet, 10_000);
        uint16[3] memory tools;
        KraktFactory.LaunchConfig memory config = _cfgFor(
            quote,
            cap,
            300,
            abi.encode(KraktProjectModule.ProjectConfig(10_000 - holders, holders, bytes32(0), wallets, shares, tools, ""))
        );
        config.typeId = TypeIds.PROJECT;
        token = _launch(creator, "HOLD", config);
        module = KraktProjectModule(payable(d.marketCore.market(token).module));
        _pastLaunchLimits();
    }

    /// @dev `holders` of the fees to holders and the rest to the creator's wallet.
    function _split(uint16 holders) internal view returns (KraktProjectModule.Split memory split) {
        split.rewardBps = holders;
        split.wallets = new address[](1);
        split.walletShares = new uint16[](1);
        (split.wallets[0], split.walletShares[0]) = (creatorWallet, 10_000);
    }

    function _announceAndWait(KraktProjectModule module, KraktProjectModule.Split memory split) internal {
        vm.prank(creator);
        module.announceSplit(split);
        _skip(48 hours);
    }

    function _owedToHolder(address token, address holder) internal view returns (uint256) {
        return RewardBase(token).rewardsOn() ? RewardBase(token).withdrawable(0, holder) : 0;
    }

    // ---------------------------------------------------------------- more to holders

    function test_holdersCanGetMoreAfterTwoDaysNotice() public {
        (address token, KraktProjectModule module) = _project(address(0), START_CAP, creatorWallet, 2_000);
        _buy(token, alice, 1 ether);
        KraktProjectModule.Split memory split = _split(6_000);
        vm.startPrank(creator);
        module.announceSplit(split);
        _skip(48 hours - 1);
        vm.expectRevert(KraktProjectModule.SplitNotReady.selector);
        module.startSplit(split);
        vm.stopPrank();
        (uint16 payout, uint16 reward,,) = module.laneConfig();
        assertEq(reward, 2_000, "nothing changes during the notice");

        _skip(1);
        vm.recordLogs();
        vm.prank(creator);
        module.startSplit(split);
        _checkEvent(token, address(module), 4_000, 6_000);
        bool on;
        uint8 target;
        (payout, reward, on, target) = module.laneConfig();
        assertEq(payout, 4_000);
        assertEq(reward, 6_000);
        assertTrue(on);
        assertEq(target, 0);

        // Alice is the only holder, so 60% of the fees of the next trade are Alice's and 40% the wallet's.
        uint256 holder = alice.balance + _owedToHolder(token, alice);
        uint256 team = creatorWallet.balance + module.payoutOwed(creatorWallet);
        vm.prank(bob);
        (bool sent,) = address(module).call{value: 10 ether}("");
        assertTrue(sent);
        vm.prank(address(d.ledger));
        module.onProjectFeeReceived(address(0), 0);
        assertApproxEqAbs(alice.balance + _owedToHolder(token, alice) - holder, 6 ether, 1e6);
        assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet) - team, 4 ether);
    }

    function _checkEvent(address token, address module, uint16 payout, uint16 reward) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != KraktMarket.CreatorTargetChanged.selector, "one event tells the whole change");
            if (logs[i].topics[0] != KraktMarket.MarketConfigured.selector) continue;
            ++seen;
            assertEq(logs[i].emitter, address(d.marketCore));
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            assertEq(address(uint160(uint256(logs[i].topics[2]))), module);
            (address manager_, uint16 p, uint16 r,, address[] memory wallets, uint16[] memory shares,,) =
                abi.decode(logs[i].data, (address, uint16, uint16, uint8, address[], uint16[], bytes32, uint64));
            assertEq(manager_, creator);
            assertEq(p, payout);
            assertEq(r, reward);
            assertEq(wallets[0], creatorWallet);
            assertEq(shares[0], 10_000);
        }
        assertEq(seen, 1);
    }

    function test_theHolderPartNeverShrinks() public {
        (, KraktProjectModule module) = _project(address(0), START_CAP, creatorWallet, 3_000);
        KraktProjectModule.Split memory split = _split(2_999);
        _announceAndWait(module, split);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        module.startSplit(split);

        split.rewardBps = 10_001;
        _announceAndWait(module, split);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        module.startSplit(split);

        // The same part is an ordinary change of wallets.
        split.rewardBps = 3_000;
        _announceAndWait(module, split);
        vm.prank(creator);
        module.startSplit(split);
        (uint16 payout, uint16 reward,,) = module.laneConfig();
        assertEq(payout, 7_000);
        assertEq(reward, 3_000);

        // And after a raise the larger part is the new floor.
        split.rewardBps = 5_000;
        _announceAndWait(module, split);
        vm.prank(creator);
        module.startSplit(split);
        split.rewardBps = 4_000;
        _announceAndWait(module, split);
        vm.prank(creator);
        vm.expectRevert(KraktRewards.InvalidModuleConfig.selector);
        module.startSplit(split);
    }

    /// @dev A coin launched with nothing for holders. Earlier fees stay with the wallet, and everyone who already holds
    /// the coin earns from the start on.
    function test_aCoinWithoutHolderRewardsCanStartThem() public {
        (address token, KraktProjectModule module) = _project(address(0), START_CAP, creatorWallet, 0);
        uint256 held = _buy(token, alice, 1 ether);
        assertFalse(RewardBase(token).rewardsOn());
        KraktProjectModule.Split memory split = _split(5_000);
        _announceAndWait(module, split);
        _buy(token, bob, 0.5 ether);
        uint256 team = creatorWallet.balance + module.payoutOwed(creatorWallet);
        uint256 waiting = d.ledger.projectOwed(token);
        vm.prank(creator);
        module.startSplit(split);
        assertTrue(RewardBase(token).rewardsOn());
        assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet) - team, waiting, "old fees follow the old split");
        assertEq(_owedToHolder(token, alice), 0);

        // Alice has not touched the coin since. Rewards count at once, and one public call lists Alice for automatic payments.
        address[] memory who = new address[](1);
        who[0] = alice;
        RewardBase(token).indexHolders(who);
        assertEq(ERC20(token).balanceOf(alice), held);
        uint256 before = alice.balance;
        for (uint256 i; i < 40; ++i) {
            uint256 got = _buy(token, carol, 1 ether);
            _skip(15);
            _sell(token, carol, got);
            _skip(15);
        }
        assertGt(alice.balance, before, "paid by trades alone");
    }

    function test_holdersCanGetEverything() public {
        (address token, KraktProjectModule module) = _project(address(0), START_CAP, creatorWallet, 0);
        _buy(token, alice, 1 ether);
        KraktProjectModule.Split memory split = _split(10_000);
        _announceAndWait(module, split);
        vm.prank(creator);
        module.startSplit(split);
        uint256 team = creatorWallet.balance + module.payoutOwed(creatorWallet);
        for (uint256 i; i < 10; ++i) {
            _buy(token, bob, 1 ether);
            _skip(15);
        }
        assertEq(creatorWallet.balance + module.payoutOwed(creatorWallet), team, "nothing more for the team");
        vm.prank(alice);
        assertGt(module.claimAll(alice), 0);
    }

    /// @dev Through any raises, trades and claims, the module can pay all it says it owes.
    function testFuzz_theModuleAlwaysCoversWhatItOwes(uint256 seed) public {
        uint16 holders = uint16(seed % 5_001);
        (address token, KraktProjectModule module) = _project(address(0), START_CAP, creatorWallet, holders);
        address[3] memory who = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) _buy(token, who[i], 0.5 ether + i * 0.3 ether);
        for (uint256 i; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address account = who[seed % 3];
            uint256 action = (seed >> 8) % 4;
            uint256 balance = ERC20(token).balanceOf(account);
            if (action == 0) {
                holders += uint16((seed >> 16) % (10_001 - holders));
                KraktProjectModule.Split memory split = _split(holders);
                _announceAndWait(module, split);
                vm.prank(creator);
                module.startSplit(split);
            } else if (action == 1 && balance != 0) {
                _sell(token, account, 1 + (seed >> 16) % balance);
            } else if (action == 2 && RewardBase(token).rewardsOn() && _owedToHolder(token, account) != 0) {
                vm.prank(account);
                module.claimAll(account);
            } else {
                _buy(token, account, 0.01 ether + (seed >> 16) % 2 ether);
            }
            _skip(1 + (seed >> 40) % 1 hours);
            uint256 owed = module.payoutOwed(creatorWallet);
            for (uint256 j; j < 3; ++j) owed += _owedToHolder(token, who[j]);
            assertLe(owed, address(module).balance);
        }
        for (uint256 j; j < 3; ++j) {
            if (_owedToHolder(token, who[j]) == 0) continue;
            vm.prank(who[j]);
            module.claimAll(who[j]);
        }
        if (module.payoutOwed(creatorWallet) != 0) module.payWallet(creatorWallet);
    }

    // ---------------------------------------------------------------- a developer's own contract

    function test_aDevelopersContractIsPaidByTradesAndActsOnTheMoney() public {
        GamePrizes prizes = new GamePrizes(address(this));
        (address token,) = _project(address(0), START_CAP, address(prizes), 0);
        for (uint256 i; i < 6; ++i) {
            _buy(token, alice, 1 ether);
            _skip(15);
        }
        uint256 pot = address(prizes).balance;
        assertGt(pot, 0, "nobody had to claim");
        uint256 before = bob.balance;
        prizes.payWinner(bob, pot / 2);
        assertEq(bob.balance - before, pot / 2);
        vm.prank(alice);
        vm.expectRevert("not the game");
        prizes.payWinner(alice, 1);
    }

    function test_aDevelopersContractIsPaidInTheTokenOfItsPair() public {
        GamePrizes prizes = new GamePrizes(address(this));
        (address token,) = _project(address(quote18), 2_800 ether, address(prizes), 0);
        for (uint256 i; i < 6; ++i) {
            _buy(token, alice, 1_000 ether);
            _skip(15);
        }
        uint256 pot = quote18.balanceOf(address(prizes));
        assertGt(pot, 0);
        uint256 before = quote18.balanceOf(bob);
        prizes.payWinnerIn(quote18, bob, pot);
        assertEq(quote18.balanceOf(bob) - before, pot);
    }

    /// @dev Its failed payments never stop a trade, and the money waits for it.
    function test_aContractThatNeedsMoreGasCollectsItself() public {
        CountingWallet wallet = new CountingWallet();
        (address token, KraktProjectModule module) = _project(address(0), START_CAP, address(wallet), 0);
        for (uint256 i; i < 6; ++i) {
            _buy(token, alice, 1 ether);
            _skip(15);
        }
        assertEq(address(wallet).balance, 0);
        uint256 owed = module.payoutOwed(address(wallet));
        assertGt(owed, 0, "kept for it");
        vm.expectRevert(KraktRewards.TransferFailed.selector);
        module.payWallet(address(wallet));
        wallet.collect(module);
        assertGe(wallet.received(), owed);
        assertEq(wallet.payments(), 1);
        assertEq(module.payoutOwed(address(wallet)), 0);
    }
}
