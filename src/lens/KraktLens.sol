// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {KraktReferrals} from "../fees/KraktReferrals.sol";
import {Types} from "../libraries/Types.sol";
import {KraktHook} from "../market/KraktHook.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktRewards} from "../modules/KraktRewards.sol";
import {KraktToken} from "../tokens/KraktToken.sol";
import {RewardBase, TokenFeatures} from "../tokens/RewardBase.sol";

/// @title KraktLens
/// @custom:project Krakt
/// @notice Reads market, account and referral summaries, individually or in batches.
/// @dev Values reflect the queried block. Reserved account fields remain in the return types for ABI compatibility.
contract KraktLens {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release number.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Most items one page returns.
    uint256 public constant MAX_PAGE = 100;
    /// @notice Gas added on top of the hook's `JOB_GAS` and `TRADE_GAS_RESERVE` in
    /// `MarketSummary.suggestedGasLimit`, in gas units.
    uint256 public constant TRADE_GAS_MARGIN = 500_000;

    /// @notice One market's settings and live state.
    struct MarketSummary {
        /// @notice The market token. Zero when the address is not a registered market.
        address token;
        /// @notice The token's name.
        string name;
        /// @notice The token's symbol.
        string symbol;
        /// @notice The token's metadata pointer (ERC-7572), or empty.
        string contractURI;
        /// @notice The quote token, or zero for native ETH.
        address quote;
        /// @notice The wallet that launched the market.
        address creator;
        /// @notice The adapter that holds the market's liquidity.
        address adapter;
        /// @notice The market's fee module, or zero.
        address module;
        /// @notice Immutable feature mask. Values 1, 2 and 4 enable rewards at launch, conversion and social escrow
        /// respectively.
        uint8 features;
        /// @notice Platform fee on each trade, in basis points of the trade's quote amount.
        uint16 protocolFeeBps;
        /// @notice Creator fee on each trade, in basis points of the trade's quote amount.
        uint16 projectFeeBps;
        /// @notice Launch time, in seconds since the Unix epoch. The market trades from this time on.
        uint64 launchTimestamp;
        /// @notice Launch block number.
        uint64 launchBlock;
        /// @notice The market's Uniswap v4 pool id.
        bytes32 marketId;
        /// @notice The market's launch type id.
        bytes32 typeId;
        /// @notice Declared launch cap in 18-decimal USD. The quote cap determines the opening price.
        uint256 startingMarketCapUsd;
        /// @notice Target value of the full supply in raw quote units before tick rounding.
        uint256 startCap;
        /// @notice The pool's current square-root price, as Q64.96 (currency1 per currency0 of the pool).
        uint160 sqrtPriceX96;
        /// @notice The pool's current tick.
        int24 tick;
        /// @notice The pool's liquidity in range at the current price, from all providers, in Uniswap liquidity
        /// units.
        uint128 liquidity;
        /// @notice The token's total supply, in token base units.
        uint256 totalSupply;
        /// @notice Token supply held by accounts eligible for rewards, in token base units.
        uint256 eligibleSupply;
        /// @notice Number of addresses on the token's holder list. Zero for a token without the holder rewards
        /// feature.
        uint256 holderCount;
        /// @notice Creator fees held in the fee ledger and not yet sent to the module, in quote base units.
        uint256 projectFeesWaiting;
        /// @notice Whether pending creator fees reach the overdue multiple of the job threshold.
        bool feesOverLimit;
        /// @notice Waiting creator fees at which the automatic job runs, in raw quote units, as the hook stores it.
        uint256 jobThreshold;
        /// @notice Upper bound on the fee threshold in raw quote units, subject to a one-unit minimum.
        uint256 jobMaxBatch;
        /// @notice Smallest trade that carries the automatic job, in raw quote units.
        uint256 jobMinTradeVolume;
        /// @notice Suggested swap gas budget including automatic work and settlement.
        uint256 suggestedGasLimit;
    }

    /// @notice One account's balances and claimable amounts in one market.
    struct AccountSummary {
        /// @notice Market token balance, in token base units.
        uint256 balance;
        /// @notice Reserved for ABI compatibility. Always zero.
        uint256 locked;
        /// @notice Reserved for ABI compatibility. Always zero.
        uint256 votingPower;
        /// @notice Holder rewards on stream 0 the account has earned and not yet been paid, in quote base units.
        uint256 rewardClaimable;
        /// @notice Social identity escrow rewards on stream 1 the account can withdraw, in quote base units. Zero
        /// unless the market has a social identity lane whose claim deadline passed with no payout account
        /// verified.
        uint256 heldClaimable;
        /// @notice Quote owed to the account as a payout wallet, in quote base units.
        uint256 payoutOwed;
        /// @notice Quote owed to the social identity payout account, in quote base units. Zero unless the account
        /// is that payout account.
        uint256 socialCreatorOwed;
        /// @notice Native coin owed to the account by the fee ledger, in wei. Not specific to this market.
        uint256 nativeOwed;
        /// @notice For ETH, the amount payable now. For tokens, the open conversion batch's raw units.
        /// Frozen batches are read by asset and ID from the vault. Only ETH is payable.
        uint256 quoteOwed;
        /// @notice Quote from failed automatic holder payouts, claimable from the module, in quote base units.
        uint256 failedQuoteOwed;
    }

    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @notice The fee ledger that records platform, referral and creator fees.
    KraktFeeVault public immutable feeLedger;
    /// @notice The referral registry.
    KraktReferrals public immutable referrals;

    /// @notice Creates the lens over the protocol's registry, fee ledger and referral registry.
    /// @param marketCore_ The market registry.
    /// @param feeLedger_ The fee ledger.
    /// @param referrals_ The referral registry.
    constructor(KraktMarket marketCore_, KraktFeeVault feeLedger_, KraktReferrals referrals_) {
        marketCore = marketCore_;
        feeLedger = feeLedger_;
        referrals = referrals_;
    }

    /// @notice Reads launch configuration, price, liquidity and payout thresholds.
    /// @dev An unknown market returns an empty summary. Optional token reads leave their fields at default values
    /// on failure.
    /// @param token The market token.
    /// @return summary The market's summary.
    function marketSummary(address token) public view returns (MarketSummary memory summary) {
        Types.Market memory market_ = marketCore.market(token);
        if (market_.token != token || token == address(0)) return summary;
        summary.token = token;
        summary.name = IERC20Metadata(token).name();
        summary.symbol = IERC20Metadata(token).symbol();
        summary.totalSupply = IERC20Metadata(token).totalSupply();
        summary.quote = market_.quote;
        summary.creator = market_.creator;
        summary.adapter = market_.adapter;
        summary.module = market_.module;
        summary.protocolFeeBps = market_.protocolFeeBps;
        summary.projectFeeBps = market_.projectFeeBps;
        summary.launchTimestamp = market_.launchTimestamp;
        summary.launchBlock = market_.launchBlock;
        summary.marketId = market_.marketId;
        summary.typeId = market_.typeId;
        summary.startingMarketCapUsd = market_.startingMarketCapUsd;
        summary.startCap = market_.startCap;
        summary.projectFeesWaiting = feeLedger.projectOwed(token);

        KraktLiquidity adapter = KraktLiquidity(payable(market_.adapter));
        IPoolManager pm = adapter.poolManager();
        PoolId id = PoolId.wrap(market_.marketId);
        (summary.sqrtPriceX96, summary.tick,,) = pm.getSlot0(id);
        summary.liquidity = pm.getLiquidity(id);
        KraktHook hook = KraktHook(payable(adapter.hook()));
        summary.suggestedGasLimit = hook.JOB_GAS() + hook.TRADE_GAS_RESERVE() + TRADE_GAS_MARGIN;

        uint256 maxBatch = market_.startCap * Types.JOB_MAX_BATCH_BPS / Types.BPS;
        if (maxBatch == 0) maxBatch = 1;
        uint256 threshold = hook.jobThreshold(token);
        summary.jobThreshold = threshold;
        summary.jobMaxBatch = maxBatch;
        summary.jobMinTradeVolume = threshold / hook.JOB_TRADE_DIVISOR();
        summary.feesOverLimit = feeLedger.overdue(token, market_.quote, threshold * hook.JOB_OVERDUE_MULTIPLE());

        try KraktToken(token).contractURI() returns (string memory uri) {
            summary.contractURI = uri;
        } catch {}
        RewardBase rewards = RewardBase(token);
        try rewards.features() returns (uint8 set) {
            summary.features = set;
        } catch {}

        try rewards.rewardsOn() returns (bool on) {
            if (on) summary.features |= TokenFeatures.REWARDS;
        } catch {}
        try rewards.eligibleSupply() returns (uint256 eligible) {
            summary.eligibleSupply = eligible;
        } catch {}
        try rewards.holderCount() returns (uint256 count) {
            summary.holderCount = count;
        } catch {}
    }

    /// @notice The summaries of several markets, in the order given.
    /// @param tokens The market tokens.
    /// @return summaries One summary per token. Empty for an address that is not a registered market.
    function marketSummaries(address[] calldata tokens) external view returns (MarketSummary[] memory summaries) {
        summaries = new MarketSummary[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            summaries[i] = marketSummary(tokens[i]);
        }
    }

    /// @notice A page of all markets, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's summaries.
    function marketPage(uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketSummary[] memory items)
    {
        total = marketCore.marketCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketSummary[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketSummary(marketCore.marketAt(idx));
        }
    }

    /// @notice A page of the markets one creator launched, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param creator The creator's wallet.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets the creator launched.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's summaries.
    function creatorMarketPage(address creator, uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketSummary[] memory items)
    {
        total = marketCore.creatorMarketCount(creator);
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketSummary[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketSummary(marketCore.creatorMarketAt(creator, idx));
        }
    }

    /// @notice One account's balances and claimable amounts in one market.
    /// @dev Reverts when `token` has no `balanceOf`. Reads from the token's reward accounting and the market's
    /// module are optional and leave their fields zero when they revert. Does not check that `token` is a
    /// registered market.
    /// @param token The market token.
    /// @param account Wallet whose token balance and reward credits are queried.
    /// @return info The account's summary.
    function accountSummary(address token, address account) public view returns (AccountSummary memory info) {
        Types.Market memory market_ = marketCore.market(token);
        info.balance = IERC20Metadata(token).balanceOf(account);
        info.nativeOwed = feeLedger.nativeOwed(account);
        info.quoteOwed = feeLedger.quoteOwed(market_.quote, account);
        RewardBase rewards = RewardBase(token);

        try rewards.withdrawable(0, account) returns (uint256 claimable) {
            info.rewardClaimable = claimable;
        } catch {}
        if (market_.module != address(0)) {
            KraktRewards mod = KraktRewards(payable(market_.module));
            try mod.payoutOwed(account) returns (uint256 owed) {
                info.payoutOwed = owed;
            } catch {}
            try mod.assetOwed(account, market_.quote) returns (uint256 owed) {
                info.failedQuoteOwed = owed;
            } catch {}
            try mod.social() returns (bytes32 idHash, uint64 deadline, uint48, address payoutAcc, uint256) {
                if (idHash != bytes32(0)) {
                    if (payoutAcc == account) {
                        (,,,,, info.socialCreatorOwed) = mod.reserves();
                    }

                    if (payoutAcc == address(0) && block.timestamp > deadline) {
                        try rewards.withdrawable(1, account) returns (uint256 held) {
                            info.heldClaimable = held;
                        } catch {}
                    }
                }
            } catch {}
        }
    }

    /// @notice One account's summaries in several markets, in the order given.
    /// @dev Reverts when any token has no `balanceOf`.
    /// @param tokens The market tokens.
    /// @param account Wallet to query across all supplied markets.
    /// @return infos One summary per token.
    function accountSummaries(address[] calldata tokens, address account) external view returns (AccountSummary[] memory infos) {
        infos = new AccountSummary[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            infos[i] = accountSummary(tokens[i], account);
        }
    }

    /// @notice Legacy binding plus current native credits or open batch units.
    /// @param account Wallet whose referral binding and vault credits are queried.
    /// @param quotes The quote tokens to read. Zero is native ETH.
    /// @return boundReferrer The account's referrer, or zero when none is bound.
    /// @return owed The ETH credit for zero and open-batch raw units for nonzero assets, in the order supplied.
    /// Use batchClaimable on the vault for proceeds that have not been settled yet.
    function referralSummary(address account, address[] calldata quotes)
        external
        view
        returns (address boundReferrer, uint256[] memory owed)
    {
        boundReferrer = referrals.referrerOf(account);
        owed = new uint256[](quotes.length);
        for (uint256 i; i < quotes.length; ++i) {
            owed[i] = feeLedger.quoteOwed(quotes[i], account);
        }
    }

    /// @dev Items left after `offset`, capped at `limit` and `MAX_PAGE`.
    function _pageSize(uint256 total, uint256 offset, uint256 limit) private pure returns (uint256 count) {
        if (offset >= total) return 0;
        count = total - offset;
        if (count > limit) count = limit;
        if (count > MAX_PAGE) count = MAX_PAGE;
    }
}
