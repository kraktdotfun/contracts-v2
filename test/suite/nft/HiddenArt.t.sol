// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC4906} from "@openzeppelin/contracts/interfaces/IERC4906.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {TypeIds} from "../../../src/libraries/TypeIds.sol";
import {Krakt404Cards} from "../../../src/nft/Krakt404Cards.sol";
import {KraktCoinNft} from "../../../src/nft/KraktCoinNft.sol";
import {KraktCollection} from "../../../src/nft/KraktCollection.sol";
import {KraktDrop} from "../../../src/nft/KraktDrop.sol";
import {KraktProjectModule} from "../../../src/project/KraktProjectModule.sol";
import {NftBase} from "./Nfts.t.sol";

contract HiddenArtTest is NftBase {
    string internal constant ART = "ipfs://the-real-art/";
    bytes32 internal constant SALT = keccak256("a secret of the server");
    uint128 internal constant COINS = 1_000_000 ether;

    function _hidden(uint32 supply, uint64 revealAt) internal view returns (KraktCollection.Settings memory s) {
        s = _settings(20);
        s.supply = supply;
        s.tierEnds = new uint32[](0);
        s.tierWeights = new uint16[](0);
        (s.baseURI, s.contractURI) = ("ipfs://cover/", "ipfs://cover/collection.json");
        (s.artHash, s.revealAt) = (keccak256(abi.encode(ART, SALT)), revealAt);
    }

    function _sale(KraktCollection.Settings memory s, address who) internal returns (KraktDrop drop, KraktCollection art) {
        KraktDrop.Sale memory sale;
        (sale.price, sale.packSize, sale.payout) = (0.1 ether, 1, creatorWallet);
        vm.prank(who);
        return d.dropFactory.launch(s, sale);
    }

    function test_theArtOpensOnTheDateForEveryoneAtOnce() public {
        uint64 date = uint64(block.timestamp + 3 days);
        (KraktDrop drop, KraktCollection art) = _sale(_hidden(20, date), creator);
        vm.prank(alice);
        drop.buy{value: 0.2 ether}(2);
        assertEq(art.tokenURI(1), "ipfs://cover/1.json", "the cover, before the date");
        assertEq(art.revealAt(), date);
        assertEq(art.artHash(), art.artHashOf(ART, SALT));
        assertTrue(art.supportsInterface(0x49064906), "marketplaces read it again");

        vm.expectRevert(KraktCollection.NotRevealable.selector);
        art.reveal(ART, SALT);
        vm.warp(date - 1);
        vm.prank(creator);
        vm.expectRevert(KraktCollection.NotRevealable.selector);
        art.reveal(ART, SALT);

        vm.warp(date);
        vm.expectEmit(address(art));
        emit KraktCollection.ArtRevealed(ART);
        vm.expectEmit(address(art));
        emit IERC4906.BatchMetadataUpdate(1, 20);
        vm.prank(bob);
        art.reveal(ART, SALT);
        assertEq(art.tokenURI(1), "ipfs://the-real-art/1.json");
        assertEq(art.tokenURI(20), "ipfs://the-real-art/20.json");
        assertEq(art.artHash(), bytes32(0));
        assertEq(art.ownerOf(1), alice);
        // The sale goes on after the art is open.
        vm.prank(bob);
        drop.buy{value: 0.1 ether}(1);
        assertEq(art.balanceOf(bob), 1);
    }

    function testFuzz_onlyTheArtOfTheLaunchOpens(string calldata other, bytes32 salt) public {
        vm.assume(keccak256(bytes(other)) != keccak256(bytes(ART)));
        uint64 date = uint64(block.timestamp + 1 days);
        (, KraktCollection art) = _sale(_hidden(20, date), creator);
        vm.warp(date);
        vm.startPrank(creator);
        vm.expectRevert(KraktCollection.WrongArt.selector);
        art.reveal(other, SALT);
        vm.expectRevert(KraktCollection.WrongArt.selector);
        art.reveal(other, salt);
        if (salt != SALT) {
            vm.expectRevert(KraktCollection.WrongArt.selector);
            art.reveal(ART, salt);
        }
        vm.stopPrank();
        assertEq(art.tokenURI(1), "ipfs://cover/1.json");
        art.reveal(ART, SALT);
        assertEq(art.tokenURI(1), "ipfs://the-real-art/1.json");
    }

    function test_openArtNeverChangesAgain() public {
        uint64 date = uint64(block.timestamp + 1 days);
        (, KraktCollection art) = _sale(_hidden(20, date), creator);
        vm.warp(date);
        art.reveal(ART, SALT);
        vm.expectRevert(KraktCollection.NotRevealable.selector);
        art.reveal(ART, SALT);
        // Art that was shown from the start has nothing to open, not even with a fingerprint of zero.
        KraktCollection.Settings memory open = _settings(20);
        open.tierEnds = new uint32[](0);
        open.tierWeights = new uint16[](0);
        (, KraktCollection shown) = _sale(open, creator);
        vm.expectRevert(KraktCollection.NotRevealable.selector);
        shown.reveal(ART, SALT);
        assertEq(shown.tokenURI(1), "ipfs://folder/1.json");
    }

    function test_aCopiedFingerprintOpensNothingEarly() public {
        uint64 date = uint64(block.timestamp + 5 days);
        (, KraktCollection art) = _sale(_hidden(20, date), creator);
        // A copy with an earlier date still needs the secret, and opening it does nothing to the first one.
        KraktCollection.Settings memory s = _hidden(20, uint64(block.timestamp + 1));
        (, KraktCollection copy) = _sale(s, bob);
        vm.warp(block.timestamp + 1);
        vm.prank(bob);
        vm.expectRevert(KraktCollection.WrongArt.selector);
        copy.reveal(ART, bytes32(0));
        copy.reveal(ART, SALT);
        vm.expectRevert(KraktCollection.NotRevealable.selector);
        art.reveal(ART, SALT);
        assertEq(art.tokenURI(1), "ipfs://cover/1.json");
    }

    function _refused(KraktCollection.Settings memory s) internal {
        KraktCollection art = KraktCollection(Clones.clone(address(new KraktCollection())));
        vm.expectRevert(KraktCollection.InvalidCollection.selector);
        art.initialize(s);
    }

    function test_badHiddenSettingsAreRefused() public {
        _refused(_hidden(20, 0));
        _refused(_hidden(20, uint64(block.timestamp)));
        KraktCollection.Settings memory s = _hidden(20, uint64(block.timestamp + 1 days));
        s.artHash = 0;
        _refused(s); // a date without art
        s = _settings(20);
        (s.artHash, s.revealAt) = (keccak256("x"), uint64(block.timestamp + 1 days));
        _refused(s); // levels would tell the rare ones apart
        s = _hidden(20, uint64(block.timestamp + 1 days));
        s.baseURI = "";
        _refused(s);
    }

    /// @dev A Krakt 404 coin: cards show the cover, NFTs open on the date, and coins and fees work the same before and after.
    function _coin(bool burn) internal returns (address token, KraktCoinNft tool, KraktCollection art) {
        uint16[3] memory tools = [uint16(0), 0, 10_000];
        KraktCoinNft.Rules memory r = KraktCoinNft.Rules(COINS, burn, !burn, burn ? 0 : 200);
        KraktFactory.LaunchConfig memory config = _cfgFor(
            address(0),
            START_CAP,
            300,
            abi.encode(
                KraktProjectModule.ProjectConfig(
                    10_000, 0, bytes32(0), new address[](0), new uint16[](0), tools, abi.encode(_hidden(20, uint64(block.timestamp + 3 days)), r)
                )
            )
        );
        config.typeId = TypeIds.KRAKT_404;
        token = _launch(creator, burn ? "HIDEB" : "HIDES", config);
        tool = KraktCoinNft(payable(KraktProjectModule(payable(d.marketCore.market(token).module)).tools(2)));
        art = tool.collection();
        _pastLaunchLimits();
    }

    function _take(address token, KraktCoinNft tool, address who, uint256 count) internal {
        while (ERC20(token).balanceOf(who) < count * COINS) _buy(token, who, 0.5 ether);
        uint256 fee = tool.orderFee(count);
        vm.startPrank(who);
        ERC20(token).approve(address(tool), type(uint256).max);
        tool.order{value: fee}(count);
        vm.stopPrank();
        entropy.deliver(entropy.last(), keccak256(abi.encode("r", entropy.last())));
    }

    function _held(KraktCollection art, address who) internal view returns (uint256) {
        for (uint256 id = 1; id <= art.maxSupply(); ++id) {
            try art.ownerOf(id) returns (address holder) {
                if (holder == who) return id;
            } catch {}
        }
        revert("holds none");
    }

    function test_aSwapBackCoinWithHiddenArt() public {
        (address token, KraktCoinNft tool, KraktCollection art) = _coin(false);
        _take(token, tool, alice, 2);
        uint256 id = _held(art, alice);
        assertEq(art.tokenURI(id), string.concat("ipfs://cover/", vm.toString(id), ".json"));
        assertEq(art.weightOf(id), 1, "all earn the same");
        // Back into coins and drawn again while hidden.
        vm.prank(alice);
        assertEq(tool.undo(id, alice), uint256(COINS) * 98 / 100);
        _take(token, tool, bob, 1);
        vm.warp(art.revealAt());
        art.reveal(ART, SALT);
        id = _held(art, bob);
        assertEq(art.tokenURI(id), string.concat(ART, vm.toString(id), ".json"));
        uint256 before = bob.balance;
        _buy(token, alice, 1 ether);
        vm.prank(bob);
        assertEq(tool.undo(id, bob), uint256(COINS) * 98 / 100);
        assertGe(bob.balance, before);
    }

    function test_aBurnCoinWithHiddenArt() public {
        (address token, KraktCoinNft tool, KraktCollection art) = _coin(true);
        _take(token, tool, alice, 3);
        assertEq(art.balanceOf(alice), 3);
        assertEq(ERC20(token).balanceOf(address(tool)), 0, "burned");
        vm.warp(art.revealAt());
        art.reveal(ART, SALT);
        uint256 id = _held(art, alice);
        assertEq(art.tokenURI(id), string.concat(ART, vm.toString(id), ".json"));
        assertEq(art.contractURI(), "ipfs://cover/collection.json", "the cover of the collection stays");
    }
}
