// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {LaunchBase} from "./LaunchBase.sol";

interface IMetadataCheck {
    function contractURI() external view returns (string memory);
}

contract MetadataWebsiteTest is LaunchBase {
    // Public preflight document from deploy/check-ipfs.mjs. No network or production credentials required.
    string constant URI = "ipfs://bafkreidssnzdcz6iwumpwe5tyc4e4n45n3pn4wuyjpa4af7xpoatiepgca";

    function test_metadataWebsiteDirect() public {
        KraktFactory.TokenConfig memory info = KraktFactory.TokenConfig("Krakt IPFS Check", "IPFSTEST", URI);
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        config.salt = keccak256("direct");
        address predicted = d.factory.predictToken(creator, info, config);
        vm.prank(creator);
        (address token,) = d.factory.launch(info, config);
        assertEq(token, predicted);
        assertEq(IMetadataCheck(token).contractURI(), URI);
        assertEq(d.marketCore.market(token).creator, creator);
    }

    function test_metadataWebsiteRouter() public {
        KraktFactory.TokenConfig memory info = KraktFactory.TokenConfig("Krakt IPFS Check", "IPFSTEST", URI);
        KraktFactory.LaunchConfig memory config = _cfg(100, _lanes(0, 10000));
        config.salt = keccak256("router");
        address predicted = d.factory.predictToken(creator, info, config);
        vm.deal(creator, 1 ether);
        vm.prank(creator);
        (address token,,) = d.router.launchAndBuy{value: 1 ether}(info, config, 1 ether, 1, type(uint256).max, address(0));
        assertEq(token, predicted);
        assertEq(IMetadataCheck(token).contractURI(), URI);
        assertEq(d.marketCore.market(token).creator, creator);
    }
}
