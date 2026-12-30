// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktQuoter} from "../../../src/lens/KraktQuoter.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktHook} from "../../../src/market/KraktHook.sol";
import {KraktRewards} from "../../../src/modules/KraktRewards.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @dev Krakt's fee is one owner setting on the hook, 1% at the start and anywhere from 0% to 1% afterwards. Every trade of every
///      market, launched before or after a change, pays the rate of that moment. The creator fee never moves with it.
contract LaunchPlatformFeeTest is LaunchBase {
    /// @dev One trade as the hook reports it. `gross` is the quote amount with all fees inside.
    struct Trade {
        uint256 gross;
        uint256 platformFee;
        uint256 projectFee;
        uint256 treasuryGain;
    }

    function _unauthorized(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _setFee(uint16 bps) internal {
        vm.prank(owner);
        d.hook.setPlatformFeeBps(bps);
    }

    function _launchWithFee(string memory symbol, uint16 fee) internal returns (address token) {
        token = _launch(creator, symbol, fee == 0 ? _cfg(0, "") : _cfg(fee, _lanes(5_000, 5_000)));
    }

    /// @dev A project market: another token type with another module.
    function _launchProject(string memory symbol) internal returns (address) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 5_000);
        uint16[3] memory tools;
        tools[0] = 5_000;
        KraktFactory.LaunchConfig memory config = _cfg(
            300, abi.encode(KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, tools, ""))
        );
        config.typeId = TypeIds.PROJECT;
        return _launch(creator, symbol, config);
    }

    /// @dev No creator fee, a creator fee, a project, and a market in a 6-decimal coin.
    function _everyKind(string memory prefix) internal returns (address[4] memory tokens) {
        tokens[0] = _launchWithFee(string.concat(prefix, "A"), 0);
        tokens[1] = _launchWithFee(string.concat(prefix, "B"), 200);
        tokens[2] = _launchProject(string.concat(prefix, "C"));
        tokens[3] = _launch(creator, string.concat(prefix, "D"), _cfgFor(address(quote6), 5_000e6, 100, _lanes(10_000, 0)));
        _pastLaunchLimits();
    }

    /// @dev Trades through the router in one of the four modes: 0 and 1 buy, 2 and 3 sell, odd ones fix the output. The quote is
    ///      taken just before, and must name the same amounts and fees as the trade.
    function _trade(address token, uint256 mode, uint256 amount) internal returns (Trade memory t) {
        address quote = d.marketCore.market(token).quote;
        KraktQuoter.Quote memory q = mode == 0
            ? d.quoter.quoteBuy(token, amount)
            : mode == 1
                ? d.quoter.quoteBuyExactOutput(token, amount)
                : mode == 2 ? d.quoter.quoteSell(token, amount) : d.quoter.quoteSellExactOutput(token, amount);
        assertTrue(q.complete, "a full quote");
        uint256 owed = d.ledger.quoteOwed(quote, treasury);
        uint256 paid;
        uint256 got;
        vm.startPrank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        if (quote != address(0)) ERC20(quote).approve(address(d.router), type(uint256).max);
        uint256 value = quote == address(0) ? q.amountInUsed : 0;
        uint256 deadline = vm.getBlockTimestamp();
        vm.recordLogs();
        // The quoted amounts are the limits, so a wrong quote makes the trade fail.
        if (mode == 0) {
            (paid, got) = d.router.buyExactInput{value: value}(token, amount, q.amountOut, alice, deadline, address(0));
        } else if (mode == 1) {
            (paid, got) = d.router.buyExactOutput{value: value}(token, amount, q.amountInUsed, alice, deadline, address(0));
        } else if (mode == 2) {
            (paid, got) = d.router.sellExactInput(token, amount, q.amountOut, alice, deadline);
        } else {
            (paid, got) = d.router.sellExactOutput(token, amount, q.amountInUsed, alice, deadline);
        }
        vm.stopPrank();
        assertEq(paid, q.amountInUsed, "the quoted input");
        assertEq(got, q.amountOut, "the quoted output");
        (t.platformFee, t.projectFee) = _feesOf(vm.getRecordedLogs());
        assertEq(t.platformFee, q.platformFee, "the quoted platform fee");
        assertEq(t.projectFee, q.projectFee, "the quoted creator fee");
        t.gross = mode < 2 ? paid : got + t.platformFee + t.projectFee;
        t.treasuryGain = d.ledger.quoteOwed(quote, treasury) - owed;
        _next();
    }

    function _feesOf(Vm.Log[] memory logs) internal view returns (uint256 platformFee, uint256 projectFee) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(d.hook)) continue;
            if (logs[i].topics[0] == KraktHook.Buy.selector || logs[i].topics[0] == KraktHook.Sell.selector) {
                (,,, platformFee, projectFee,) = abi.decode(logs[i].data, (bytes32, uint256, uint256, uint256, uint256, uint160));
                return (platformFee, projectFee);
            }
        }
        revert("no trade event");
    }

    /// @dev All four modes on one market: each takes exactly `bps` for Krakt and the creator's own rate, to the last unit or two.
    function _checkAllModes(address token, uint16 bps) internal {
        Types.Market memory m = d.marketCore.market(token);
        assertEq(m.protocolFeeBps, bps, "the record shows the rate of now");
        (,, uint16 shown,,) = d.marketCore.tradeInfo(token);
        assertEq(shown, bps, "so does the trade info");
        uint256 unit = m.quote == address(0) ? 0.1 ether : 100e6;
        _trade(token, 0, 3 * unit);
        uint256 coins = ERC20(token).balanceOf(alice) / 20;
        for (uint256 mode; mode < 4; ++mode) {
            Trade memory t = _trade(token, mode, mode == 0 || mode == 3 ? unit : coins);
            assertApproxEqAbs(t.platformFee, t.gross * bps / 10_000, 2, "Krakt's rate");
            assertApproxEqAbs(t.projectFee, t.gross * m.projectFeeBps / 10_000, 2, "the creator's rate");
            // A project's own buyback can trade in the same transaction and pay the fee too.
            assertGe(t.treasuryGain, t.platformFee, "the treasury is owed the fee");
            if (bps == 0) assertEq(t.platformFee + t.treasuryGain, 0, "nothing at 0%");
            if (m.projectFeeBps == 0) assertEq(t.projectFee, 0);
        }
    }

    // ---------------------------------------------------------------- the setting

    function test_theDefaultIsOnePercentAndTheDeployAnnouncesIt() public {
        assertEq(d.hook.platformFeeBps(), 100);
        address at_ = address(uint160(address(d.hook)) ^ (uint160(1) << 100));
        vm.expectEmit(true, true, true, true, at_);
        emit KraktHook.PlatformFeeChanged(0, 100);
        deployCodeTo("KraktHook.sol:KraktHook", abi.encode(owner, manager, d.marketCore, d.hook.JOB_GAS()), at_);
    }

    function test_onlyTheOwnerSetsIt() public {
        address[4] memory callers = [alice, creator, address(d.factory), address(d.router)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(_unauthorized(callers[i]));
            d.hook.setPlatformFeeBps(50);
        }
        assertEq(d.hook.platformFeeBps(), 100);
    }

    function test_theEventCarriesTheOldAndTheNewRate() public {
        uint16[4] memory steps = [uint16(50), 0, 100, 100];
        uint16 previous = 100;
        for (uint256 i; i < steps.length; ++i) {
            vm.expectEmit(true, true, true, true, address(d.hook));
            emit KraktHook.PlatformFeeChanged(previous, steps[i]);
            _setFee(steps[i]);
            assertEq(d.hook.platformFeeBps(), steps[i]);
            previous = steps[i];
        }
    }

    function test_aboveTheCapIsRefused() public {
        uint16[2] memory tooHigh = [Types.MAX_PLATFORM_FEE_BPS + 1, type(uint16).max];
        for (uint256 i; i < tooHigh.length; ++i) {
            vm.prank(owner);
            vm.expectRevert(KraktHook.InvalidConfig.selector);
            d.hook.setPlatformFeeBps(tooHigh[i]);
        }
        assertEq(d.hook.platformFeeBps(), 100);
        _setFee(Types.MAX_PLATFORM_FEE_BPS);
    }

    /// @dev The rate shares a storage slot with the fee ledger's address: neither may damage the other.
    function test_changingItLeavesTheLedgerAndTheAdapterAlone() public {
        address ledger = address(d.hook.feeLedger());
        address adapter = d.hook.adapter();
        _setFee(0);
        _setFee(77);
        assertEq(address(d.hook.feeLedger()), ledger);
        assertEq(d.hook.adapter(), adapter);
    }

    // ---------------------------------------------------------------- one change reaches every market

    function test_oneChangeMovesEveryLaunchedAndEveryNewMarketUpAndDown() public {
        address[4] memory early = _everyKind("E");
        uint16[5] memory steps = [uint16(100), 30, 0, 65, 100];
        for (uint256 i; i < steps.length; ++i) {
            _setFee(steps[i]);
            address fresh = _launchWithFee(string.concat("N", vm.toString(i)), 100);
            _pastLaunchLimits();
            for (uint256 j; j < early.length; ++j) {
                assertEq(d.marketCore.market(early[j]).protocolFeeBps, steps[i]);
                _trade(early[j], 0, j == 3 ? 100e6 : 0.1 ether);
            }
            assertEq(d.marketCore.market(fresh).protocolFeeBps, steps[i]);
            _trade(fresh, 0, 0.1 ether);
        }
    }

    function test_allFourTradeModesWithoutACreatorFee() public {
        address token = _launchWithFee("M0", 0);
        _pastLaunchLimits();
        _walk(token);
    }

    function test_allFourTradeModesWithACreatorFee() public {
        address token = _launchWithFee("M2", 200);
        _pastLaunchLimits();
        _walk(token);
    }

    function test_allFourTradeModesOnAProject() public {
        address token = _launchProject("MP");
        _pastLaunchLimits();
        _walk(token);
    }

    function test_allFourTradeModesInASixDecimalCoin() public {
        address token = _launch(creator, "M6", _cfgFor(address(quote6), 5_000e6, 100, _lanes(10_000, 0)));
        _pastLaunchLimits();
        _walk(token);
    }

    function _walk(address token) internal {
        uint16[4] memory steps = [uint16(100), 0, 1, 100];
        for (uint256 i; i < steps.length; ++i) {
            _setFee(steps[i]);
            _checkAllModes(token, steps[i]);
        }
    }

    function test_theLaunchEventCarriesTheRateOfTheLaunch() public {
        uint16[3] memory rates = [uint16(100), 40, 0];
        for (uint256 i; i < rates.length; ++i) {
            _setFee(rates[i]);
            vm.recordLogs();
            _launchWithFee(string.concat("L", vm.toString(i)), 200);
            assertEq(_launchEventBps(vm.getRecordedLogs()), rates[i]);
        }
    }

    function _launchEventBps(Vm.Log[] memory logs) internal view returns (uint16 bps) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(d.factory) && logs[i].topics[0] == KraktFactory.Launch.selector) {
                (,,,,,,, bps,,,,) = abi.decode(
                    logs[i].data, (string, string, string, address, address, address, bytes32, uint16, uint16, uint256, uint256, uint160)
                );
                return bps;
            }
        }
        revert("no Launch event");
    }

    function test_anUnknownTokenShowsNoFee() public view {
        assertEq(d.marketCore.market(address(0xBEEF)).protocolFeeBps, 0);
        (,, uint16 bps,,) = d.marketCore.tradeInfo(address(0xBEEF));
        assertEq(bps, 0);
    }

    // ---------------------------------------------------------------- trades prepared before a change

    /// @dev A raise between the quote and the trade cannot take more than the trader agreed to.
    function test_aRaiseCannotPushATradePastItsLimit() public {
        address token = _launchWithFee("SL", 0);
        _pastLaunchLimits();
        _setFee(0);
        _buy(token, alice, 1 ether);
        _next();
        uint256 minimum = d.quoter.quoteBuy(token, 0.1 ether).amountOut;
        uint256 minimumBack = d.quoter.quoteSell(token, 1_000 ether).amountOut;
        uint256 most = d.quoter.quoteBuyExactOutput(token, 1_000 ether).amountInUsed;
        _setFee(100);
        uint256 deadline = vm.getBlockTimestamp();
        vm.startPrank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.expectRevert();
        d.router.buyExactInput{value: 0.1 ether}(token, 0.1 ether, minimum, alice, deadline, address(0));
        vm.expectRevert();
        d.router.buyExactOutput{value: most}(token, 1_000 ether, most, alice, deadline, address(0));
        vm.expectRevert();
        d.router.sellExactInput(token, 1_000 ether, minimumBack, alice, deadline);
        vm.stopPrank();
        // Back down, and the same trade goes through.
        _setFee(0);
        vm.prank(alice);
        d.router.buyExactInput{value: 0.1 ether}(token, 0.1 ether, minimum, alice, deadline, address(0));
    }

    /// @dev Fees already owed to the creator and to Krakt do not move with the rate.
    function test_moneyAlreadyOwedStays() public {
        address token = _launchWithFee("OW", 200);
        _pastLaunchLimits();
        _trade(token, 0, 1 ether);
        uint256 krakt = d.ledger.nativeOwed(treasury);
        uint256 creatorPart = d.ledger.projectOwed(token);
        assertEq(krakt, 0.01 ether);
        _setFee(0);
        assertEq(d.ledger.nativeOwed(treasury), krakt);
        assertEq(d.ledger.projectOwed(token), creatorPart);
        d.ledger.flushProjectFees(token);
    }

    function testFuzz_everyRateSplitsExactly(uint16 bps, uint16 feeChoice, uint96 amount) public {
        bps = uint16(bound(bps, 0, 100));
        uint16 creatorBps = uint16(bound(feeChoice, 0, 3)) * 100;
        address token = _launchWithFee("FZ", creatorBps);
        _pastLaunchLimits();
        _setFee(bps);
        uint256 spend = bound(amount, 1e6, 2 ether);
        Trade memory t = _trade(token, 0, spend);
        uint256 total = (spend * (uint256(bps) + creatorBps) + 9_999) / 10_000;
        assertEq(t.platformFee + t.projectFee, total);
        assertEq(t.platformFee, bps == 0 ? 0 : total * bps / (uint256(bps) + creatorBps));
    }

    // ---------------------------------------------------------------- the existing launch rules still hold

    function test_aZeroCreatorFeeLaunchStillCannotCarryASocialHandle() public {
        address[] memory recipients = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (recipients[0], shares[0]) = (creatorWallet, 10_000);
        bytes memory withHandle = abi.encode(KraktRewards.Config(5_000, 5_000, keccak256("@someone"), recipients, shares));
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("NCS"), _cfg(0, withHandle));
        // Any module config at all is refused on a 0% launch, so holder rewards are impossible too.
        vm.prank(creator);
        vm.expectRevert(KraktFactory.InvalidLaunch.selector);
        d.factory.launch(_token("NCR"), _cfg(0, _lanes(5_000, 5_000)));
    }
}
