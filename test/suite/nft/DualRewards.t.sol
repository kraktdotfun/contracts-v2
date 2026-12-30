// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {KraktMarket} from "../../../src/core/KraktMarket.sol";
import {Types} from "../../../src/libraries/Types.sol";
import {KraktDualNft} from "../../../src/nft/KraktDualNft.sol";
import {IEntropy} from "../../../src/project/EntropyUser.sol";
import {RewardStream} from "../../../src/project/RewardStream.sol";

contract DualRewardAsset is ERC20, ERC20Burnable {
    bool private _offline;
    mapping(address => bool) public optedOut;
    error Offline();

    constructor() ERC20("Test asset", "ASSET") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function leaveRewards() external {
        optedOut[msg.sender] = true;
    }

    function setOffline(bool offline) external {
        _offline = offline;
    }

    function balanceOf(address account) public view override returns (uint256) {
        if (_offline) revert Offline();
        return super.balanceOf(account);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (_offline) revert Offline();
        return super.transfer(to, amount);
    }
}

/// @dev Isolates the real dual controller and RewardStream from trading and provider fees.
/// The fixture acts as a fixed project module, market registry and asynchronous entropy service.
contract DualRewardsTest is Test, IEntropy {
    uint128 private constant UNIT = 100_000 ether;
    // 30 quote units per second divides exactly among 2, 3, 4, 5 and 6 shares over a full day.
    uint256 private constant DAY = 30 * 1 days;
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant CAROL = address(0xCA201);

    DualRewardAsset private coin;
    DualRewardAsset private quote;
    KraktDualNft private tool;
    uint64 private sequence;
    uint32 public nftRewardDuration = 7 days;

    function setUp() public {
        _setupPolicy(20, 2, new uint32[](0), new uint16[](0));
    }

    function _setupPolicy(uint32 supply, uint8 mode, uint32[] memory ends, uint16[] memory weights) private {
        coin = new DualRewardAsset();
        quote = new DualRewardAsset();
        KraktDualNft implementation = new KraktDualNft(KraktMarket(address(this)), this);
        bytes memory args = abi.encode(address(coin), address(quote), address(this), uint256(1));
        tool = KraktDualNft(payable(Clones.cloneWithImmutableArgs(address(implementation), args)));
        tool.initialize(abi.encode(KraktDualNft.Settings("Dragons", "DRGN", "ipfs://art/", supply, UNIT, 150, mode, ends, weights, 0, address(0))));
        assertTrue(coin.optedOut(address(tool)));
        assertTrue(quote.optedOut(address(tool)));
        assertTrue(tool.fundingFixed());
    }

    function market(address token) external view returns (Types.Market memory m) {
        m.token = token;
        m.module = address(this);
        m.projectFeeBps = 300;
    }

    function nftFeeBps() external pure returns (uint16) {
        return 150;
    }

    function tools(uint256 index) external view returns (address) {
        return index == 2 ? address(tool) : address(0);
    }

    function requestV2(uint32) external payable returns (uint64) {
        return ++sequence;
    }

    function getDefaultProvider() external view returns (address) {
        return address(this);
    }

    function getFeeV2(uint32) external pure returns (uint128) {
        return 0;
    }

    function _preview(address holder) private returns (uint256) {
        coin.mint(holder, UNIT);
        vm.startPrank(holder);
        coin.approve(address(tool), UNIT);
        tool.order(1);
        vm.stopPrank();
        tool._entropyCallback(sequence, address(this), bytes32(uint256(sequence)));
        return tool.lastPreview();
    }

    function _activate(address holder, bool permanent) private returns (uint256) {
        uint256 preview = _preview(holder);
        vm.prank(holder);
        return permanent ? tool.activatePermanent(preview) : tool.activateBacked(preview);
    }

    function _fund(uint256 amount) private {
        quote.mint(address(tool), amount);
        tool.sync();
    }

    function test_durationChangeLeavesActivePayoutAndAppliesAtNextTopUp() public {
        uint256 id = _activate(ALICE, false);
        _fund(7 * DAY);
        (uint256 rate, uint256 end) = tool.stream();
        skip(2 days);
        nftRewardDuration = 1 days;
        assertEq(tool.PERIOD(), 1 days);
        tool.sync();
        (uint256 sameRate, uint256 sameEnd) = tool.stream();
        assertEq(sameRate, rate);
        assertEq(sameEnd, end);
        assertEq(tool.claimable(id), 2 * DAY);
        _fund(DAY);
        (, uint256 nextEnd) = tool.stream();
        assertEq(nextEnd, block.timestamp + 1 days);
        assertEq(tool.claimable(id), 2 * DAY);
        vm.prank(ALICE);
        assertEq(tool.claim(id, ALICE), 2 * DAY);
        skip(1 days);
        vm.prank(ALICE);
        assertEq(tool.claim(id, ALICE), 6 * DAY);
        assertEq(quote.balanceOf(address(tool)), 0);
    }

    function _rarity(uint16 rareWeight) private {
        uint32[] memory ends = new uint32[](2);
        uint16[] memory weights = new uint16[](2);
        (ends[0], ends[1], weights[0], weights[1]) = (1, 2, 2, rareWeight);
        _setupPolicy(2, 1, ends, weights);
    }

    function test_equalPermanentAndBackedPaySameBeforeAndAfterUpgrade() public {
        _setupPolicy(20, 0, new uint32[](0), new uint16[](0));
        uint256 a = _activate(ALICE, false);
        uint256 b = _activate(BOB, true);
        assertTrue(tool.isPermanent(b));
        assertFalse(tool.isPermanent(a));
        assertEq(tool.weight(a), 2);
        assertEq(tool.weight(b), 2);
        _fund(7 * DAY);
        skip(2 days);
        vm.prank(ALICE);
        uint256 c = tool.upgrade(a);
        assertEq(tool.credit(ALICE), DAY);
        assertEq(tool.totalWeight(), 4);
        assertEq(tool.weight(a), 0);
        assertEq(tool.weight(c), 2);
        assertTrue(tool.isPermanent(c));
        vm.startPrank(BOB);
        tool.permanent().transferFrom(BOB, CAROL, b);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.claim(b, BOB);
        vm.stopPrank();
        skip(5 days);
        vm.prank(CAROL);
        assertEq(tool.claim(b, CAROL), 7 * DAY / 2);
        vm.startPrank(ALICE);
        assertEq(tool.claim(c, ALICE), 5 * DAY / 2);
        assertEq(tool.withdrawCredit(ALICE), DAY);
        vm.stopPrank();
        assertEq(quote.balanceOf(address(tool)), 0);
        assertEq(coin.totalSupply(), 0);
    }

    function _bothPreviews() private returns (uint256 common, uint256 rare) {
        uint256 first = _preview(ALICE);
        uint256 second = _preview(ALICE);
        (,, uint32 art) = tool.previews(first);
        (common, rare) = art == 1 ? (first, second) : (second, first);
        (,, uint32 commonArt) = tool.previews(common);
        (,, uint32 rareArt) = tool.previews(rare);
        assertEq(commonArt, 1);
        assertEq(rareArt, 2);
        assertEq(tool.totalWeight(), 0);
    }

    function test_rarityPreviewSurvivesUpgradeAndAccruedCreditIsSeparate() public {
        _rarity(10);
        (uint256 common, uint256 rare) = _bothPreviews();
        (uint8 tier, uint8 w, uint8 afterUpgrade) = tool.artworkRewards(2);
        assertEq(tier, 2);
        assertEq(w, 10);
        assertEq(afterUpgrade, 10);
        vm.startPrank(ALICE);
        uint256 a = tool.activateBacked(rare);
        uint256 b = tool.activatePermanent(common);
        tool.backed().transferFrom(ALICE, BOB, a);
        vm.stopPrank();
        assertEq(tool.weight(a), w);
        assertEq(tool.weight(b), 2);
        assertEq(tool.totalWeight(), 12);
        _fund(7 * DAY);
        skip(3 days);
        vm.prank(BOB);
        uint256 c = tool.upgrade(a);
        assertEq(tool.credit(BOB), 3 * DAY * 5 / 6);
        assertEq(tool.credit(ALICE), 0);
        assertEq(tool.claimable(a), 0);
        assertEq(tool.claimable(c), 0);
        assertEq(tool.permanent().artOf(c), 2);
        assertEq(tool.weight(c), afterUpgrade);
        assertEq(tool.totalWeight(), 12);
        skip(4 days);
        vm.startPrank(BOB);
        assertEq(tool.claim(c, BOB), 4 * DAY * 5 / 6);
        tool.withdrawCredit(BOB);
        vm.stopPrank();
        vm.prank(ALICE);
        assertEq(tool.claim(b, ALICE), 7 * DAY / 6);
        assertEq(quote.balanceOf(BOB), 5 * quote.balanceOf(ALICE));
        assertEq(quote.balanceOf(address(tool)), 0);
        assertEq(coin.totalSupply(), 0);
    }

    function test_rarityReturnExpiryAndRedemptionEachBurnTwoPercentAndKeepArtWeight() public {
        _rarity(3);
        (uint256 common, uint256 rare) = _bothPreviews();
        vm.startPrank(ALICE);
        tool.activatePermanent(common);
        assertEq(tool.returnPreview(rare), UNIT * 98 / 100);
        vm.stopPrank();
        uint256 next = _preview(BOB);
        (,, uint32 art) = tool.previews(next);
        assertEq(art, 2);
        skip(72 hours);
        vm.prank(CAROL);
        assertEq(tool.returnPreview(next), UNIT * 98 / 100);
        assertEq(coin.balanceOf(BOB), UNIT * 98 / 100);
        assertEq(coin.balanceOf(CAROL), 0);
        uint256 id = _activate(CAROL, false);
        assertFalse(tool.isPermanent(id));
        assertEq(tool.weight(id), 3);
        _fund(7 * DAY);
        skip(1 days);
        vm.startPrank(CAROL);
        assertEq(tool.claim(id, CAROL), DAY * 3 / 5);
        skip(1 days);
        assertEq(tool.redeem(id), UNIT * 98 / 100);
        vm.stopPrank();
        assertEq(tool.credit(CAROL), DAY * 3 / 5);
        assertEq(tool.weight(id), 0);
        assertEq(tool.totalWeight(), 2);
        assertEq(coin.totalSupply(), 3 * UNIT * 98 / 100);
        uint256 recycled = _activate(BOB, true);
        assertTrue(recycled > id);
        assertEq(tool.permanent().artOf(recycled), 2);
        assertEq(tool.weight(recycled), 3);
        assertEq(tool.claimable(recycled), 0);
        assertEq(tool.totalWeight(), 5);
    }

    function testFuzz_rarityBudgetAndOwnerCredit(uint16 rawWeight, uint96 rawBudget, uint32 rawDelay) public {
        uint16 shares = uint16(bound(rawWeight, 3, 10));
        uint256 budget = bound(uint256(rawBudget), 1_000, 1e24);
        uint256 delay = bound(uint256(rawDelay), 1, 7 days - 1);
        _rarity(shares);
        (uint256 common, uint256 rare) = _bothPreviews();
        vm.startPrank(ALICE);
        uint256 a = tool.activateBacked(rare);
        uint256 b = tool.activatePermanent(common);
        tool.permanent().transferFrom(ALICE, BOB, b);
        vm.stopPrank();
        _fund(budget);
        skip(delay);
        vm.startPrank(ALICE);
        uint256 c = tool.upgrade(a);
        if (tool.credit(ALICE) != 0) tool.withdrawCredit(ALICE);
        skip(7 days - delay);
        if (tool.claimable(c) != 0) tool.claim(c, ALICE);
        vm.stopPrank();
        vm.prank(BOB);
        tool.claim(b, BOB);
        uint256 residue = quote.balanceOf(address(tool));
        assertEq(quote.balanceOf(ALICE) + quote.balanceOf(BOB) + residue, budget);
        assertApproxEqAbs(quote.balanceOf(ALICE), budget * shares / (shares + 2), 2);
        assertLe(residue, 3);
    }

    function test_transferCarriesAccrualAndUpgradeChangesOnlyFutureWeight() public {
        uint256 a = _activate(ALICE, false);
        uint256 b = _activate(BOB, true);
        _fund(7 * DAY);
        skip(2 days);
        assertEq(tool.claimable(a), 2 * DAY * 2 / 5);
        assertEq(tool.claimable(b), 2 * DAY * 3 / 5);
        vm.startPrank(ALICE);
        tool.backed().transferFrom(ALICE, CAROL, a);
        vm.expectRevert(KraktDualNft.NotOwner.selector);
        tool.claim(a, ALICE);
        vm.stopPrank();

        skip(1 days);
        vm.prank(CAROL);
        uint256 replacement = tool.upgrade(a);
        assertEq(tool.totalWeight(), 6);
        assertEq(tool.credit(ALICE), 0);
        assertEq(tool.credit(CAROL), 3 * DAY * 2 / 5);
        assertEq(tool.claimable(a), 0);
        assertEq(tool.claimable(replacement), 0);
        assertEq(tool.claimable(b), 3 * DAY * 3 / 5);

        // The replacement can move. The old NFT's credit stays with the owner at the upgrade.
        vm.startPrank(CAROL);
        tool.permanent().transferFrom(CAROL, ALICE, replacement);
        vm.stopPrank();
        skip(4 days);
        vm.prank(ALICE);
        assertEq(tool.claim(replacement, ALICE), 2 * DAY);
        vm.prank(BOB);
        assertEq(tool.claim(b, BOB), 3 * DAY * 3 / 5 + 2 * DAY);
        vm.prank(CAROL);
        assertEq(tool.withdrawCredit(CAROL), 3 * DAY * 2 / 5);
        vm.prank(CAROL);
        vm.expectRevert(RewardStream.NothingToClaim.selector);
        tool.withdrawCredit(CAROL);
        assertEq(quote.balanceOf(address(tool)), 0);
    }

    function test_quoteOutageCannotTrapBackingOrDestroyEarnedCredit() public {
        uint256 a = _activate(ALICE, false);
        uint256 b = _activate(BOB, false);
        _fund(7 * DAY);
        skip(2 days);
        quote.setOffline(true);
        vm.expectRevert(DualRewardAsset.Offline.selector);
        tool.sync();
        assertEq(tool.claimable(a), DAY);
        vm.startPrank(ALICE);
        vm.expectRevert(DualRewardAsset.Offline.selector);
        tool.claim(a, ALICE);
        assertEq(tool.redeem(a), UNIT * 98 / 100);
        assertEq(coin.balanceOf(ALICE), UNIT * 98 / 100);
        vm.expectRevert(DualRewardAsset.Offline.selector);
        tool.withdrawCredit(ALICE);
        vm.stopPrank();
        vm.prank(BOB);
        uint256 next = tool.upgrade(b);
        assertEq(tool.credit(ALICE), DAY);
        assertEq(tool.credit(BOB), DAY);
        assertEq(coin.balanceOf(address(tool)), 0);
        skip(5 days);
        assertEq(tool.claimable(next), 5 * DAY);
        quote.setOffline(false);
        vm.prank(ALICE);
        tool.withdrawCredit(ALICE);
        vm.startPrank(BOB);
        tool.withdrawCredit(BOB);
        tool.claim(next, BOB);
        vm.stopPrank();
        assertEq(quote.balanceOf(ALICE), DAY);
        assertEq(quote.balanceOf(BOB), 6 * DAY);
        assertEq(quote.balanceOf(address(tool)), 0);
    }

    function test_previewsEarnNothingAndLastExitPausesStreamUntilActivation() public {
        _fund(7 * DAY);
        uint256 preview = _preview(ALICE);
        skip(1 days);
        assertEq(tool.totalWeight(), 0);
        assertEq(tool.waiting(), 7 * DAY);
        assertFalse(tool.hasWork());
        vm.prank(ALICE);
        uint256 a = tool.activateBacked(preview);
        assertEq(tool.claimable(a), 0);
        skip(2 days);
        vm.prank(ALICE);
        tool.redeem(a);
        assertEq(tool.credit(ALICE), 2 * DAY);
        assertEq(tool.totalWeight(), 0);
        skip(11 days);
        tool.sync();
        vm.prank(ALICE);
        tool.withdrawCredit(ALICE);
        uint256 b = _activate(BOB, true);
        assertEq(tool.claimable(b), 0);
        skip(1 days);
        assertEq(tool.claimable(b), DAY);
        skip(4 days);
        vm.prank(BOB);
        assertEq(tool.claim(b, BOB), 5 * DAY);
        assertEq(quote.balanceOf(address(tool)), 0);
    }

    function testFuzz_oneMidstreamUpgradeLeavesAtMostThreeBaseUnits(uint96 rawBudget, uint32 rawDelay) public {
        uint256 budget = bound(uint256(rawBudget), 1_000, 1e24);
        uint256 delay = bound(uint256(rawDelay), 1, 7 days - 1);
        uint256 a = _activate(ALICE, false);
        uint256 b = _activate(BOB, true);
        _fund(budget);
        skip(delay);
        vm.startPrank(ALICE);
        uint256 next = tool.upgrade(a);
        if (tool.credit(ALICE) != 0) tool.withdrawCredit(ALICE);
        skip(7 days - delay);
        if (tool.claimable(next) != 0) tool.claim(next, ALICE);
        vm.stopPrank();
        vm.prank(BOB);
        tool.claim(b, BOB);
        uint256 residue = quote.balanceOf(address(tool));
        assertEq(quote.balanceOf(ALICE) + quote.balanceOf(BOB) + residue, budget);
        assertLe(residue, 3);
        assertEq(tool.waiting(), 0);
    }
}
