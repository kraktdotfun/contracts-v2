// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {KraktFactory} from "../../src/core/KraktFactory.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {KraktDualNft} from "../../src/nft/KraktDualNft.sol";
import {KraktCoinNft} from "../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../src/nft/KraktCollection.sol";
import {KraktDrop} from "../../src/nft/KraktDrop.sol";
import {IEntropy} from "../../src/project/EntropyUser.sol";
import {KraktProjectModule} from "../../src/project/KraktProjectModule.sol";
import {KraktBase} from "./KraktBase.sol";

/// @dev Orders for random NFTs against Ink's real Pyth Entropy contract. The answer itself is played by the test. For numbers
///      Pyth really revealed see `RevealedEntropyForkTest`. Needs INK_RPC, otherwise skipped.
abstract contract EntropyForkBase is KraktBase {
    address internal constant INK_ENTROPY = 0xD458261E832415CFd3BAE5E416FdF3230ce6F134;
    uint128 internal constant COINS = 1_000 ether;

    modifier onFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _protocolConfig() internal override returns (ProtocolConfig memory config) {
        config = super._protocolConfig();
        config.entropy = INK_ENTROPY;
    }

    function _settings() internal view returns (KraktCollection.Settings memory s) {
        s.name = "Art";
        s.symbol = "ART";
        s.baseURI = "ipfs://folder/";
        (s.supply, s.royaltyBps, s.royaltyReceiver) = (100, 500, creatorWallet);
    }

    function _launchEnt(KraktCollection.Settings memory s) internal returns (address token) {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        KraktFactory.LaunchConfig memory config = _cfg(
            300,
            abi.encode(
                KraktProjectModule.ProjectConfig(
                    10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], abi.encode(s, KraktCoinNft.Rules(COINS, true, false, 0))
                )
            )
        );
        config.typeId = TypeIds.COIN_NFT;
        token = _launch(creator, "ENT", config);
    }
}

contract EntropyForkTest is EntropyForkBase {
    /// @dev Delivers a number the way Entropy does, with the gas an order of `count` NFTs pays for.
    function _answer(address asker, uint64 sequence, uint256 count) private {
        address provider = IEntropy(INK_ENTROPY).getDefaultProvider();
        vm.prank(INK_ENTROPY);
        KraktCoinNft(payable(asker))._entropyCallback{gas: 350_000 + 150_000 * count}(sequence, provider, keccak256(abi.encode(sequence)));
    }

    function _nextSequence() private returns (uint64 sequence) {
        uint256 state = vm.snapshotState();
        uint256 fee = IEntropy(INK_ENTROPY).getFeeV2(500_000);
        vm.deal(address(this), 1 ether);
        sequence = IEntropy(INK_ENTROPY).requestV2{value: fee}(500_000);
        vm.revertToState(state);
    }

    function test_coinNftOrdersWorkWithTheRealEntropy() public onFork {
        address token = _launchEnt(_settings());
        _pastLaunchLimits();
        KraktCoinNft nfts = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        _buy(token, alice, 0.1 ether);
        uint256[3] memory counts = [uint256(1), 5, 10];
        uint256 total;
        vm.prank(alice);
        ERC20(token).approve(address(nfts), type(uint256).max);
        for (uint256 i; i < counts.length; ++i) {
            uint256 fee = nfts.orderFee(counts[i]);
            emit log_named_uint("price of a random number, wei", fee);
            assertGt(fee, 0);
            assertLt(fee, 0.001 ether, "small enough to ask of a buyer");
            uint64 sequence = _nextSequence();
            vm.prank(alice);
            nfts.order{value: fee}(counts[i]);
            _answer(address(nfts), sequence, counts[i]);
            total += counts[i];
            assertEq(nfts.collection().balanceOf(alice), total, "the gas asked for is enough");
        }
    }

    function test_randomSalesWorkWithTheRealEntropy() public onFork {
        KraktDrop.Sale memory sale;
        (sale.price, sale.packSize, sale.random, sale.payout) = (0.01 ether, 1, true, creatorWallet);
        vm.prank(creator);
        (KraktDrop drop, KraktCollection art) = d.dropFactory.launch(_settings(), sale);
        uint256 fee = drop.orderFee(10);
        uint64 sequence = _nextSequence();
        vm.prank(alice);
        drop.buy{value: 0.1 ether + fee}(10);
        _answer(address(drop), sequence, 10);
        assertEq(art.balanceOf(alice), 10);
        assertEq(drop.earned(), 0.1 ether);
    }
}

/// @title IEntropyReveal
/// @dev The rest of the Pyth Entropy contract: how its keeper delivers a number. It checks `providerNumber` against the hash
///      chain the provider committed to, so no other number passes.
interface IEntropyReveal {
    function revealWithCallback(address provider, uint64 sequence, bytes32 userNumber, bytes32 providerNumber) external;
}

/// @dev Numbers of Pyth's own provider, delivered through its real contract. The provider's number for each request is fixed in
///      advance and becomes public when Pyth answers. So a fork right before a real request gives our order the same place in
///      line, and the number Pyth revealed for it afterwards is the true answer to our order. Request 105007 was made in block
///      64792985 and answered three blocks later. What this does not show is Pyth's keeper choosing to answer us: on 2026-12-26 it had
///      answered all of the last 61 requests on Ink within four blocks. Needs INK_RPC of a node with that block, otherwise skipped.
contract RevealedEntropyForkTest is EntropyForkBase {
    uint64 private constant SEQUENCE = 105_007;
    bytes32 private constant PYTHS_NUMBER = 0x3394351e6a4bf97d2514c61e32cef36f599083bcc31eed23fd6473dd6988b8e9;
    address private constant PROVIDER = 0x52DeaA1c84233F7bb8C8A45baeDE41091c616506;

    function _inkBlock() internal pure override returns (uint256) {
        return 64_792_984;
    }

    /// @dev Our own part of the number, from the request's event: the sequence is the third topic, and the first word of the data
    ///      is our number.
    function _userNumber(address asker) private returns (bytes32) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == INK_ENTROPY
                    && logs[i].topics[0] == keccak256("Requested(address,address,uint64,bytes32,uint32,bytes)")
            ) {
                assertEq(address(uint160(uint256(logs[i].topics[1]))), PROVIDER);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), asker);
                assertEq(uint256(logs[i].topics[3]), SEQUENCE, "our order took this place in line");
                return abi.decode(logs[i].data, (bytes32));
            }
        }
        revert("no request");
    }

    /// @dev Anyone may deliver, a wrong number is refused, and the same request is answered once.
    function _reveal(bytes32 userNumber) private {
        IEntropyReveal pyth = IEntropyReveal(INK_ENTROPY);
        vm.roll(vm.getBlockNumber() + 3);
        vm.startPrank(makeAddr("keeper"));
        vm.expectRevert();
        pyth.revealWithCallback(PROVIDER, SEQUENCE, userNumber, keccak256("made up"));
        vm.expectRevert();
        pyth.revealWithCallback(PROVIDER, SEQUENCE, keccak256("made up"), PYTHS_NUMBER);
        pyth.revealWithCallback(PROVIDER, SEQUENCE, userNumber, PYTHS_NUMBER);
        vm.expectRevert();
        pyth.revealWithCallback(PROVIDER, SEQUENCE, userNumber, PYTHS_NUMBER);
        vm.stopPrank();
    }

    function test_pythsOwnNumberDeliversAnOrderOfTen() public onFork {
        assertEq(IEntropy(INK_ENTROPY).getDefaultProvider(), PROVIDER);
        address token = _launchEnt(_settings());
        _pastLaunchLimits();
        KraktCoinNft nfts = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        _buy(token, bob, 0.1 ether);
        uint256 fee = nfts.orderFee(10);
        vm.prank(bob);
        ERC20(token).approve(address(nfts), type(uint256).max);
        vm.recordLogs();
        vm.prank(bob);
        nfts.order{value: fee}(10);
        _reveal(_userNumber(address(nfts)));
        assertEq(nfts.collection().balanceOf(bob), 10, "delivered with the gas we paid for");
        assertEq(nfts.promised(), 0);
        assertEq(ERC20(token).balanceOf(address(nfts)), 0, "and the coins are burned");
    }

    function test_pythsOwnNumberDeliversDualPreviewsAndBothEditions() public onFork {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        uint32[] memory ends = new uint32[](2);
        uint16[] memory weights = new uint16[](2);
        (ends[0], ends[1], weights[0], weights[1]) = (80, 100, 2, 10);
        bytes memory settings = abi.encode(KraktDualNft.Settings(
            "Art", "ART", "ipfs://bafybeigdyrzt5sfp7udm7hu76u4mccuo47xxqzunwxk5qryzhqmfu7x6nm/", 100, COINS, 50, 1, ends, weights, 250, creatorWallet
        ));
        KraktFactory.LaunchConfig memory config = _cfg(
            100, abi.encode(KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], settings))
        );
        config.typeId = TypeIds.DUAL_NFT;
        address token = _launch(creator, "DUAL", config);
        _pastLaunchLimits();
        KraktDualNft tool = KraktDualNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        _buy(token, bob, 0.1 ether);
        uint256 fee = tool.orderFee(2);
        vm.prank(bob);
        ERC20(token).approve(address(tool), 2 * COINS);
        vm.recordLogs();
        vm.prank(bob);
        tool.order{value: fee}(2);
        _reveal(_userNumber(address(tool)));
        assertEq(tool.promised(), 0);
        assertEq(tool.previewCount(), 2);
        (,, uint32 art1) = tool.previews(1);
        (,, uint32 art2) = tool.previews(2);
        (uint8 tier1, uint8 weight1,) = tool.artworkRewards(art1);
        (uint8 tier2,, uint8 weight2) = tool.artworkRewards(art2);
        assertEq(tier1, art1 <= 80 ? 1 : 2);
        assertEq(tier2, art2 <= 80 ? 1 : 2);
        vm.startPrank(bob);
        uint256 first = tool.activateBacked(1);
        uint256 second = tool.activatePermanent(2);
        vm.stopPrank();
        assertEq(tool.weight(first), weight1);
        assertEq(tool.weight(second), weight2);
        (address receiver, uint256 due) = tool.backed().royaltyInfo(first, 1 ether);
        assertEq(receiver, creatorWallet);
        assertEq(due, 0.025 ether);
        (receiver, due) = tool.permanent().royaltyInfo(second, 1 ether);
        assertEq(receiver, creatorWallet);
        assertEq(due, 0.025 ether);
        assertEq(tool.backed().ownerOf(first), bob);
        assertEq(tool.permanent().ownerOf(second), bob);
        assertEq(ERC20(token).balanceOf(address(tool)), COINS);
    }

    function test_pythsOwnNumberDeliversARandomSale() public onFork {
        KraktDrop.Sale memory sale;
        (sale.price, sale.packSize, sale.random, sale.payout) = (0.01 ether, 1, true, creatorWallet);
        vm.prank(creator);
        (KraktDrop drop, KraktCollection art) = d.dropFactory.launch(_settings(), sale);
        uint256 fee = drop.orderFee(10);
        vm.recordLogs();
        vm.prank(bob);
        drop.buy{value: 0.1 ether + fee}(10);
        _reveal(_userNumber(address(drop)));
        assertEq(art.balanceOf(bob), 10);
        assertEq(drop.earned(), 0.1 ether);
    }
}
