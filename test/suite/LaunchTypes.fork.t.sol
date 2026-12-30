// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {KraktFactory} from "../../src/core/KraktFactory.sol";
import {KraktMarket} from "../../src/core/KraktMarket.sol";
import {KraktHook} from "../../src/market/KraktHook.sol";
import {KraktLiquidity} from "../../src/market/KraktLiquidity.sol";
import {KraktFeeVault} from "../../src/fees/KraktFeeVault.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktAutoLiquidity} from "../../src/project/KraktAutoLiquidity.sol";
import {KraktProjectModule} from "../../src/project/KraktProjectModule.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev The launch types on a fork of Ink, against the real pool manager and next to the live Krakt contracts.
///      Skipped without `INK_RPC`.
contract LaunchTypesForkTest is KraktBase {
    address internal trader;

    function setUp() public override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
        trader = makeAddr("krakt ink fork trader");
        assertEq(trader.code.length, 0, "a plain account on Ink");
        vm.deal(trader, 1_000 ether);
    }

    function test_memecoinFeesAreChargedExactly() public {
        uint16[7] memory fees = [uint16(1), 10, 20, 30, 50, 75, 100];
        for (uint256 i; i < fees.length; ++i) {
            _chargesExactly(TypeIds.MEMECOIN, fees[i], address(0));
        }
    }

    function test_projectFeesAreChargedExactly() public {
        uint16[7] memory fees = [uint16(10), 30, 50, 120, 170, 250, 300];
        for (uint256 i; i < fees.length; ++i) {
            _chargesExactly(TypeIds.PROJECT, fees[i], address(0));
        }
    }

    function test_theSameRatesWorkAgainstUsdc() public {
        deal(INK_USDC, trader, 1_000_000e6);
        uint16[3] memory fees = [uint16(10), 50, 170];
        for (uint256 i; i < fees.length; ++i) {
            _chargesExactly(TypeIds.PROJECT, fees[i], INK_USDC);
        }
    }

    function test_feesAboveEachTypesLimitAreRefused() public {
        _refused(TypeIds.MEMECOIN, 101);
        _refused(TypeIds.MEMECOIN, 300);
        _refused(TypeIds.PROJECT, 301);
        _refused(TypeIds.PROJECT, 1_000);
    }

    /// @dev `holders` of the fees to holders. The rest to a wallet, buybacks and liquidity.
    function _projectConfig(uint16 holders) internal view returns (bytes memory) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 4_000);
        return abi.encode(
            KraktProjectModule.ProjectConfig(
                10_000 - holders, holders, bytes32(0), wallets, shares, [uint16(3_000), 3_000, 0], ""
            )
        );
    }

    /// @dev Buybacks and liquidity adds inside ordinary trades against Ink's real pool manager.
    function test_projectToolsWorkInsideTradesOnInk() public {
        KraktFactory.LaunchConfig memory config = _cfgFor(address(0), START_CAP, 300, _projectConfig(5_000));
        config.typeId = TypeIds.PROJECT;
        address token = _launch(creator, "TOOLS", config);
        _pastLaunchLimits();
        KraktProjectModule module = KraktProjectModule(payable(d.marketCore.market(token).module));
        uint256 supply = ERC20(token).totalSupply();
        uint256 wallet = creatorWallet.balance;
        for (uint256 i; i < 30; ++i) {
            uint256 got = _buy(token, trader, 2 ether);
            _skip(15);
            _sell(token, trader, got / 2);
            _skip(15);
        }
        assertLt(ERC20(token).totalSupply(), supply, "bought back and burned");
        assertGt(KraktAutoLiquidity(payable(module.tools(1))).totalLiquidity(), 0, "liquidity added");
        assertGt(creatorWallet.balance, wallet, "the team wallet was paid");
    }

    function _refused(bytes32 typeId, uint16 fee) internal {
        KraktFactory.LaunchConfig memory config = _cfg(fee, _lanes(10_000, 0));
        config.typeId = typeId;
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidProjectFee.selector);
        d.factory.launch(_token("NO"), config);
    }

    /// @dev Both fees and the quote volume of the one trade in `logs`.
    function _fees(Vm.Log[] memory logs, bytes32 topic) internal view returns (uint256 platform, uint256 project, uint256 volume) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook) || logs[i].topics[0] != topic) continue;
            ++seen;
            uint256 first;
            uint256 second;
            (, first, second, platform, project,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
            volume = topic == KraktHook.Buy.selector ? first : second;
        }
        assertEq(seen, 1, "exactly one trade");
    }

    /// @dev Launches, buys and sells, and checks both fees against the trade the hook reports. The whole fee is rounded up
    ///      once, so each part may differ from its own exact share by at most one base unit.
    function _chargesExactly(bytes32 typeId, uint16 fee, address quote) internal {
        uint256 spend = quote == address(0) ? 1 ether : 1_000e6;
        KraktFactory.LaunchConfig memory config =
            _cfgFor(quote, quote == address(0) ? START_CAP : 5_000e6, fee, _lanes(5_000, 5_000));
        config.typeId = typeId;
        // Without a holder share: the trader is the only holder and would get rewards along with the sale.
        if (typeId == TypeIds.PROJECT) config.moduleConfig = _projectConfig(0);
        address token = _launch(creator, "RATE", config);
        _pastLaunchLimits();

        vm.recordLogs();
        uint256 got = _buy(token, trader, spend);
        (uint256 platform, uint256 project, uint256 volume) = _fees(vm.getRecordedLogs(), KraktHook.Buy.selector);
        assertEq(volume, spend, "the buy is measured on what the buyer spends");
        assertApproxEqAbs(platform, spend / 100, 1, "1% platform fee");
        assertApproxEqAbs(project, spend * fee / 10_000, 1, "creator fee at the chosen rate");

        _next();
        vm.recordLogs();
        uint256 received = _sell(token, trader, got / 2);
        (platform, project, volume) = _fees(vm.getRecordedLogs(), KraktHook.Sell.selector);
        assertApproxEqAbs(platform, volume / 100, 1, "1% platform fee on the sell");
        // Gets what the platform's share leaves of the whole fee, so both roundings can add up.
        assertApproxEqAbs(project, volume * fee / 10_000, 2, "creator fee on the sell");
        assertEq(received, volume - platform - project, "the seller loses exactly the two fees");
        _next();
    }
}
