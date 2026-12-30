// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {InkV1} from "../../../src/fees/InkV1.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {Coin} from "../market/KraktSwap.t.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev Model the V1 all-or-nothing ERC-20 claim with a measured, potentially taxed delivery.
contract V1TokenCreditFixture {
    mapping(address => mapping(address => uint256)) public quoteOwed;

    function accrue(Coin coin, address beneficiary, uint256 amount) external {
        quoteOwed[address(coin)][beneficiary] += amount;
        coin.mint(address(this), amount);
    }

    function claimQuote(address quote, address to) external returns (uint256 gross) {
        gross = quoteOwed[quote][msg.sender];
        delete quoteOwed[quote][msg.sender];
        require(Coin(quote).transfer(to, gross));
    }
}

/// @dev Only the V1 source is simulated. The V2 vault and the proof, batch and reserve logic are real.
contract UnifiedV1ReceiptsTest is FeeVaultBase {
    Coin private coin;
    V1TokenCreditFixture private previous;

    function setUp() public override {
        super.setUp();
        vm.chainId(InkV1.CHAIN);
        previous = V1TokenCreditFixture(address(InkV1.LEDGER));
        vm.etch(address(previous), address(new V1TokenCreditFixture()).code);
        coin = new Coin("FEE");
        previous.accrue(coin, address(d.ledger), 100 ether);
        previous.accrue(coin, alice, 10 ether);
    }

    function _openProof() private {
        KraktFeeVault.Attribution memory a = KraktFeeVault.Attribution(bob, carol, address(0), 31, block.timestamp + 60);
        bytes32 order = keccak256("isolated V1 hop");
        bytes32 digest = d.ledger.attributionDigest(address(d.swap), alice, order, a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("attribution signer")), digest);
        vm.prank(address(d.swap));
        d.ledger.openAttribution(alice, order, bytes.concat(abi.encode(a), abi.encodePacked(r, s, v)));
        assertTrue(d.ledger.usedAttribution(alice, a.nonce));
    }

    function test_taxedDeliverySharesOnlyTheMeasuredHopAndIgnoresDonations() public {
        address asset = address(coin);
        coin.mint(address(d.ledger), 40 ether);
        coin.setTax(200);
        coin.setCall(address(d.ledger), abi.encodeCall(KraktFeeVault.collectV1, (asset)));
        _openProof();
        vm.startPrank(address(d.swap));
        d.ledger.recordV1(usd, asset, alice, 20 ether);
        d.ledger.closeAttribution();
        vm.stopPrank();
        assertTrue(coin.called());
        assertFalse(coin.succeeded());
        assertEq(coin.balanceOf(address(d.ledger)), 138 ether);
        assertEq(previous.quoteOwed(asset, alice), 10 ether);
        assertEq(previous.quoteOwed(asset, address(d.ledger)), 0);
        assertEq(d.ledger.directReserves(asset), 98 ether);
        (uint256 total, uint256 hookRemaining,,,,,) = d.ledger.batches(asset, 0);
        assertEq(total, 98 ether);
        assertEq(hookRemaining, 0);
        assertEq(d.ledger.batchUnits(asset, 0, bob), 1.96 ether);
        assertEq(d.ledger.batchUnits(asset, 0, carol), 1.96 ether);
        assertEq(_buybackOwed(asset), 29.4 ether);
        assertEq(_treasuryOwed(asset), 64.68 ether);
        assertEq(d.ledger.nativeOwed(carol), 0);
    }

    function test_permissionlessCollectionCannotUseAnOpenProof() public {
        _openProof();
        vm.prank(alice);
        assertEq(d.ledger.collectV1(address(coin)), 100 ether);
        vm.prank(address(d.swap));
        d.ledger.closeAttribution();
        assertEq(d.ledger.quoteOwed(address(coin), bob), 0);
        assertEq(d.ledger.quoteOwed(address(coin), carol), 0);
        assertEq(_treasuryOwed(address(coin)), 70 ether);
        assertEq(_buybackOwed(address(coin)), 30 ether);
    }

    function test_noReceiptOrExcessAttributionLeavesTheWholeClaimIntact() public {
        address asset = address(coin);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        vm.prank(address(d.swap));
        d.ledger.recordV1(usd, asset, alice, 100 ether + 1);
        coin.setTax(10_000);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.collectV1(asset);
        assertEq(previous.quoteOwed(asset, address(d.ledger)), 100 ether);
        assertEq(d.ledger.directReserves(asset), 0);
        assertEq(_platformOwed(asset), 0);
    }
}
