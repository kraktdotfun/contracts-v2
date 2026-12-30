// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {KraktFactory} from "../../../src/core/KraktFactory.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktSwap} from "../../../src/market/KraktSwap.sol";
import {FeeVaultBase} from "./FeeVaultBase.sol";

/// @dev Fee attribution through the deployed routers. Every trade in a test runs within one EVM transaction,
/// so a later order from the same account also checks that the previous transient context was cleared.
contract SignedAttributionTest is FeeVaultBase {
    address private token;
    address private inviter = makeAddr("inviter");
    address private author = makeAddr("author");
    address private second = makeAddr("second author");
    uint256 private key;
    uint256 private aliceKey;

    function setUp() public override {
        super.setUp();
        (, key) = makeAddrAndKey("attribution signer");
        (, aliceKey) = makeAddrAndKey("alice");
        assertEq(vm.addr(aliceKey), alice);
        assertEq(vm.addr(key), d.ledger.attributionSigner());
        token = _launchPlain("ATTR");
    }

    function _order() private view returns (KraktRouter.RewardOrder memory) {
        return KraktRouter.RewardOrder(token, true, 1 ether, 1, alice, block.timestamp + 1 hours, false);
    }

    function _attribution(uint256 nonce) private view returns (KraktFeeVault.Attribution memory) {
        return KraktFeeVault.Attribution(inviter, author, address(0), nonce, block.timestamp + 5 minutes);
    }

    function _proof(address router, bytes32 orderHash, KraktFeeVault.Attribution memory a) private view returns (bytes memory) {
        bytes32 digest = d.ledger.attributionDigest(router, alice, orderHash, a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return bytes.concat(abi.encode(a), abi.encodePacked(r, s, v));
    }

    function _launchProof(uint256 nonce) private view returns (bytes memory) {
        return _proof(address(d.router), keccak256(abi.encode(_order())), _attribution(nonce));
    }

    function _aliceSignature(bytes32 digest) private view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _trade(bytes memory proof) private returns (uint256 bought) {
        KraktRouter.RewardOrder memory order = _order();
        vm.prank(alice);
        (uint256 spent, uint256 out) = d.router.tradeWithRewards{value: order.amountIn}(order, proof);
        assertEq(spent, order.amountIn);
        assertGt(out, 0);
        return out;
    }

    function _path(PoolKey memory pool, address from, address to) private view returns (KraktSwap.Path[] memory paths) {
        paths = new KraktSwap.Path[](1);
        paths[0].hops = new KraktSwap.Hop[](1);
        paths[0].hops[0] = KraktSwap.Hop(address(manager), from, to, pool.fee, pool.tickSpacing, address(pool.hooks));
    }

    function _swapProof(KraktSwap.Order memory order, KraktSwap.Path[] memory paths, KraktFeeVault.Attribution memory a)
        private
        view
        returns (bytes memory)
    {
        return _proof(address(d.swap), keccak256(abi.encode(order, paths)), a);
    }

    function _swap(KraktSwap.Order memory order, KraktSwap.Path[] memory paths, bytes memory proof) private {
        vm.prank(alice);
        uint256 out = d.swap.swapWithRewards{value: order.from == ETH ? order.amountIn : 0}(order, paths, proof);
        assertGt(out, 0);
    }

    function _claimNative(address account, uint256 due) private {
        assertEq(d.ledger.quoteOwed(ETH, account), due);
        uint256 before = account.balance;
        vm.prank(account);
        assertEq(d.ledger.claimQuote(ETH, account), due);
        assertEq(account.balance - before, due);
        assertEq(d.ledger.quoteOwed(ETH, account), 0);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        vm.prank(account);
        d.ledger.claimQuote(ETH, account);
    }

    function test_digestMatchesFlatTypedDataAndVaultDomain() public view {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Krakt Fee Vault"),
                keccak256("1"),
                block.chainid,
                address(d.ledger)
            )
        );
        KraktFeeVault.Attribution memory a = _attribution(42);
        a.secondCreator = second;
        bytes32 orderHash = keccak256(abi.encode(_order()));
        bytes32 typed = keccak256(
            abi.encode(
                keccak256(
                    "Attribution(address router,address trader,bytes32 orderHash,address referrer,address creator,address secondCreator,uint256 nonce,uint256 deadline,uint256 version)"
                ),
                address(d.router),
                alice,
                orderHash,
                inviter,
                author,
                second,
                uint256(42),
                a.deadline,
                d.ledger.version()
            )
        );
        assertEq(d.ledger.attributionDigest(address(d.router), alice, orderHash, a), keccak256(abi.encodePacked(hex"1901", domain, typed)));
    }

    function test_launchBuyCreditsOneCreatorAndReferrerImmediately() public {
        _trade(_launchProof(1));
        assertTrue(d.ledger.usedAttribution(alice, 1));
        assertEq(_treasuryOwed(ETH), 0.005 ether);
        assertEq(_buybackOwed(ETH), 0.003 ether);
        _claimNative(inviter, 0.001 ether);
        _claimNative(author, 0.001 ether);
    }

    function test_relayedBuyBindsTheTraderAndExactSignedOrderRatherThanThePayer() public {
        KraktRouter.BuyOrder memory order = KraktRouter.BuyOrder(alice, token, 1 ether, 1, address(0), 40, block.timestamp);
        bytes32 digest = d.router.buyOrderDigest(order);
        bytes memory proof = _proof(address(d.router), digest, _attribution(41));
        bytes memory signature = _aliceSignature(digest);
        vm.prank(bob);
        (, uint256 bought) = d.router.buyForWithRewards{value: 1 ether}(order, signature, proof);
        assertEq(ERC20(token).balanceOf(alice), bought);
        assertEq(ERC20(token).balanceOf(bob), 0);
        assertTrue(d.ledger.usedAttribution(alice, 41));
        assertFalse(d.ledger.usedAttribution(bob, 41));
        assertEq(d.ledger.quoteOwed(ETH, inviter), 0.001 ether);

        // A new trader signature is valid but the unused attribution for the old digest no longer matches.
        proof = _proof(address(d.router), digest, _attribution(42));
        order.nonce++;
        signature = _aliceSignature(d.router.buyOrderDigest(order));
        vm.prank(bob);
        d.router.buyForWithRewards{value: 1 ether}(order, signature, proof);
        assertFalse(d.ledger.usedAttribution(alice, 42));
        assertEq(_treasuryOwed(ETH), 0.012 ether);
        _claimNative(inviter, 0.001 ether);
    }

    function test_relayedLaunchUsesTheCreatorAndLaunchDigest() public {
        KraktFactory.TokenConfig memory meta = _token("REL");
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        KraktRouter.LaunchOrder memory order = KraktRouter.LaunchOrder(alice, 1 ether, 1, address(0), 50, block.timestamp);
        bytes32 digest = d.router.launchOrderDigest(meta, config, order);
        bytes memory signature = _aliceSignature(digest);
        bytes memory proof = _proof(address(d.router), digest, _attribution(51));
        vm.prank(bob);
        (address launched,, uint256 bought) = d.router.launchAndBuyForWithRewards{value: 1 ether}(meta, config, order, signature, proof);
        assertEq(d.marketCore.market(launched).creator, alice);
        assertEq(ERC20(launched).balanceOf(alice), bought);
        assertEq(ERC20(launched).balanceOf(bob), 0);
        assertTrue(d.ledger.usedAttribution(alice, 51));
        assertFalse(d.ledger.usedAttribution(bob, 51));
        _claimNative(author, 0.001 ether);
    }

    function test_directLaunchCommitsToTheConfigurationAndInitialBuy() public {
        KraktFactory.TokenConfig memory meta = _token("DIR");
        KraktFactory.LaunchConfig memory config = _cfg(0, "");
        uint256 deadline = block.timestamp + 1 minutes;
        bytes32 orderHash = keccak256(abi.encode(meta, config, uint256(1 ether), uint256(1), deadline));
        bytes memory proof = _proof(address(d.router), orderHash, _attribution(52));
        vm.prank(alice);
        (address launched,, uint256 bought) = d.router.launchAndBuyWithRewards{value: 1 ether}(meta, config, 1 ether, 1, deadline, proof);
        assertGt(bought, 0);
        assertEq(ERC20(launched).balanceOf(alice), bought);
        _claimNative(inviter, 0.001 ether);
    }

    function test_permitAndRewardProofCanSettleASaleWithoutPriorApproval() public {
        uint256 amount = _buy(token, alice, 1 ether);
        _next();
        uint256 deadline = block.timestamp + 2 minutes;
        KraktRouter.RewardOrder memory order = KraktRouter.RewardOrder(token, false, amount, 1, alice, deadline, false);
        bytes memory proof = _proof(address(d.router), keccak256(abi.encode(order)), _attribution(53));
        IERC20Permit coin = IERC20Permit(token);
        uint256 nonce = coin.nonces(alice);
        bytes32 typed = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                alice,
                address(d.router),
                amount,
                nonce,
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", coin.DOMAIN_SEPARATOR(), typed));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, digest);
        assertEq(ERC20(token).allowance(alice, address(d.router)), 0);
        vm.prank(alice);
        (uint256 spent, uint256 out) = d.router.tradeWithPermitAndRewards(order, deadline, v, r, s, proof);
        assertEq(spent, amount);
        assertGt(out, 0);
        assertEq(coin.nonces(alice), nonce + 1);
        assertEq(ERC20(token).allowance(alice, address(d.router)), 0);
        assertGt(d.ledger.quoteOwed(ETH, inviter), 0);
        assertTrue(d.ledger.usedAttribution(alice, 53));
    }

    function test_signedSellAlsoCreditsFromTheActualFee() public {
        uint256 bought = _buy(token, alice, 1 ether);
        _next();
        vm.prank(alice);
        ERC20(token).approve(address(d.router), bought);
        KraktRouter.RewardOrder memory order = KraktRouter.RewardOrder(token, false, bought, 1, alice, block.timestamp, false);
        bytes memory proof = _proof(address(d.router), keccak256(abi.encode(order)), _attribution(2));
        vm.prank(alice);
        (uint256 spent, uint256 out) = d.router.tradeWithRewards(order, proof);
        assertEq(spent, bought);
        uint256 reward = d.ledger.quoteOwed(ETH, inviter);
        assertGt(reward, 0);
        // With no project fee, the seller receives 99% of the gross quote. Each reward is 0.1% of gross.
        assertApproxEqAbs(reward, out / 990, 2);
        assertEq(d.ledger.quoteOwed(ETH, author), reward);
    }

    function test_outsideSwapCreditsTwoCreatorsWithOddRemainderAndNoLeakToNextSwap() public {
        vm.prank(alice);
        quote6.approve(address(d.swap), type(uint256).max);
        KraktSwap.Order memory order = KraktSwap.Order(usd, ETH, 1_000_001_000, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(usdKey, usd, ETH);
        KraktFeeVault.Attribution memory a = _attribution(3);
        a.secondCreator = second;
        _swap(order, paths, _swapProof(order, paths, a));
        assertTrue(d.ledger.usedAttribution(alice, 3));
        assertEq(_treasuryOwed(usd), 5_000_005);
        assertEq(_buybackOwed(usd), 3_000_003);
        assertEq(d.ledger.quoteOwed(usd, inviter), 1_000_001);
        assertEq(d.ledger.quoteOwed(usd, author), 500_001);
        assertEq(d.ledger.quoteOwed(usd, second), 500_000);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        vm.prank(inviter);
        d.ledger.claimQuote(usd, inviter);

        vm.prank(alice);
        d.swap.swap(order, paths);
        assertEq(_treasuryOwed(usd), 5_000_005 + 7_000_007);
        assertEq(d.ledger.quoteOwed(usd, inviter), 1_000_001);
        assertEq(d.ledger.quoteOwed(usd, author), 500_001);
        assertEq(d.ledger.quoteOwed(usd, second), 500_000);
    }

    function test_swapThroughKraktMarketAttributesExactlyOnceAndCombinesClaimsWithOutsideFees() public {
        KraktSwap.Order memory order = KraktSwap.Order(ETH, token, 1 ether, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(d.adapter.poolKey(token), ETH, token);
        _swap(order, paths, _swapProof(order, paths, _attribution(4)));
        assertEq(_treasuryOwed(ETH), 0.005 ether);
        assertEq(_buybackOwed(ETH), 0.003 ether);
        order.to = usd;
        paths = _path(usdKey, ETH, usd);
        _swap(order, paths, _swapProof(order, paths, _attribution(5)));
        _claimNative(inviter, 0.002 ether);
        _claimNative(author, 0.002 ether);
    }

    function test_replayedNonceAndOrdinaryOrdersNeverInheritPriorRecipients() public {
        bytes memory proof = _launchProof(6);
        _trade(proof);
        _buy(token, alice, 1 ether);
        _trade(proof);
        KraktSwap.Order memory order = KraktSwap.Order(ETH, usd, 1 ether, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(usdKey, ETH, usd);
        _swap(order, paths, _swapProof(order, paths, _attribution(6)));
        assertEq(_treasuryOwed(ETH), 0.005 ether + 3 * 0.007 ether);
        assertEq(_buybackOwed(ETH), 4 * 0.003 ether);
        assertEq(d.ledger.quoteOwed(ETH, inviter), 0.001 ether);
        assertEq(d.ledger.quoteOwed(ETH, author), 0.001 ether);
    }

    function test_malformedExpiredAndInvalidProofsStillAllowTrading() public {
        _trade(hex"1234");
        bytes memory badPadding = _launchProof(7);
        badPadding[0] = 0xff;
        _trade(badPadding);
        bytes memory badSignature = _launchProof(7);
        badSignature[224] = 0xff;
        _trade(badSignature);
        KraktFeeVault.Attribution memory expired = _attribution(7);
        expired.deadline = block.timestamp - 1;
        _trade(_proof(address(d.router), keccak256(abi.encode(_order())), expired));
        assertFalse(d.ledger.usedAttribution(alice, 7));
        assertEq(_treasuryOwed(ETH), 4 * 0.007 ether);
        assertEq(_buybackOwed(ETH), 4 * 0.003 ether);
        assertEq(d.ledger.quoteOwed(ETH, inviter), 0);
        assertEq(d.ledger.quoteOwed(ETH, author), 0);
    }

    function test_proofBoundToTraderRouterAndOrderWithoutConsumingNonceOnMismatch() public {
        KraktRouter.RewardOrder memory order = _order();
        bytes32 digest = keccak256(abi.encode(order));
        bytes memory proof = _launchProof(8);
        vm.prank(bob);
        d.router.tradeWithRewards{value: order.amountIn}(order, proof);
        order.minOut = 2;
        vm.prank(alice);
        d.router.tradeWithRewards{value: order.amountIn}(order, proof);
        _trade(_proof(address(d.swap), digest, _attribution(8)));
        assertFalse(d.ledger.usedAttribution(bob, 8));
        assertFalse(d.ledger.usedAttribution(alice, 8));
        assertEq(_treasuryOwed(ETH), 3 * 0.007 ether);
        _trade(proof);
        assertTrue(d.ledger.usedAttribution(alice, 8));
        _claimNative(inviter, 0.001 ether);
    }

    function test_swapProofBindsPathEvenWhenTheSelectedPoolIsTheSame() public {
        KraktSwap.Order memory order = KraktSwap.Order(ETH, usd, 1 ether, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(usdKey, ETH, usd);
        // The final path always takes the remainder, so either share executes the same swap.
        bytes memory proof = _swapProof(order, paths, _attribution(9));
        paths[0].share = 10_000;
        _swap(order, paths, proof);
        assertEq(_treasuryOwed(ETH), 0.007 ether);
        assertFalse(d.ledger.usedAttribution(alice, 9));
        paths[0].share = 0;
        _swap(order, paths, proof);
        assertTrue(d.ledger.usedAttribution(alice, 9));
        _claimNative(author, 0.001 ether);
    }

    function test_revertedTradeRollsBackNonceAndAllCredits() public {
        KraktRouter.RewardOrder memory order = _order();
        order.minOut = type(uint256).max;
        bytes memory proof = _proof(address(d.router), keccak256(abi.encode(order)), _attribution(21));
        vm.expectPartialRevert(KraktRouter.MinimumOutput.selector);
        vm.prank(alice);
        d.router.tradeWithRewards{value: order.amountIn}(order, proof);
        assertFalse(d.ledger.usedAttribution(alice, 21));
        assertEq(_platformOwed(ETH), 0);
        assertEq(d.ledger.quoteOwed(ETH, inviter), 0);
        assertEq(d.ledger.quoteOwed(ETH, author), 0);
        _trade(_launchProof(21));
        _claimNative(author, 0.001 ether);
    }

    function test_missingCreatorSelfReferralAndDuplicateCreators() public {
        KraktFeeVault.Attribution memory a = _attribution(10);
        a.referrer = alice;
        a.secondCreator = author;
        _trade(_proof(address(d.router), keccak256(abi.encode(_order())), a));
        assertEq(d.ledger.quoteOwed(ETH, alice), 0);
        assertEq(d.ledger.quoteOwed(ETH, author), 0.001 ether);
        assertEq(_treasuryOwed(ETH), 0.006 ether);
        a = _attribution(11);
        a.creator = address(0);
        _trade(_proof(address(d.router), keccak256(abi.encode(_order())), a));
        assertEq(_treasuryOwed(ETH), 0.012 ether);
        assertEq(d.ledger.quoteOwed(ETH, inviter), 0.001 ether);
    }

    function test_signerRevocationAndRotationCannotRevalidateOldProofs() public {
        bytes memory old = _launchProof(12);
        vm.prank(owner);
        d.ledger.setAttributionSigner(address(0));
        _trade(old);
        address original = vm.addr(key);
        vm.prank(owner);
        d.ledger.setAttributionSigner(original);
        _trade(old);
        assertFalse(d.ledger.usedAttribution(alice, 12));
        (address replacement, uint256 replacementKey) = makeAddrAndKey("replacement signer");
        vm.prank(owner);
        d.ledger.setAttributionSigner(replacement);
        _trade(_launchProof(12));
        assertFalse(d.ledger.usedAttribution(alice, 12));
        assertEq(_treasuryOwed(ETH), 3 * 0.007 ether);
        key = replacementKey;
        _trade(_launchProof(12));
        _claimNative(author, 0.001 ether);
    }

    /// @dev A hookless USD/ETH route sells the whole first fee batch. Sampling alone unlocks no ETH.
    function _convertUsdFees(uint128 amount) private returns (uint256 received) {
        KraktSwap.Path[] memory paths = _path(usdKey, usd, ETH);
        address operator = d.converter.operator();
        vm.prank(owner);
        d.converter.setLimits(usd, amount, 120, 100, 1, type(uint160).max);
        uint256 least = d.swapQuoter.quoteFees(usd, ETH, amount, paths) * 99 / 100;
        assertGt(least, 0);
        uint256 deadline = vm.getBlockTimestamp() + 5 minutes;
        vm.prank(operator);
        assertEq(d.ledger.convertBatch(usd, 0, amount, least, deadline, paths), 0);
        assertEq(d.ledger.batchClaimable(usd, 0, inviter), 0);
        _skip(121);
        vm.prank(operator);
        received = d.ledger.convertBatch(usd, 0, amount, least, deadline, paths);
        assertGe(received, least);
    }

    function test_batchClaimsDeduplicateNativeCreditsAndWaitForUSDConversion() public {
        _trade(_launchProof(100));
        KraktSwap.Order memory order = KraktSwap.Order(ETH, usd, 1 ether, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(usdKey, ETH, usd);
        _swap(order, paths, _swapProof(order, paths, _attribution(101)));
        vm.prank(alice);
        quote6.approve(address(d.swap), 1_000e6);
        order = KraktSwap.Order(usd, ETH, 1_000e6, 1, true, block.timestamp);
        paths = _path(usdKey, usd, ETH);
        _swap(order, paths, _swapProof(order, paths, _attribution(102)));
        address[] memory assets = new address[](4);
        assets[0] = ETH;
        assets[1] = usd;
        assets[2] = ETH;
        assets[3] = usd;
        uint256 ethBefore = bob.balance;
        uint256 usdBefore = quote6.balanceOf(bob);
        vm.prank(inviter);
        uint256[] memory amounts = d.ledger.claimQuotes(assets, bob);
        assertEq(amounts[0], 0.002 ether);
        assertEq(amounts[1] + amounts[2] + amounts[3], 0);
        assertEq(bob.balance - ethBefore, 0.002 ether);
        assertEq(quote6.balanceOf(bob), usdBefore);
        assertEq(d.ledger.quoteOwed(usd, inviter), 1e6);
        assertEq(d.ledger.quoteOwed(usd, author), 1e6);

        uint256 received = _convertUsdFees(10e6);
        uint256 due = d.ledger.batchClaimable(usd, 0, inviter);
        assertApproxEqAbs(due, received / 10, 1);
        assertEq(d.ledger.batchClaimable(usd, 0, author), due);
        KraktFeeVault.BatchKey[] memory keys = new KraktFeeVault.BatchKey[](1);
        keys[0] = KraktFeeVault.BatchKey(usd, 0);
        ethBefore = bob.balance;
        vm.prank(inviter);
        assertEq(d.ledger.claimConverted(keys, bob, false), due);
        assertEq(bob.balance - ethBefore, due);
        assertEq(quote6.balanceOf(bob), usdBefore);
        assertEq(d.ledger.batchClaimable(usd, 0, inviter), 0);
        assertEq(d.ledger.batchClaimable(usd, 0, author), due);

        ethBefore = author.balance;
        vm.prank(author);
        assertEq(d.ledger.claimConverted(keys, author, true), due + 0.002 ether);
        assertEq(author.balance - ethBefore, due + 0.002 ether);
        assertEq(d.ledger.batchClaimable(usd, 0, author), 0);
        assertEq(d.ledger.quoteOwed(ETH, author), 0);
    }

    function test_signerCannotClaimOrChangeRatesAndBuybackDestinationIsFixed() public {
        _trade(_launchProof(110));
        address signer = d.ledger.attributionSigner();
        address burner = address(d.burner);
        assertEq(d.ledger.buybackWallet(), burner);
        vm.startPrank(signer);
        vm.expectRevert(KraktFeeVault.NothingToClaim.selector);
        d.ledger.claimQuote(ETH, signer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, signer));
        d.ledger.setShares(0, 10_000, 0, 0);
        vm.stopPrank();
        vm.startPrank(owner);
        vm.expectRevert(KraktFeeVault.InvalidValue.selector);
        d.ledger.setShares(5_000, 1_001, 1_000, 3_000);
        (bool changed,) = address(d.ledger).call(abi.encodeWithSignature("setBuybackWallet(address)", bob));
        vm.stopPrank();
        assertFalse(changed);
        assertEq(d.ledger.buybackWallet(), burner);
        _trade(_launchProof(111));
        uint256 before = burner.balance;
        vm.prank(bob);
        assertEq(d.ledger.payBuyback(ETH), 0.006 ether);
        assertEq(burner.balance - before, 0.006 ether);
        assertEq(d.ledger.nativeOwed(bob), 0);
        _claimNative(inviter, 0.002 ether);
    }

    function test_emergencyRouteCoversBothSourcesAndPreservesEarnedRewards() public {
        _trade(_launchProof(13));
        bytes memory outstanding = _launchProof(14);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        d.ledger.routeAllToTreasury();
        vm.prank(owner);
        d.ledger.routeAllToTreasury();
        _trade(outstanding);
        assertFalse(d.ledger.usedAttribution(alice, 14));
        KraktSwap.Order memory order = KraktSwap.Order(ETH, usd, 1 ether, 1, true, block.timestamp);
        KraktSwap.Path[] memory paths = _path(usdKey, ETH, usd);
        _swap(order, paths, _swapProof(order, paths, _attribution(15)));
        assertEq(_treasuryOwed(ETH), 0.025 ether);
        assertEq(_buybackOwed(ETH), 0.003 ether);
        d.ledger.payTreasury(ETH);
        _claimNative(inviter, 0.001 ether);
        _claimNative(author, 0.001 ether);
    }
}
