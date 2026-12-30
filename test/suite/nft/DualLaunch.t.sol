// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktDualNft} from "../../../src/nft/KraktDualNft.sol";
import {KraktDualProjectModule} from "../../../src/nft/KraktDualProjectModule.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {RewardBase} from "../../../src/tokens/RewardBase.sol";
import {CoinNftBase} from "./Nfts.t.sol";

/// @dev Runs against the V2 factory, Project fee module, router and Uniswap pool.
/// Uses the deployment script and the ordinary V2 coin. The fixture opens launches as the owner.
abstract contract DualLaunchBase is CoinNftBase {
    bytes32 internal constant DUAL = TypeIds.DUAL_NFT;
    string internal constant ART = "ipfs://bafybeigdyrzt5sfp7udm7hu76u4mccuo47xxqzunwxk5qryzhqmfu7x6nm/";

    function _assertOpen() internal view {
        (address module,,,, bool restricted, bool enabled,) = d.registry.tokenTypes(DUAL);
        assertEq(module, address(d.dualModule));
        assertTrue(enabled && !restricted);
        assertLe(module.code.length, 24_576, "runtime exceeds the EVM deployment limit");
    }

    /// @dev The rate is fixed at launch. All discretionary fees initially go to the creator's wallet.
    function _dualConfig(address quote, uint16 floorBps) internal view returns (KraktFactory.LaunchConfig memory config) {
        return _policyConfig(quote, floorBps, 2, new uint32[](0), new uint16[](0));
    }

    function _policyConfig(address quote, uint16 floorBps, uint8 mode, uint32[] memory ends, uint16[] memory weights)
        internal view returns (KraktFactory.LaunchConfig memory config)
    {
        address[] memory wallets = new address[](1);
        uint16[] memory shares = new uint16[](1);
        (wallets[0], shares[0]) = (creatorWallet, 10_000);
        bytes memory settings = abi.encode(KraktDualNft.Settings("Art", "ART", ART, 20, COINS, floorBps, mode, ends, weights, 0, address(0)));
        bytes memory data =
            abi.encode(KraktProjectModule.ProjectConfig(10_000, 0, bytes32(0), wallets, shares, [uint16(0), 0, 0], settings));
        uint256 cap = quote == address(0) ? START_CAP : (quote == address(quote18) ? 2_800 ether : 2_800e6);
        config = _cfgFor(quote, cap, 300, data);
        config.typeId = DUAL;
    }

    function _launchDual(address quote, uint16 floorBps) internal returns (address token, KraktDualNft tool) {
        token = _launch(creator, "DUAL", _dualConfig(quote, floorBps));
        KraktDualProjectModule project = KraktDualProjectModule(payable(d.marketCore.market(token).module));
        tool = KraktDualNft(payable(project.tools(2)));
        assertEq(project.manager(), creator);
        assertEq(project.nftFeeBps(), floorBps);
        assertTrue(tool.fundingFixed());
        _pastLaunchLimits();
    }

    function _request(address token, KraktDualNft tool, address buyer) internal {
        uint256 fee = tool.orderFee(1);
        vm.startPrank(buyer);
        ERC20(token).approve(address(tool), COINS);
        tool.order{value: fee}(1);
        vm.stopPrank();
    }
}

/// @dev Launch on the deployment exactly as the script leaves it, without the switches of the shared fixture.
contract DualRolloutTest is DualLaunchBase {
    function _turnOnOptionalFeatures() internal override {}

    function _usesFeeDistribution() internal pure override returns (bool) {
        return true;
    }

    function test_anyoneCanLaunchDualRightAfterTheDeploy() public {
        assertFalse(d.factory.launchesPaused());
        (address module,, uint8 mask,, bool restricted, bool enabled, address deployer) = d.registry.tokenTypes(DUAL);
        assertTrue(enabled && !restricted);
        assertEq(module, address(d.dualModule));
        assertEq(mask, 14);
        assertEq(deployer, address(d.marketTokens));
        address token = _launch(creator, "DUAL", _dualConfig(address(0), 50));
        _pastLaunchLimits();
        KraktDualNft tool = KraktDualNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        _buy(token, alice, 0.5 ether);
        _request(token, tool, alice);
        entropy.deliver(1, keccak256("first"));
        vm.startPrank(alice);
        uint256 id = tool.activateBacked(1);
        uint256 upgraded = tool.upgrade(id);
        vm.stopPrank();
        assertEq(tool.permanent().ownerOf(upgraded), alice);
        _assertOpen();
    }
}

contract DualLaunchTest is DualLaunchBase {
    function setUp() public override {
        super.setUp();
        _assertOpen();
    }

    function test_factoryEqualUsesNoTierOrPermanentBoost() public {
        _checkPolicyLaunch(0, new uint32[](0), new uint16[](0));
    }

    function test_factoryRarityUsesTheRevealedArtworkBeforeEitherEditionExists() public {
        uint32[] memory ends = new uint32[](3);
        uint16[] memory weights = new uint16[](3);
        (ends[0], ends[1], ends[2]) = (10, 17, 20);
        (weights[0], weights[1], weights[2]) = (2, 4, 9);
        _checkPolicyLaunch(1, ends, weights);
    }

    function _checkPolicyLaunch(uint8 mode, uint32[] memory ends, uint16[] memory weights) private {
        address token = _launch(creator, "DUAL", _policyConfig(address(0), 150, mode, ends, weights));
        KraktDualProjectModule project = KraktDualProjectModule(payable(d.marketCore.market(token).module));
        KraktDualNft tool = KraktDualNft(payable(project.tools(2)));
        assertEq(tool.rewardMode(), mode);
        assertEq(project.manager(), creator);
        assertTrue(tool.fundingFixed());
        _pastLaunchLimits();
        _buy(token, alice, 0.5 ether);
        _request(token, tool, alice);
        entropy.deliver(1, keccak256("preview tier"));
        (,, uint32 art) = tool.previews(1);
        (uint8 tier, uint8 w, uint8 p) = tool.artworkRewards(art);
        assertEq(tier, mode == 0 ? 0 : art <= 10 ? 1 : art <= 17 ? 2 : 3);
        assertEq(w, mode == 0 ? 2 : weights[tier - 1]);
        assertEq(p, w);
        assertEq(tool.totalWeight(), 0);
        vm.prank(creator);
        project.setFee(150);
        vm.startPrank(alice);
        uint256 id = tool.activateBacked(1);
        assertEq(tool.weight(id), w);
        uint256 next = tool.upgrade(id);
        vm.stopPrank();
        assertEq(tool.permanent().artOf(next), art);
        assertEq(tool.weight(next), p);
        assertEq(tool.totalWeight(), p);
        assertTrue(tool.fundingFixed());
        assertEq(tool.rewardMode(), mode);
    }

    function test_creatorFeeChangeDoesNotChangeEitherEditionRoyalty() public {
        KraktFactory.LaunchConfig memory config = _dualConfig(address(0), 150);
        KraktProjectModule.ProjectConfig memory cfg = abi.decode(config.moduleConfig, (KraktProjectModule.ProjectConfig));
        KraktDualNft.Settings memory settings = abi.decode(cfg.nfts, (KraktDualNft.Settings));
        settings.royaltyBps = 500;
        settings.royaltyReceiver = bob;
        cfg.nfts = abi.encode(settings);
        config.moduleConfig = abi.encode(cfg);

        address token = _launch(creator, "DUAL", config);
        KraktDualProjectModule project = KraktDualProjectModule(payable(d.marketCore.market(token).module));
        KraktDualNft tool = KraktDualNft(payable(project.tools(2)));
        vm.prank(creator);
        project.setFee(150);
        (address wallet, uint256 amount) = tool.backed().royaltyInfo(1, 1 ether);
        assertEq(wallet, bob);
        assertEq(amount, 0.05 ether);
        (wallet, amount) = tool.permanent().royaltyInfo(2, 1 ether);
        assertEq(wallet, bob);
        assertEq(amount, 0.05 ether);
        assertEq(tool.nftFeeBps(), 150);
        assertTrue(tool.fundingFixed());
    }

    function test_revealReadyAtLaunchWithoutRenouncing() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        uint256 bought = _buy(token, alice, 0.5 ether);
        _request(token, tool, alice);
        assertEq(entropy.last(), 1);
        assertEq(ERC20(token).balanceOf(alice), bought - COINS);
        KraktProjectModule project = KraktProjectModule(payable(d.marketCore.market(token).module));
        assertEq(project.manager(), creator);
        vm.prank(creator);
        project.setFee(150);
        entropy.deliver(1, keccak256("pending"));
        vm.prank(alice);
        tool.activatePermanent(1);
        assertTrue(tool.fundingFixed());
        assertEq(project.manager(), creator);
    }

    function test_pendingRevealDoesNotBlockTradingAndUpgradeBurnsTheReserve() public {
        (address token, KraktDualNft tool) = _launchDual(address(0), 150);
        assertTrue(RewardBase(token).rewardExcluded(address(tool)));
        uint256 bought = _buy(token, alice, 0.5 ether);
        assertGt(bought, COINS);
        assertEq(entropy.last(), 0);
        _request(token, tool, alice);
        assertEq(entropy.last(), 1);
        assertEq(ERC20(token).balanceOf(address(tool)), COINS);
        assertEq(tool.totalWeight(), 0);

        _next();
        assertGt(_sell(token, alice, bought - COINS), 0);
        assertEq(ERC20(token).balanceOf(alice), 0);
        _next();
        assertGt(_buy(token, bob, 0.1 ether), 0);
        assertEq(entropy.last(), 1);
        entropy.deliver(1, keccak256("preview"));
        assertEq(tool.totalWeight(), 0);
        uint256 supply = ERC20(token).totalSupply();
        vm.prank(alice);
        uint256 id = tool.activateBacked(1);
        assertEq(ERC20(token).totalSupply(), supply);
        assertEq(ERC20(token).balanceOf(address(tool)), COINS);

        IERC721 backed = IERC721(address(tool.backed()));
        vm.prank(alice);
        backed.transferFrom(alice, bob, id);
        vm.prank(bob);
        uint256 nextId = tool.upgrade(id);
        assertEq(IERC721(address(tool.permanent())).ownerOf(nextId), bob);
        vm.expectRevert();
        backed.ownerOf(id);
        assertEq(ERC20(token).totalSupply(), supply - COINS);
        assertEq(ERC20(token).balanceOf(address(tool)), 0);
        assertEq(entropy.last(), 1);
    }

    function test_tradesFundBothWeightsInNativeCoin() public {
        _checkTradeFunding(address(0), 0.5 ether, 5 ether);
    }

    function test_tradesFundBothWeightsInSixDecimalQuote() public {
        _checkTradeFunding(address(quote6), 100e6, 1_000e6);
    }

    function test_stockQuoteFundsBothDualEditionsWithoutAStockType() public {
        // A tokenized stock is an allowlisted ERC-20 quote, just like any other Q18 asset.
        _checkTradeFunding(address(quote18), 100 ether, 1_000 ether);
    }

    function _checkTradeFunding(address quote, uint256 purchase, uint256 trade) private {
        (address token, KraktDualNft tool) = _launchDual(quote, 150);
        assertGt(_buy(token, alice, purchase), COINS);
        _next();
        assertGt(_buy(token, bob, purchase), COINS);
        _request(token, tool, alice);
        _request(token, tool, bob);
        entropy.deliver(1, keccak256("one"));
        entropy.deliver(2, keccak256("two"));
        vm.prank(alice);
        uint256 a = tool.activateBacked(1);
        vm.prank(bob);
        uint256 b = tool.activatePermanent(2);
        assertEq(ERC20(token).balanceOf(address(tool)), COINS);
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY - COINS);

        // No direct funding or manual sync. V2 swaps must deliver the fees and start the stream.
        uint256 before = _quoteBalance(quote, address(tool));
        for (uint256 i; i < 10; ++i) {
            _next();
            uint256 bought = _buy(token, carol, trade);
            _next();
            _sell(token, carol, bought);
        }
        assertEq(entropy.last(), 2);
        uint256 held = _quoteBalance(quote, address(tool));
        assertGt(held, before);
        (uint256 perSecond,) = tool.stream();
        assertGt(perSecond, 0);
        _skip(8 days);
        uint256 backedOwed = tool.claimable(a);
        uint256 permanentOwed = tool.claimable(b);
        assertGt(backedOwed, 0);
        assertApproxEqAbs(backedOwed * 3, permanentOwed * 2, 3);
        assertLe(backedOwed + permanentOwed, held);

        uint256 balance = ERC20(token).balanceOf(alice);
        vm.prank(alice);
        uint256 returned = tool.redeem(a);
        assertEq(returned, uint256(COINS) * 98 / 100);
        assertEq(ERC20(token).balanceOf(alice), balance + returned);
        assertEq(ERC20(token).totalSupply(), TOTAL_SUPPLY - 2 * uint256(COINS) + returned);
        assertEq(tool.claimable(b), permanentOwed);
        if (quote == address(quote18)) {
            uint256 prior = quote18.balanceOf(bob);
            vm.prank(bob);
            assertEq(tool.claim(b, bob), permanentOwed);
            assertEq(quote18.balanceOf(bob) - prior, permanentOwed);
        }
    }

    /// @dev Run with --isolate -vv. The two fixtures use the same coin implementation, pool,
    /// transaction sizes, fee split and inactive collections. Approvals are outside the measurements.
    function test_gasStandardCoinNft() public {
        (address token, KraktCoinNft nfts,) = _launchNft("DUAL", address(0), _undoable(), 5_000);
        _measureSwaps(token);
        _get(token, nfts, alice, 2);
        _measureActiveSwaps(token);
    }

    function test_gasDualActivation() public {
        (address token, KraktDualNft nfts) = _launchDual(address(0), 150);
        _measureSwaps(token);
        uint256 price = nfts.orderFee(2);
        vm.startPrank(alice);
        ERC20(token).approve(address(nfts), 2 * uint256(COINS));
        nfts.order{value: price}(2);
        emit log_named_uint("Reserve two with mock oracle", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        entropy.deliver(entropy.last(), keccak256("gas"));
        vm.startPrank(alice);
        uint256 id = nfts.activateBacked(1);
        emit log_named_uint("Activate backed", vm.lastCallGas().gasTotalUsed);
        nfts.activatePermanent(2);
        emit log_named_uint("Activate permanent", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        _measureActiveSwaps(token);
        vm.prank(alice);
        nfts.upgrade(id);
        emit log_named_uint("Upgrade after trading", vm.lastCallGas().gasTotalUsed);
    }

    // Capture both cheap turns and the more expensive automatic payout / stream jobs.
    function _measureActiveSwaps(address token) private {
        uint64 requests = entropy.last();
        uint256 buys;
        uint256 sells;
        uint256 peak;
        vm.prank(bob);
        ERC20(token).approve(address(d.router), type(uint256).max);
        for (uint256 i; i < 12; ++i) {
            _next();
            vm.prank(bob);
            (, uint256 bought) = d.router.buyExactInput{value: 0.5 ether}(token, 0.5 ether, 1, bob, block.timestamp, address(0));
            uint256 gas = vm.lastCallGas().gasTotalUsed;
            buys += gas;
            if (gas > peak) peak = gas;
            _next();
            vm.prank(bob);
            d.router.sellExactInput(token, bought, 1, bob, block.timestamp);
            gas = vm.lastCallGas().gasTotalUsed;
            sells += gas;
            if (gas > peak) peak = gas;
        }
        assertEq(entropy.last(), requests);
        emit log_named_uint("Mean of 12 active buys", buys / 12);
        emit log_named_uint("Mean of 12 active sells", sells / 12);
        emit log_named_uint("Highest of 24 active trades", peak);
    }

    function _measureSwaps(address token) private {
        vm.prank(alice);
        (, uint256 bought) = d.router.buyExactInput{value: 0.5 ether}(token, 0.5 ether, 1, alice, block.timestamp, address(0));
        emit log_named_uint("First router buy", vm.lastCallGas().gasTotalUsed);
        assertGt(bought, COINS);
        _next();
        vm.startPrank(alice);
        ERC20(token).approve(address(d.router), type(uint256).max);
        (, uint256 received) = d.router.sellExactInput(token, bought / 2, 1, alice, block.timestamp);
        emit log_named_uint("First router sell", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        assertGt(received, 0);
        assertEq(entropy.last(), 0);
    }
}
