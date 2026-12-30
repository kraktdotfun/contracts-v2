// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktRewards} from "../../src/modules/KraktRewards.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev Compare unsigned buys with and without legacy registry bindings. None pay referral rewards.
///      Run with --isolate -vv to measure cold storage costs.
contract GasReferralsTest is KraktBase {
    address internal level3 = makeAddr("level 3");
    address internal level2 = makeAddr("level 2");
    address internal level1 = makeAddr("level 1");

    function _buyGas(address token, address trader) internal returns (uint256 used) {
        vm.deal(trader, 1 ether);
        vm.prank(trader);
        uint256 before = gasleft();
        d.router.buyExactInput{value: 0.05 ether}(token, 0.05 ether, 1, trader, block.timestamp + 600, address(0));
        used = before - gasleft();
        _next();
    }

    address internal soloReferrer = makeAddr("solo referrer");

    /// @dev A trader with no referrer (0), a referrer with no upstream (1), or the three-level chain level1 -> level2 -> level3.
    function _trader(string memory name, uint256 levels) internal returns (address trader) {
        trader = makeAddr(name);
        if (levels == 0) return trader;
        vm.prank(trader);
        d.referrals.bind(levels == 1 ? soloReferrer : level1);
    }

    function test_unsignedBuyWithRegistryBindingsGas() public {
        vm.prank(owner);
        d.ledger.setShares(5_000, 5_000, 0, 0);
        vm.prank(level2);
        d.referrals.bind(level3);
        vm.prank(level1);
        d.referrals.bind(level2);
        address token = _launchPlain("REF");
        // Warm the market with one ordinary buy so every measured buy is a repeat buy of the market.
        _buyGas(token, makeAddr("warm"));
        address none = _trader("no referrer", 0);
        address one = _trader("one level", 1);
        uint256 gNone = _buyGas(token, none);
        uint256 gOne = _buyGas(token, one);
        // A second trader uses the same first-level binding.
        address oneAgain = _trader("one level again", 1);
        uint256 gOneAgain = _buyGas(token, oneAgain);
        address three = _trader("three levels", 3);
        uint256 gThree = _buyGas(token, three);
        address threeAgain = _trader("three levels again", 3);
        uint256 gThreeAgain = _buyGas(token, threeAgain);
        console2.log("first buy of a trader, no referrer        ", gNone);
        console2.log("first buy of a trader, 1 level (new)       ", gOne);
        console2.log("first buy of a trader, 1 level (existing)  ", gOneAgain);
        console2.log("first buy of a trader, 3 levels (new)      ", gThree);
        console2.log("first buy of a trader, 3 levels (existing) ", gThreeAgain);
        // Repeat buys of the same traders.
        console2.log("repeat buy, no referrer                    ", _buyGas(token, none));
        console2.log("repeat buy, 1 level                        ", _buyGas(token, oneAgain));
        console2.log("repeat buy, 3 levels                       ", _buyGas(token, threeAgain));
        assertEq(d.ledger.nativeOwed(soloReferrer), 0);
        assertEq(d.ledger.nativeOwed(level1) + d.ledger.nativeOwed(level2) + d.ledger.nativeOwed(level3), 0);
    }
}

/// @dev Gas of a launch on each market kind, and of a plain-market exact-input buy and sell. Run with `--isolate -vv`.
contract GasLaunchTradeTest is KraktBase {
    function _wallets(uint16 payout, uint16 reward, bytes32 identity, uint256 count) internal returns (bytes memory) {
        address[] memory recipients = new address[](count);
        uint16[] memory shares = new uint16[](count);
        uint16 left = 10_000;
        for (uint256 i; i < count; ++i) {
            recipients[i] = makeAddr(string.concat("gl wallet ", vm.toString(i)));
            shares[i] = i + 1 == count ? left : uint16(10_000 / count);
            left -= shares[i];
        }
        return abi.encode(KraktRewards.Config(payout, reward, identity, recipients, shares));
    }

    function _launchGas(string memory symbol, uint16 fee, bytes memory moduleConfig) internal returns (uint256 used) {
        vm.prank(creator);
        d.factory.launch(_token(symbol), _cfg(fee, moduleConfig));
        used = vm.lastCallGas().gasTotalUsed;
    }

    function test_launchGasPerLane() public {
        console2.log("launch, plain (no creator fee)               ", _launchGas("L0", 0, ""));
        console2.log("launch, Creator Wallets, 1 wallet            ", _launchGas("L1", 200, _wallets(10_000, 0, bytes32(0), 1)));
        console2.log("launch, Creator Wallets, 5 wallets           ", _launchGas("L5", 200, _wallets(10_000, 0, bytes32(0), 5)));
        console2.log("launch, Holders only                         ", _launchGas("LH", 200, _wallets(0, 10_000, bytes32(0), 0)));
        console2.log("launch, Social Handle only                   ", _launchGas("LS", 200, _wallets(10_000, 0, keccak256("@gaslaunch"), 0)));
        console2.log("launch, wallets (3) + Holders 50/50          ", _launchGas("LW", 200, _wallets(5_000, 5_000, bytes32(0), 3)));
        console2.log("launch, Social Handle + Holders 50/50        ", _launchGas("LSH", 200, _wallets(5_000, 5_000, keccak256("@gaslaunch2"), 0)));
    }

    function test_plainTradeGas() public {
        address token = _launchPlain("PT");
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        d.router.buyExactInput{value: 0.05 ether}(token, 0.05 ether, 1, alice, block.timestamp, address(0));
        console2.log("plain exact-input buy, first buy of the trader", vm.lastCallGas().gasTotalUsed);
        _next();
        vm.prank(alice);
        d.router.buyExactInput{value: 0.05 ether}(token, 0.05 ether, 1, alice, block.timestamp, address(0));
        console2.log("plain exact-input buy, repeat buy             ", vm.lastCallGas().gasTotalUsed);
        uint256 held = ERC20(token).balanceOf(alice);
        vm.prank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        _next();
        vm.prank(alice);
        d.router.sellExactInput(token, held / 10, 1, alice, block.timestamp);
        console2.log("plain exact-input sell                        ", vm.lastCallGas().gasTotalUsed);
    }
}

/// @dev Measure registry binding and claims separately. Run with --isolate -vv.
contract GasClaimsTest is KraktBase {
    address internal level3 = makeAddr("level 3");
    address internal level2 = makeAddr("level 2");
    address internal level1 = makeAddr("level 1");
    address internal trader = makeAddr("claims trader");

    function test_bindGas() public {
        vm.prank(level2);
        d.referrals.bind(level3);
        console2.log("bind, referrer with no upstream               ", vm.lastCallGas().gasTotalUsed);
        vm.prank(level1);
        d.referrals.bind(level2);
        console2.log("bind, referrer with one upstream              ", vm.lastCallGas().gasTotalUsed);
        vm.prank(trader);
        d.referrals.bind(level1);
        console2.log("bind, referrer with two upstream (3 levels)   ", vm.lastCallGas().gasTotalUsed);
    }

    function test_claimGas() public {
        address buyback = d.ledger.buybackWallet();
        vm.prank(owner);
        d.ledger.setShares(5_000, 0, 0, 5_000);

        address nativeToken = _launchLanes("CN", 5_000, 5_000);
        address q18Token = _launch(creator, "CQ", _cfgFor(address(quote18), 5_000 ether, 200, _lanes(5_000, 5_000)));
        _pastLaunchLimits();
        vm.deal(trader, 100 ether);
        quote18.mint(trader, 1_000 ether);
        // Holders who earn rewards, so `claimAll` has something to pay.
        _buy(nativeToken, alice, 1 ether);
        _next();
        for (uint256 i; i < 6; ++i) {
            _buy(nativeToken, trader, 0.5 ether);
            _next();
            _buy(q18Token, trader, 20 ether);
            _next();
            _sell(nativeToken, trader, ERC20(nativeToken).balanceOf(trader) / 3);
            _next();
        }
        assertGt(d.ledger.quoteOwed(address(0), buyback), 0, "buyback credited in the native coin");
        assertGt(d.ledger.quoteOwed(address(quote18), buyback), 0, "buyback credited in the quote token");

        assertEq(buyback, address(d.burner));
        uint256 before = buyback.balance;
        uint256 funded = d.ledger.payBuyback(address(0));
        console2.log("payBuyback, ETH sent to burner               ", vm.lastCallGas().gasTotalUsed);
        assertEq(buyback.balance - before, funded);

        uint256 raw = d.ledger.quoteOwed(address(quote18), treasury);
        address[] memory quotes = new address[](2);
        quotes[0] = address(0);
        quotes[1] = address(quote18);
        vm.prank(treasury);
        uint256[] memory amounts = d.ledger.claimQuotes(quotes, treasury);
        console2.log("claimQuotes, ETH and unsold token (treasury)  ", vm.lastCallGas().gasTotalUsed);
        assertGt(amounts[0], 0);
        assertEq(amounts[1], 0);
        assertEq(d.ledger.quoteOwed(address(quote18), treasury), raw);

        _buy(nativeToken, trader, 0.5 ether);
        vm.prank(treasury);
        d.ledger.claimQuote(address(0), treasury);
        console2.log("claimQuote, one quote (treasury)              ", vm.lastCallGas().gasTotalUsed);

        KraktRewards module = _module(nativeToken);
        vm.prank(alice);
        uint256 paid = module.claimAll(alice);
        console2.log("claimAll, holder with rewards                 ", vm.lastCallGas().gasTotalUsed);
        assertGt(paid, 0, "a holder is owed rewards");
    }
}
