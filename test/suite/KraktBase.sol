// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {StateView} from "@uniswap/v4-periphery/src/lens/StateView.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {KraktFactory} from "../../src/core/KraktFactory.sol";
import {KraktRegistry} from "../../src/core/KraktRegistry.sol";
import {TypeIds} from "../../src/libraries/TypeIds.sol";
import {KraktRewards} from "../../src/modules/KraktRewards.sol";

/// @dev A plain quote token anyone can mint, with a chosen number of decimals.
contract QuoteToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory symbol_, uint8 decimals_) ERC20(symbol_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Shared fixture of the tests. It runs the real deploy script, so every test exercises what a deploy builds.
///      With `INK_RPC` set the protocol is deployed on a fork of Ink mainnet against Uniswap's live PoolManager; without it,
///      on a PoolManager deployed in the test. The same tests run in both modes.
abstract contract KraktBase is Deploy, Test {
    // Uniswap Labs' Ink deployment and Circle USDC (chain 57073).
    address internal constant INK_POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant INK_STATE_VIEW = 0x76Fd297e2D437cd7f76d50F01AfE6160f86e9990;
    address internal constant INK_USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;
    address internal constant INK_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant INK_V3_FACTORY = 0x640887A9ba3A9C53Ed27D0F7e8246A4F933f3424;

    bytes32 internal constant ADAPTER_ID = keccak256("KRAKT_V4_ADAPTER");
    /// @dev Default starting market cap, in the quote's base units (native coin: 1.689 of it).
    uint256 internal constant START_CAP = 1.689 ether;
    uint256 internal constant TOTAL_SUPPLY = 1_000_000_000 ether;

    Deployment internal d;
    IPoolManager internal manager;
    PoolSwapTest internal swapper;
    /// @dev An 18-decimal and a 6-decimal quote token, usable as a market's quote (open quotes are on).
    QuoteToken internal quote18;
    QuoteToken internal quote6;
    bool internal forked;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal verifier = makeAddr("verifier");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal creatorWallet = makeAddr("creator wallet");

    function setUp() public virtual {
        _deployProtocol();
    }

    /// @dev Keep production fee settings for distribution tests. Other fixtures enable their own legacy registry below.
    function _turnOnOptionalFeatures() internal virtual {
        vm.startPrank(owner);
        d.factory.setLaunchesPaused(false);
        if (address(d.dropFactory) != address(0)) {
            d.dropFactory.setSettings(false, false);
            _openNftType(TypeIds.COIN_NFT);
            _openNftType(TypeIds.KRAKT_404);
            _openNftType(TypeIds.DUAL_NFT);
        }
        d.factory.setSocialLaunchEnabled(true);
        vm.stopPrank();
    }

    /// @dev The test owner opens the registered NFT types without changing their modules or fee masks.
    function _openNftType(bytes32 id) internal {
        (address module, uint16 fee, uint8 mask, uint8 kind,,, address deployer) = d.registry.tokenTypes(id);
        d.registry.setTokenType(id, KraktRegistry.TokenType(module, fee, mask, kind, false, true, deployer));
    }

    /// @dev Override to keep the deployed treasury, referral, creator and buyback shares.
    function _usesFeeDistribution() internal pure virtual returns (bool) {
        return false;
    }

    /// @dev The second half of the ownership handover, which only the new owner can do.
    function _acceptOwnership() internal {
        Ownable2Step[10] memory owned = _owned(d);
        for (uint256 i; i < owned.length; ++i) {
            vm.prank(owner);
            owned[i].acceptOwnership();
        }
    }

    function _deployProtocol() internal {
        ProtocolConfig memory config = _protocolConfig();
        d = _deployAll(config, address(this), address(this));
        _acceptOwnership();
        _turnOnOptionalFeatures();
        if (!_usesFeeDistribution()) {
            // The general trade and accounting fixtures read the full fee from the treasury. The old registry
            // is enabled here only for testing its own compatibility surface.
            vm.startPrank(owner);
            d.ledger.setShares(10_000, 0, 0, 0);
            d.referrals.setAuthorizedBinder(address(d.router), true);
            d.referrals.setEnabled(true);
            vm.stopPrank();
        }
        manager = IPoolManager(config.poolManager);
        swapper = new PoolSwapTest(manager);
        quote18 = new QuoteToken("Q18", 18);
        quote6 = new QuoteToken("Q6", 6);
        address[4] memory wallets = [creator, alice, bob, carol];
        for (uint256 i; i < wallets.length; ++i) {
            // Their keys are public. On the real chain somebody gave some of them code that sends away whatever they are paid.
            vm.etch(wallets[i], "");
            vm.deal(wallets[i], 1_000_000 ether);
            quote18.mint(wallets[i], 1e30);
            quote6.mint(wallets[i], 1e24);
        }
        // Launches are refused in the block the deploy ran in on some paths; start every test a little later.
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 10);
    }

    /// @dev The block of Ink a fork starts at, zero for the newest. Override for a test that needs one certain moment.
    function _inkBlock() internal view virtual returns (uint256) {
        return vm.envOr("INK_BLOCK", uint256(0));
    }

    /// @dev Override to change the deploy inputs of one test contract.
    function _protocolConfig() internal virtual returns (ProtocolConfig memory config) {
        string memory rpc = vm.envOr("INK_RPC", string(""));
        config.owner = owner;
        config.treasury = treasury;
        config.attributionSigner = makeAddr("attribution signer");
        config.conversionOperator = makeAddr("conversion operator");
        config.socialVerifier = verifier;
        config.jobGas = vm.envOr("JOB_GAS", uint256(JOB_GAS));
        config.socialClaimWindow = 3 days;
        config.nfts = true;
        if (bytes(rpc).length != 0) {
            // A pinned block (`INK_BLOCK`) lets Foundry keep the fork's state on disk, so a full run does not flood the RPC.
            uint256 pinned = _inkBlock();
            if (pinned == 0) vm.createSelectFork(rpc);
            else vm.createSelectFork(rpc, pinned);
            forked = true;
            config.krakt = INK_KRAKT;
            config.v1Market = INK_V1_MARKET;
            config.earlierHook = INK_V1_HOOK;
            config.poolManager = INK_POOL_MANAGER;
            config.stateView = INK_STATE_VIEW;
            config.usdAsset = INK_USDC;
            config.v3Factory = INK_V3_FACTORY;
            config.wrappedNative = INK_WETH;
            config.fallbackNativePerUsd = vm.envOr("INK_NATIVE_PER_USD", uint256(760_682_000_000_000));
        } else {
            PoolManager local = new PoolManager(address(this));
            config.poolManager = address(local);
            config.stateView = address(new StateView(local));
            config.usdAsset = address(new QuoteToken("USD", 6));
            config.fallbackNativePerUsd = 470_000_000_000_000;
        }
    }

    // ---------------------------------------------------------------- launch inputs

    function _token(string memory symbol) internal pure returns (KraktFactory.TokenConfig memory) {
        return KraktFactory.TokenConfig("Test Token", symbol, "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi");
    }

    /// @dev A launch that states its start cap directly, so no pool is read to price it. Its creator fee starts at its limit.
    function _cfgFor(address quote, uint256 startCap, uint16 fee, bytes memory moduleConfig)
        internal
        pure
        returns (KraktFactory.LaunchConfig memory)
    {
        return KraktFactory.LaunchConfig(
            quote, fee, fee, TypeIds.UNIFIED, ADAPTER_ID, 2_800 ether, "", moduleConfig, 0, 0, abi.encode(startCap), bytes32(0)
        );
    }

    /// @dev A native-coin launch at the default start cap.
    function _cfg(uint16 fee, bytes memory moduleConfig) internal pure returns (KraktFactory.LaunchConfig memory) {
        return _cfgFor(address(0), START_CAP, fee, moduleConfig);
    }

    /// @dev Module config splitting the creator fee over the two lanes (basis points of the fee, summing to 10,000). A payout
    ///      share is paid to `creatorWallet`.
    function _lanes(uint16 payout, uint16 reward) internal view returns (bytes memory) {
        address[] memory recipients = new address[](payout == 0 ? 0 : 1);
        uint16[] memory shares = new uint16[](payout == 0 ? 0 : 1);
        if (payout != 0) (recipients[0], shares[0]) = (creatorWallet, 10_000);
        return abi.encode(KraktRewards.Config(payout, reward, bytes32(0), recipients, shares));
    }

    function _launch(address who, string memory symbol, KraktFactory.LaunchConfig memory config) internal returns (address token) {
        vm.prank(who);
        (token,) = d.factory.launch(_token(symbol), config);
    }

    /// @dev A plain native-coin market with no creator fee, launched by `creator`, already past the launch block and second.
    function _launchPlain(string memory symbol) internal returns (address token) {
        token = _launch(creator, symbol, _cfg(0, ""));
        _pastLaunchLimits();
    }

    /// @dev A native-coin market with a 2% creator fee split over the two lanes, already past the launch block and second.
    function _launchLanes(string memory symbol, uint16 payout, uint16 reward) internal returns (address token) {
        token = _launch(creator, symbol, _cfg(200, _lanes(payout, reward)));
        _pastLaunchLimits();
    }

    function _module(address token) internal view returns (KraktRewards) {
        return KraktRewards(payable(d.marketCore.market(token).module));
    }

    // ---------------------------------------------------------------- time

    /// @dev Moves past the launch block and the launch second (the name is kept from when launch limits also ended here).
    function _pastLaunchLimits() internal {
        _skip(1 hours);
    }

    /// @dev Next block, a couple of seconds later.
    function _next() internal {
        _skip(2);
    }

    function _skip(uint256 secondsAhead) internal {
        vm.warp(vm.getBlockTimestamp() + secondsAhead);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ---------------------------------------------------------------- trades through the router

    function _buy(address token, address who, uint256 amountIn) internal returns (uint256 tokensOut) {
        address quote = d.marketCore.market(token).quote;
        uint256 before = ERC20(token).balanceOf(who);
        if (quote == address(0)) {
            vm.prank(who);
            d.router.buyExactInput{value: amountIn}(token, amountIn, 1, who, block.timestamp, address(0));
        } else {
            vm.prank(who);
            ERC20(quote).approve(address(d.router), type(uint256).max);
            vm.prank(who);
            d.router.buyExactInput(token, amountIn, 1, who, block.timestamp, address(0));
        }
        tokensOut = ERC20(token).balanceOf(who) - before;
    }

    function _sell(address token, address who, uint256 amountIn) internal returns (uint256 quoteOut) {
        address quote = d.marketCore.market(token).quote;
        uint256 before = _quoteBalance(quote, who);
        vm.prank(who);
        ERC20(token).approve(address(d.router), type(uint256).max);
        vm.prank(who);
        d.router.sellExactInput(token, amountIn, 1, who, block.timestamp);
        quoteOut = _quoteBalance(quote, who) - before;
    }

    function _quoteBalance(address quote, address who) internal view returns (uint256) {
        return quote == address(0) ? who.balance : ERC20(quote).balanceOf(who);
    }

    // ---------------------------------------------------------------- trades through a generic swap contract (native-coin markets)

    function _swapBuy(address token, address who, uint256 amountIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        swapper.swap{value: amountIn}(
            key, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _swapSell(address token, address who, uint256 amountIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        ERC20(token).approve(address(swapper), type(uint256).max);
        vm.prank(who);
        swapper.swap(key, SwapParams(false, -int256(amountIn), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
    }

    function _swapBuyExactOut(address token, address who, uint256 tokensOut, uint256 maxIn) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        swapper.swap{value: maxIn}(
            key, SwapParams(true, int256(tokensOut), TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _swapSellExactOut(address token, address who, uint256 quoteOut) internal {
        PoolKey memory key = d.adapter.poolKey(token);
        vm.prank(who);
        ERC20(token).approve(address(swapper), type(uint256).max);
        vm.prank(who);
        swapper.swap(key, SwapParams(false, int256(quoteOut), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
    }

    receive() external payable virtual {}
}
