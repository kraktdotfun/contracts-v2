// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWeth9} from "../../../src/libraries/V3PoolDiscovery.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {KraktNftMarket} from "../../../src/nft/KraktNftMarket.sol";
import {CoinNftBase} from "./Nfts.t.sol";

/// @dev NFT offers in WETH on a fork of Ink. Skipped without `INK_RPC`.
contract NftMarketCoinsForkTest is CoinNftBase {
    address private buyer = makeAddr("nft buyer");

    function setUp() public override {
        if (bytes(vm.envOr("INK_RPC", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        super.setUp();
    }

    /// @dev Ink's own WETH and the real vault, as deployed.
    function test_anOfferInWethIsAcceptedOnTheRealDeployment() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("BID", address(0), _undoable(), 10_000);
        _get(token, nfts, alice, 1);
        uint256 id = _firstOf(art, alice);
        KraktNftMarket market = d.nftMarket;
        assertEq(market.weth(), INK_WETH);
        vm.deal(buyer, 1 ether);
        vm.startPrank(buyer);
        IWeth9(INK_WETH).deposit{value: 1 ether}();
        IERC20(INK_WETH).approve(address(market), 1 ether);
        market.offer(address(art), type(uint256).max, INK_WETH, 1 ether, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        (uint256 vaultBefore, uint256 sellerBefore) = (address(d.ledger).balance, alice.balance);
        vm.startPrank(alice);
        art.approve(address(market), id);
        market.acceptOffer(address(art), id, true, buyer, INK_WETH, 1 ether);
        vm.stopPrank();
        assertEq(art.ownerOf(id), buyer);
        assertEq(alice.balance - sellerBefore, 0.94 ether);
        assertEq(address(d.ledger).balance - vaultBefore, 0.01 ether);
        assertEq(address(market).balance, 0);
    }
}
