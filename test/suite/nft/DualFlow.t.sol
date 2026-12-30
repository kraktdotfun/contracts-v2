// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktDualEdition} from "../../../src/nft/KraktDualEdition.sol";
import {KraktDualNft} from "../../../src/nft/KraktDualNft.sol";
import {OrderQueue} from "../../../src/nft/OrderQueue.sol";
import {EntropyUser, IEntropy} from "../../../src/project/EntropyUser.sol";
import {ToolClone} from "../../../src/project/PoolTool.sol";

contract DualFlowCoin is ERC20, ERC20Burnable {
    constructor(address holder) ERC20("Coin", "COIN") {
        _mint(holder, Types.TOTAL_SUPPLY);
    }
    function leaveRewards() external {}
}

contract DualFlowTest is Test {
    uint128 private constant UNIT = 100_000 ether;
    uint256 private constant REFUND = 98_000 ether;
    uint128 private constant COST = 11;
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant OPERATOR = address(0x12345);
    string private constant FOLDER = "ipfs://bafybeigdyrzt5sfp7udm7hu76u4mccuo47xxqzunwxk5qryzhqmfu7x6nm/";
    KraktDualNft private implementation;
    KraktDualNft private tool;
    KraktDualEdition private backed;
    KraktDualEdition private permanent;
    DualFlowCoin private coin;
    uint64 private nonce;
    mapping(uint64 => uint32) private budgets;
    uint16 public nftFeeBps = 150;
    uint32 public nftRewardDuration = 7 days;
    uint16 private fee = 300;
    bool private wrongTool;

    function setUp() public {
        implementation = new KraktDualNft(KraktMarket(address(this)), IEntropy(address(this)));
        coin = new DualFlowCoin(ALICE);
        vm.deal(ALICE, 1 ether);
        vm.deal(BOB, 1 ether);
        vm.prank(ALICE);
        coin.transfer(BOB, 100 * uint256(UNIT));
        _launch(20);
    }

    function _clone() private returns (KraktDualNft) {
        return KraktDualNft(
            payable(Clones.cloneWithImmutableArgs(
                    address(implementation), abi.encode(address(coin), address(0), address(this), uint256(1))
                ))
        );
    }

    function _launch(uint32 supply) private {
        tool = _clone();
        tool.initialize(abi.encode(KraktDualNft.Settings("Dragons", "DRG", FOLDER, supply, UNIT, 150, 2, new uint32[](0), new uint16[](0), 0, address(0))));
        backed = tool.backed();
        permanent = tool.permanent();
        vm.prank(ALICE);
        coin.approve(address(tool), type(uint256).max);
        vm.prank(BOB);
        coin.approve(address(tool), type(uint256).max);
    }

    function _policy(uint8 mode, uint32[] memory ends, uint16[] memory weights) private pure returns (bytes memory) {
        return abi.encode(KraktDualNft.Settings("Dragons", "DRG", FOLDER, 20, UNIT, 150, mode, ends, weights, 0, address(0)));
    }

    function _rejectPolicy(uint8 mode, uint32[] memory ends, uint16[] memory weights) private {
        KraktDualNft fresh = _clone();
        vm.expectRevert(KraktDualNft.InvalidRewardPolicy.selector);
        fresh.initialize(_policy(mode, ends, weights));
    }

    function test_onlyRarityAcceptsTiersAndOnlyWithCompleteValidRanges() public {
        _rejectPolicy(3, new uint32[](0), new uint16[](0));
        _rejectPolicy(1, new uint32[](0), new uint16[](0));
        uint32[] memory ends = new uint32[](1);
        uint16[] memory shares = new uint16[](1);
        (ends[0], shares[0]) = (20, 2);
        _rejectPolicy(1, ends, shares);
        ends = new uint32[](2);
        (ends[0], ends[1]) = (15, 20);
        _rejectPolicy(1, ends, shares);
        shares = new uint16[](2);
        (shares[0], shares[1]) = (2, 10);
        _rejectPolicy(0, ends, shares);
        _rejectPolicy(2, ends, shares);
        ends[0] = 0;
        _rejectPolicy(1, ends, shares);
        ends[0] = 20;
        _rejectPolicy(1, ends, shares);
        ends[0] = 21;
        _rejectPolicy(1, ends, shares);
        (ends[0], ends[1]) = (15, 19);
        _rejectPolicy(1, ends, shares);
        ends[1] = 21;
        _rejectPolicy(1, ends, shares);
        ends[1] = 20;
        shares[0] = 1;
        _rejectPolicy(1, ends, shares);
        shares[0] = 3;
        _rejectPolicy(1, ends, shares);
        (shares[0], shares[1]) = (2, 2);
        _rejectPolicy(1, ends, shares);
        shares[1] = 1;
        _rejectPolicy(1, ends, shares);
        shares[1] = 11;
        _rejectPolicy(1, ends, shares);
        ends = new uint32[](9);
        shares = new uint16[](9);
        for (uint32 i; i < 9; ++i) {
            ends[i] = i + 1;
            shares[i] = uint16(i + 2);
        }
        ends[8] = 20;
        _rejectPolicy(1, ends, shares);
    }

    function test_eightTiersCoverUniqueArtAndCannotBeReplaced() public {
        uint32[] memory ends = new uint32[](8);
        uint16[] memory shares = new uint16[](8);
        for (uint32 i; i < 8; ++i) {
            ends[i] = i * 2 + 2;
            shares[i] = uint16(i + 2);
        }
        (ends[7], shares[7]) = (20, 10);
        tool = _clone();
        tool.initialize(_policy(1, ends, shares));
        vm.expectRevert(ToolClone.AlreadyInitialized.selector);
        tool.initialize(_policy(0, new uint32[](0), new uint16[](0)));
        assertEq(tool.rewardMode(), 1);
        (uint32[] memory saved, uint16[] memory weights) = tool.tiers();
        assertEq(abi.encode(saved, weights), abi.encode(ends, shares));
        vm.expectRevert(KraktDualNft.InvalidArtwork.selector);
        tool.artworkRewards(0);
        vm.expectRevert(KraktDualNft.InvalidArtwork.selector);
        tool.artworkRewards(21);
        vm.prank(ALICE);
        coin.approve(address(tool), type(uint256).max);
        uint256 seen;
        uint256 expected;
        for (uint64 draw = 1; draw <= 20; ++draw) {
            vm.prank(ALICE);
            tool.order{value: COST}(1);
            _answer(draw);
            (,, uint32 art) = tool.previews(draw);
            assertEq(seen & (1 << art), 0);
            seen |= 1 << art;
            (uint8 tier, uint8 w, uint8 p) = tool.artworkRewards(art);
            assertEq(tier, art > 14 ? 8 : (art + 1) / 2);
            assertEq(w, shares[tier - 1]);
            assertEq(p, w);
            bool burn = draw % 2 == 0;
            vm.prank(ALICE);
            uint256 id = burn ? tool.activatePermanent(draw) : tool.activateBacked(draw);
            assertEq(tool.isPermanent(id), burn);
            assertEq(tool.weight(id), w);
            expected += w;
            assertEq(tool.totalWeight(), expected);
        }
        assertEq(seen, (1 << 21) - 2);
        assertEq(tool.available(), 0);
        assertEq(tool.previewCount(), 0);
        assertEq(coin.balanceOf(address(tool)), 10 * UNIT);
    }

    // Local fixtures for the V2 market, project and gas-limited Pyth callbacks.
    function market(address token) external view returns (Types.Market memory m) {
        m.token = token;
        m.module = address(this);
        m.projectFeeBps = fee;
    }

    function tools(uint256 index) external view returns (address) {
        return index == 2 && !wrongTool ? address(tool) : address(0);
    }

    function getDefaultProvider() external view returns (address) {
        return address(this);
    }

    function getFeeV2(uint32) external pure returns (uint128) {
        return COST;
    }

    function requestV2(uint32 gasLimit) external payable returns (uint64) {
        require(msg.value == COST);
        budgets[++nonce] = gasLimit;
        return nonce;
    }

    function _answer(uint64 n) private {
        tool._entropyCallback{gas: budgets[n]}(n, address(this), keccak256(abi.encode(n)));
    }

    function _order(address who, uint256 amount) private returns (bytes32) {
        vm.prank(who);
        return tool.order{value: COST}(amount);
    }

    function _reveal(uint256 n) private {
        _order(ALICE, n);
        _answer(nonce);
    }

    function _checkInventory() private view {
        uint256 b = backed.totalSupply();
        uint256 p = permanent.totalSupply();
        assertEq(uint256(tool.available()) + tool.deferred() + tool.previewCount() + b + p, tool.maxSupply());
        assertLe(tool.promised(), tool.available());
        assertEq(coin.balanceOf(address(tool)), (tool.promised() + tool.previewCount() + b) * UNIT);
        assertEq(tool.totalWeight(), 2 * b + 3 * p);
    }

    function _royaltySettings(uint16 bps, address receiver) private pure returns (bytes memory) {
        return abi.encode(
            KraktDualNft.Settings("Resale", "RSL", FOLDER, 20, UNIT, 150, 2, new uint32[](0), new uint16[](0), bps, receiver)
        );
    }

    function _enableRoyalty(uint16 bps, address receiver) private {
        tool = _clone();
        tool.initialize(_royaltySettings(bps, receiver));
        backed = tool.backed();
        permanent = tool.permanent();
        vm.prank(ALICE);
        coin.approve(address(tool), type(uint256).max);
    }

    function _assertRoyalty(KraktDualEdition edition, uint256 id, uint256 price, address wallet, uint256 amount) private view {
        (address receiver, uint256 owed) = edition.royaltyInfo(id, price);
        assertEq(receiver, wallet);
        assertEq(owed, amount);
    }

    function test_royaltyDefaultsOffAndBothEditionsAdvertiseERC2981() public view {
        assertEq(tool.royaltyBps(), 0);
        assertEq(tool.royaltyReceiver(), address(0));
        for (uint256 i; i < 2; ++i) {
            KraktDualEdition edition = i == 0 ? backed : permanent;
            assertTrue(edition.supportsInterface(0x2a55205a));
            assertTrue(edition.supportsInterface(0x80ac58cd));
            assertTrue(edition.supportsInterface(0x5b5e139f));
            assertTrue(edition.supportsInterface(0x01ffc9a7));
            assertFalse(edition.supportsInterface(0xffffffff));
            _assertRoyalty(edition, 0, type(uint256).max, address(0), 0);
        }
    }

    function test_royaltyRejectsExcessAndInconsistentReceiver() public {
        KraktDualNft fresh = _clone();
        vm.expectRevert(KraktDualNft.InvalidRoyalty.selector);
        fresh.initialize(_royaltySettings(1_001, ALICE));
        vm.expectRevert(KraktDualNft.InvalidRoyalty.selector);
        fresh.initialize(_royaltySettings(1, address(0)));
        vm.expectRevert(KraktDualNft.InvalidRoyalty.selector);
        fresh.initialize(_royaltySettings(0, BOB));
    }

    function test_royaltyCapAndRoundingAreIdenticalForBothEditions() public {
        _enableRoyalty(1_000, BOB);
        assertEq(tool.royaltyBps(), 1_000);
        assertEq(tool.royaltyReceiver(), BOB);
        for (uint256 i; i < 2; ++i) {
            KraktDualEdition edition = i == 0 ? backed : permanent;
            _assertRoyalty(edition, 17, 0, BOB, 0);
            _assertRoyalty(edition, 17, 9, BOB, 0);
            _assertRoyalty(edition, 17, 19, BOB, 1);
            _assertRoyalty(edition, 17, type(uint256).max, BOB, type(uint256).max / 10);
        }
    }

    function test_fixedRoyaltySurvivesTransferAndUpgradeWithoutTakingBackingOrReturns() public {
        _enableRoyalty(375, OPERATOR);
        vm.expectRevert(ToolClone.AlreadyInitialized.selector);
        tool.initialize(_royaltySettings(500, BOB));
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        backed.initialize("New", "NEW", false, 500, BOB);
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        permanent.initialize("New", "NEW", true, 500, BOB);

        uint256 supply = coin.totalSupply();
        _reveal(4);
        vm.startPrank(ALICE);
        uint256 a = tool.activateBacked(1);
        uint256 b = tool.activatePermanent(2);
        uint256 c = tool.activateBacked(3);
        backed.transferFrom(ALICE, BOB, a);
        assertEq(tool.returnPreview(4), REFUND);
        assertEq(tool.redeem(c), REFUND);
        vm.stopPrank();
        _assertRoyalty(backed, a, 100 ether, OPERATOR, 3.75 ether);
        _assertRoyalty(permanent, b, 100e6, OPERATOR, 3_750_000);
        _checkInventory();

        vm.prank(BOB);
        uint256 replacement = tool.upgrade(a);
        _assertRoyalty(permanent, replacement, 100 ether, OPERATOR, 3.75 ether);
        assertEq(coin.balanceOf(OPERATOR), 0);
        assertEq(coin.totalSupply(), supply - 2 * UNIT - 2 * (UNIT - REFUND));
        _checkInventory();
    }

    function testFuzz_bothRoyaltyQuotesUseTheSaleCurrency(uint16 rawBps, uint256 price) public {
        uint16 bps = uint16(bound(rawBps, 1, 1_000));
        _enableRoyalty(bps, BOB);
        uint256 expected = price / 10_000 * bps + (price % 10_000) * bps / 10_000;
        _assertRoyalty(backed, 1, price, BOB, expected);
        _assertRoyalty(permanent, 2, price, BOB, expected);
    }

    function test_previewReservesPreventsDuplicatesAndDoesNotEarn() public {
        uint256 before = coin.balanceOf(ALICE);
        _reveal(10);
        _reveal(10);
        assertEq(coin.balanceOf(ALICE), before - 20 * uint256(UNIT));
        assertEq(tool.totalWeight(), 0);
        assertEq(backed.totalSupply() + permanent.totalSupply(), 0);
        uint256 seen;
        for (uint256 i = 1; i <= 20; ++i) {
            (address holder, uint48 expires, uint32 art) = tool.previews(i);
            assertEq(holder, ALICE);
            assertEq(expires, block.timestamp + 72 hours);
            assertGt(art, 0);
            assertLe(art, 20);
            assertEq(seen & (1 << art), 0);
            seen |= 1 << art;
        }
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        _order(BOB, 1);
        _checkInventory();
    }

    function test_onlyOwnerChoosesAndCannotChooseTwice() public {
        _reveal(2);
        vm.startPrank(BOB);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.activatePermanent(1);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.returnPreview(1);
        vm.stopPrank();
        vm.startPrank(ALICE);
        tool.activateBacked(1);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.activatePermanent(1);
        tool.returnPreview(2);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.returnPreview(2);
        vm.stopPrank();
        _checkInventory();
    }

    function test_expiryReturnsToOriginalWalletEvenWhenCalledByOthers() public {
        uint256 before = coin.balanceOf(ALICE);
        _reveal(1);
        vm.warp(block.timestamp + 72 hours);
        vm.prank(ALICE);
        vm.expectRevert(KraktDualNft.PreviewExpired.selector);
        tool.activateBacked(1);
        vm.prank(BOB);
        assertEq(tool.returnPreview(1), REFUND);
        assertEq(coin.balanceOf(ALICE), before - UNIT + REFUND);
        assertEq(coin.totalSupply(), Types.TOTAL_SUPPLY - UNIT + REFUND);
        _checkInventory();
    }

    function test_upgradeFirstRetiresListingAndKeepsArtAcrossCollections() public {
        _reveal(1);
        vm.startPrank(ALICE);
        uint256 id = tool.activateBacked(1);
        backed.setApprovalForAll(OPERATOR, true);
        string memory uri = backed.tokenURI(id);
        uint32 art = backed.artOf(id);
        uint256 fresh = tool.upgrade(id);
        vm.stopPrank();
        assertGt(fresh, id);
        assertEq(permanent.artOf(fresh), art);
        assertEq(permanent.tokenURI(fresh), uri);
        assertEq(coin.totalSupply(), Types.TOTAL_SUPPLY - UNIT);
        assertEq(permanent.ownerOf(fresh), ALICE);
        assertFalse(permanent.isApprovedForAll(ALICE, OPERATOR));
        vm.prank(OPERATOR);
        vm.expectRevert();
        backed.transferFrom(ALICE, BOB, id);
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, id));
        tool.upgrade(id);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, fresh));
        tool.redeem(fresh);
        vm.stopPrank();
        _checkInventory();
    }

    function test_saleFirstFormerOwnerAndOperatorCannotTouchBacking() public {
        _reveal(1);
        vm.startPrank(ALICE);
        uint256 id = tool.activateBacked(1);
        backed.approve(OPERATOR, id);
        vm.stopPrank();
        vm.startPrank(OPERATOR);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.upgrade(id);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.redeem(id);
        backed.transferFrom(ALICE, BOB, id);
        vm.stopPrank();
        vm.startPrank(ALICE);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.upgrade(id);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.redeem(id);
        vm.stopPrank();
        uint256 before = coin.balanceOf(BOB);
        vm.prank(BOB);
        tool.redeem(id);
        assertEq(coin.balanceOf(BOB), before + REFUND);
        _checkInventory();
    }

    function test_oneArtworkCanReturnButOldIdNeverComesBack() public {
        _launch(1);
        _reveal(1);
        vm.startPrank(ALICE);
        uint256 old = tool.activateBacked(1);
        backed.setApprovalForAll(OPERATOR, true);
        tool.redeem(old);
        vm.stopPrank();
        _reveal(1);
        vm.prank(ALICE);
        uint256 fresh = tool.activateBacked(2);
        assertEq(backed.artOf(fresh), 1);
        assertGt(fresh, old);
        vm.prank(OPERATOR);
        vm.expectRevert();
        backed.transferFrom(ALICE, BOB, old);
        assertEq(backed.ownerOf(fresh), ALICE);
        _checkInventory();
    }

    function test_outOfOrderTimeoutLateAndRepeatedResponses() public {
        uint256 before = coin.balanceOf(ALICE);
        bytes32 first = _order(ALICE, 3);
        bytes32 second = _order(BOB, 2);
        _answer(2);
        assertEq(tool.previewCount(), 0);
        assertEq(tool.promised(), 5);
        vm.expectRevert(OrderQueue.OrderNotOpen.selector);
        tool.callOff(first);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(OrderQueue.OrderNotOpen.selector);
        tool.callOff(second);
        vm.prank(BOB);
        tool.callOff(first);
        _answer(1);
        _answer(2);
        assertEq(tool.previewCount(), 2);
        (address who,,) = tool.previews(1);
        assertEq(who, BOB);
        assertEq(coin.balanceOf(ALICE), before);
        assertEq(coin.totalSupply(), Types.TOTAL_SUPPLY);
        _checkInventory();
    }

    function test_cannotChangeAnOpenDrawByReturningTheOtherArtwork() public {
        _launch(2);
        _reveal(1);
        (,, uint32 original) = tool.previews(1);
        _order(BOB, 1);
        vm.prank(ALICE);
        tool.returnPreview(1);
        tool.release();
        assertEq(tool.deferred(), 1);
        assertEq(tool.orderCapacity(), 0, "queued draw keeps returned art unavailable");
        _checkInventory();
        _answer(2);
        (,, uint32 second) = tool.previews(2);
        assertTrue(original != second);
        assertEq(tool.available(), 0);
        assertEq(tool.orderCapacity(), 1, "next order can release deferred art");
        _reveal(1);
        (,, uint32 third) = tool.previews(3);
        assertEq(original, third);
        _checkInventory();
    }

    function test_immutableInitializationAndGuardedIssuance() public {
        vm.expectRevert(ToolClone.AlreadyInitialized.selector);
        tool.initialize("");
        vm.prank(BOB);
        vm.expectRevert(ToolClone.NotModule.selector);
        tool.initialize("");
        vm.expectRevert(KraktDualEdition.OnlyController.selector);
        backed.issue(ALICE, 1, 1);
        vm.expectRevert(KraktDualEdition.OnlyController.selector);
        permanent.retire(1);
        vm.prank(ALICE);
        vm.expectRevert(EntropyUser.NotEntropy.selector);
        tool._entropyCallback(1, address(this), bytes32(0));
        vm.expectRevert(OrderQueue.InvalidCount.selector);
        _order(ALICE, 11);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(EntropyUser.WrongValue.selector, COST));
        tool.order(1);
        assertEq(nonce, 0);
        _checkInventory();
    }

    function test_cannotAcceptUnsupportedSettings() public {
        KraktDualNft empty = _clone();
        vm.expectRevert(KraktDualNft.InvalidSettings.selector);
        empty.initialize(abi.encode(KraktDualNft.Settings("Test", "T", FOLDER, 0, UNIT, 150, 2, new uint32[](0), new uint16[](0), 0, address(0))));
        vm.expectRevert(KraktDualNft.InvalidSettings.selector);
        empty.initialize(abi.encode(KraktDualNft.Settings("Test", "T", FOLDER, 1, 49, 150, 2, new uint32[](0), new uint16[](0), 0, address(0))));
        vm.expectRevert(KraktDualNft.InvalidSettings.selector);
        empty.initialize(abi.encode(KraktDualNft.Settings("Test", "T", FOLDER, 10_001, UNIT, 150, 2, new uint32[](0), new uint16[](0), 0, address(0))));
        vm.expectRevert(KraktDualNft.InvalidSettings.selector);
        empty.initialize(abi.encode(KraktDualNft.Settings("Test", "T", "https://mutable/", 1, UNIT, 150, 2, new uint32[](0), new uint16[](0), 0, address(0))));
    }

    function test_mismatchedRateOrDestinationBlocksReservations() public {
        nftFeeBps = 149;
        vm.expectRevert(KraktDualNft.FundingNotFixed.selector);
        _order(ALICE, 1);
        nftFeeBps = 150;
        fee = 0;
        vm.expectRevert(KraktDualNft.FundingNotFixed.selector);
        _order(ALICE, 1);
        fee = 300;
        wrongTool = true;
        vm.expectRevert(KraktDualNft.FundingNotFixed.selector);
        _order(ALICE, 1);
        assertEq(nonce, 0);
        _checkInventory();
    }

    function testFuzz_artCoinsAndWeightStayAccountedFor(uint256 actions) public {
        _reveal(10);
        uint256 burned;
        for (uint256 i = 1; i <= 10; ++i) {
            uint256 choice = actions % 5;
            actions /= 5;
            vm.startPrank(ALICE);
            if (choice == 0) {
                tool.returnPreview(i);
                burned += UNIT - REFUND;
            } else if (choice == 1) {
                tool.activatePermanent(i);
                burned += UNIT;
            } else {
                uint256 id = tool.activateBacked(i);
                if (choice == 2) {
                    tool.upgrade(id);
                    burned += UNIT;
                } else if (choice == 3) {
                    tool.redeem(id);
                    burned += UNIT - REFUND;
                }
            }
            vm.stopPrank();
            _checkInventory();
            assertEq(Types.TOTAL_SUPPLY - coin.totalSupply(), burned);
        }
    }

    function test_gasOfOptionalActions() public {
        vm.startPrank(ALICE);
        tool.order{value: COST}(1);
        emit log_named_uint("Order one (stub oracle)", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        _answer(nonce);
        emit log_named_uint("Fulfil one (separate callback)", vm.lastCallGas().gasTotalUsed);
        vm.startPrank(ALICE);
        uint256 id = tool.activateBacked(1);
        emit log_named_uint("Activate backed", vm.lastCallGas().gasTotalUsed);
        tool.upgrade(id);
        emit log_named_uint("Upgrade", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        _checkInventory();
    }
}
