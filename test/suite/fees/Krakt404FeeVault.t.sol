// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Krakt404Base} from "../nft/Krakt404.t.sol";

/// @dev Krakt 404 trades under the production fee schedule, without signed reward attribution.
contract Krakt404FeeVaultTest is Krakt404Base {
    function _usesFeeDistribution() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        _launch404("CARDS", 100, UNIT);
    }

    function _owed(address who) private view returns (uint256) {
        return d.ledger.quoteOwed(address(0), who);
    }

    function test_aTradeOfA404FollowsTheLiveFee() public {
        assertEq(d.ledger.treasury(), treasury);
        _tradeAndCheck(100);
        assertGt(cards.balanceOf(alice), 0, "the buy gave cards");
        // The coin was launched at 1%. It follows every change, down to nothing and back up.
        uint16[4] memory fees = [uint16(50), 0, 30, 100];
        for (uint256 i; i < fees.length; ++i) {
            vm.prank(owner);
            d.hook.setPlatformFeeBps(fees[i]);
            _tradeAndCheck(fees[i]);
        }
    }

    function test_feesOfDifferentRatesAccumulateInTheSameVault() public {
        _buy(address(coin), alice, 10 ether);
        vm.prank(owner);
        d.hook.setPlatformFeeBps(50);
        _buy(address(coin), alice, 10 ether);
        assertEq(_owed(treasury), 0.105 ether);
        assertEq(_owed(d.ledger.buybackWallet()), 0.045 ether);
    }

    function test_keepingACardAddsNoPlatformFee() public {
        _buy(address(coin), alice, 1 ether);
        uint256 beforeTreasury = _owed(treasury);
        uint256 beforeBuyback = _owed(d.ledger.buybackWallet());
        _keepOne(alice);
        assertEq(_owed(treasury), beforeTreasury);
        assertEq(_owed(d.ledger.buybackWallet()), beforeBuyback);
    }

    function test_treasuryPayoutLeavesBuybackAvailableSeparately() public {
        _buy(address(coin), alice, 10 ether);
        address wallet = d.ledger.buybackWallet();
        uint256 before = treasury.balance;
        vm.prank(bob);
        d.ledger.payTreasury(address(0));
        assertEq(treasury.balance - before, 0.07 ether);
        assertEq(_owed(treasury), 0);
        assertEq(_owed(wallet), 0.03 ether);
        before = wallet.balance;
        vm.prank(bob);
        d.ledger.payBuyback(address(0));
        assertEq(wallet.balance - before, 0.03 ether);
        assertEq(_owed(wallet), 0);
    }

    function _tradeAndCheck(uint256 bps) private {
        uint256 beforeTreasury = _owed(treasury);
        uint256 beforeBuyback = _owed(d.ledger.buybackWallet());
        _buy(address(coin), alice, 10 ether);
        uint256 fee = 10 ether * bps / 10_000;
        assertEq(_owed(treasury) - beforeTreasury, fee * 7 / 10);
        assertEq(_owed(d.ledger.buybackWallet()) - beforeBuyback, fee * 3 / 10);
        assertEq(_owed(alice), 0);
        assertEq(_owed(creator), 0);
    }
}
