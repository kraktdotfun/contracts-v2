// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {KraktFeeVault} from "../../../src/fees/KraktFeeVault.sol";
import {KraktRouter} from "../../../src/market/KraktRouter.sol";
import {KraktBase} from "../KraktBase.sol";

/// @dev Production fee settings and a hookless ETH/dollar pool for outside swaps.
abstract contract FeeVaultBase is KraktBase {
    address internal constant ETH = address(0);
    uint24 internal constant POOL_FEE = 3_000;
    int24 internal constant POOL_SPACING = 60;

    PoolKey internal usdKey;
    address internal usd;

    function _usesFeeDistribution() internal pure override returns (bool) {
        return true;
    }

    function setUp() public virtual override {
        super.setUp();
        _skip(100 days);
        usd = address(quote6);

        PoolModifyLiquidityTest liquidity = new PoolModifyLiquidityTest(manager);
        usdKey = PoolKey(Currency.wrap(ETH), Currency.wrap(usd), POOL_FEE, POOL_SPACING, IHooks(address(0)));
        manager.initialize(usdKey, 3_543_191_142_285_914_205_922_034);
        vm.deal(address(this), 100_000 ether);
        quote6.mint(address(this), 1e18);
        quote6.approve(address(liquidity), type(uint256).max);
        liquidity.modifyLiquidity{value: 600 ether}(usdKey, ModifyLiquidityParams(-887_220, 887_220, 2.2e16, 0), "");
    }

    function _treasuryOwed(address asset) internal view returns (uint256) {
        return d.ledger.quoteOwed(asset, d.ledger.treasury());
    }

    function _buybackOwed(address asset) internal view returns (uint256) {
        return d.ledger.quoteOwed(asset, d.ledger.buybackWallet());
    }

    /// @dev These trades have no signed reward attribution. Both unearned shares go to treasury.
    function _platformOwed(address asset) internal view returns (uint256) {
        return _treasuryOwed(asset) + _buybackOwed(asset);
    }
}

/// @dev Exercise independent beneficiaries with real signed router orders, including hostile claim receivers.
abstract contract RewardTradeFixture {
    Vm private constant cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal rewardRecipient;
    uint256 private rewardNonce;

    function _enableRewards(Deploy.Deployment storage p, address recipient) internal {
        rewardRecipient = recipient;
        cheats.prank(p.ledger.owner());
        p.ledger.setShares(5_000, 5_000, 0, 0);
    }

    function _rewardTrade(Deploy.Deployment storage p, address token, address who, uint256 amount, bool buy)
        internal
        returns (uint256 received)
    {
        address input = buy ? p.marketCore.market(token).quote : token;
        if (input != address(0)) {
            cheats.prank(who);
            IERC20(input).approve(address(p.router), type(uint256).max);
        }
        uint256 deadline = block.timestamp + 1 hours;
        KraktRouter.RewardOrder memory order = KraktRouter.RewardOrder(token, buy, amount, 1, who, deadline, false);
        KraktFeeVault.Attribution memory a = KraktFeeVault.Attribution(rewardRecipient, address(0), address(0), ++rewardNonce, deadline);
        bytes32 digest = p.ledger.attributionDigest(address(p.router), who, keccak256(abi.encode(order)), a);
        // Same deterministic Foundry account that KraktBase assigns to the mock signer.
        (uint8 v, bytes32 r, bytes32 s) = cheats.sign(uint256(keccak256("attribution signer")), digest);
        bytes memory proof = bytes.concat(abi.encode(a), abi.encodePacked(r, s, v));
        cheats.prank(who);
        (, received) = p.router.tradeWithRewards{value: input == address(0) ? amount : 0}(order, proof);
        require(p.ledger.usedAttribution(who, a.nonce), "fixture attribution rejected");
    }
}
