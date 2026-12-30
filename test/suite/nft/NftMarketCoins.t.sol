// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {KraktNftMarket} from "../../../src/nft/KraktNftMarket.sol";
import {CoinNftBase} from "./Nfts.t.sol";

/// @dev The market of a full deployment, with the NFTs of a coin and the real fee vault.
contract NftMarketCoinsTest is CoinNftBase {
    address private buyer = makeAddr("nft buyer");

    function test_aCoinsNftIsSoldAndTheFeeIsDivided() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("SELL", address(0), _undoable(), 10_000);
        _get(token, nfts, alice, 1);
        uint256 id = _firstOf(art, alice);
        KraktNftMarket market = d.nftMarket;
        vm.startPrank(alice);
        art.approve(address(market), id);
        market.list(address(art), id, address(0), 1 ether, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        (uint256 vaultBefore, uint256 sellerBefore, uint256 creatorBefore) = (address(d.ledger).balance, alice.balance, creatorWallet.balance);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        market.buy{value: 1 ether}(address(art), id, address(0), 1 ether);
        assertEq(art.ownerOf(id), buyer);
        assertEq(address(d.ledger).balance - vaultBefore, 0.01 ether);
        assertEq(creatorWallet.balance - creatorBefore, 0.05 ether);
        assertEq(alice.balance - sellerBefore, 0.94 ether);

        // The buyer has everything the NFT gives, also turning it back into its coins.
        vm.prank(buyer);
        assertGt(nfts.undo(id, buyer), 0);
    }

    function test_anNftTurnedBackIntoCoinsIsNoLongerForSale() public {
        (address token, KraktCoinNft nfts, KraktCollection art) = _launchNft("BACK", address(0), _undoable(), 10_000);
        _get(token, nfts, alice, 1);
        uint256 id = _firstOf(art, alice);
        vm.startPrank(alice);
        art.approve(address(d.nftMarket), id);
        d.nftMarket.list(address(art), id, address(0), 1 ether, uint64(block.timestamp + 1 days));
        nfts.undo(id, alice);
        vm.stopPrank();
        assertFalse(d.nftMarket.isOpen(address(art), id));
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        vm.expectRevert(KraktNftMarket.NotListed.selector);
        d.nftMarket.buy{value: 1 ether}(address(art), id, address(0), 1 ether);
    }
}
