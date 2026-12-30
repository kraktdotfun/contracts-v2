// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktFeeVault} from "../fees/KraktFeeVault.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLock, KraktLockBox} from "../market/KraktLock.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktRewards} from "../modules/KraktRewards.sol";
import {RewardBase, TokenFeatures} from "../tokens/RewardBase.sol";

/// @title KraktProfileLens
/// @custom:project Krakt
/// @notice Reads a market's configuration, reward reserves, holder data and creator vesting schedule.
contract KraktProfileLens {
    using StateLibrary for IPoolManager;

    /// @notice Protocol release number.
    uint8 public constant PROTOCOL_RELEASE = Types.PROTOCOL_RELEASE;
    /// @notice Most items one page returns.
    uint256 public constant MAX_PAGE = 100;

    /// @notice A market's settings, fee lanes, reserves, creator lock and locked liquidity.
    struct MarketProfile {
        /// @notice The market token. Zero when the address is not a registered market.
        address token;
        /// @notice The quote token, or zero for native ETH.
        address quote;
        /// @notice The wallet that launched the market.
        address creator;
        /// @notice The market's fee module, or zero.
        address module;
        /// @notice Launch time, in seconds since the Unix epoch. The market trades from this time on.
        uint64 launchTimestamp;
        /// @notice Target value of the full supply in raw quote units before tick rounding.
        uint256 startCap;
        /// @notice Launch feature mask. Bits 0, 1 and 2 denote rewards at launch, conversion and social escrow
        /// respectively.
        uint8 features;
        /// @notice The market's launch type id.
        bytes32 typeId;
        /// @notice Platform fee on each trade, in basis points of the trade's quote amount.
        uint16 protocolFeeBps;
        /// @notice Creator fee on each trade, in basis points of the trade's quote amount.
        uint16 projectFeeBps;
        /// @notice True for registered markets because the token metadata is fixed at launch.
        bool metadataImmutable;
        /// @notice True when there is no module or its payout manager is unset. This flag describes wallet
        /// management only.
        bool isFullyImmutable;
        /// @notice Share paid to the payout wallets or the social identity.
        uint16 payoutBps;
        /// @notice Share paid to holders, in the quote.
        uint16 rewardBps;
        /// @notice Manager of the wallet payout lane. Zero for a social identity lane, no payout lane, or after
        /// renouncing.
        address manager;
        /// @notice Initial payout configuration (0) or permanent redirection to holders (3).
        uint8 creatorTarget;
        /// @notice The current payout wallets.
        address[] recipients;
        /// @notice Each payout wallet's share, in basis points of the payout lane, in the order of `recipients`.
        uint16[] recipientShares;
        /// @notice Reserved for ABI compatibility. Always false.
        bool takeoverActive;
        /// @notice Hash of the social identity. Zero when the market has no social identity lane.
        bytes32 identityHash;
        /// @notice Time by which the first payout account must be verified, in seconds since the Unix epoch.
        uint64 claimDeadline;
        /// @notice The verified social identity payout account. Zero until the first claim.
        address payoutAccount;
        /// @notice Quote distributed on the escrow stream while the social identity was unclaimed, in quote base
        /// units. Part of `holderReserve`.
        uint256 escrowTotal;
        /// @notice Quote owed to the verified social identity payout account, in quote base units.
        uint256 creatorOwed;
        /// @notice Quote distributed to holders on any reward stream and not yet paid, plus failed quote payouts to
        /// holders.
        uint256 holderReserve;
        /// @notice Quote credited to payout wallets and not yet paid.
        uint256 payoutReserve;
        /// @notice Quote for stream 0 holder rewards that could not be distributed yet.
        uint256 rewardWaiting;
        /// @notice Creator fees held in the fee ledger and not yet sent to the module, in quote base units.
        uint256 unsweptProjectFees;
        /// @notice The market's creator lock box. Zero when none was deployed.
        address lockBox;
        /// @notice Market tokens locked at the start, in token base units.
        uint128 lockedAmount;
        /// @notice Locked market tokens already claimed, in token base units.
        uint128 lockedClaimed;
        /// @notice Time at which the locked tokens start to unlock, in seconds since the Unix epoch.
        uint64 unlockAt;
        /// @notice Time at which all locked tokens are unlocked, in seconds since the Unix epoch. Equal to
        /// `unlockAt` when there is no vesting.
        uint64 vestEnd;
        /// @notice Liquidity of the launch position, which holds the whole supply from the launch price to the end
        /// of the usable tick range.
        uint128 launchLiquidity;
        /// @notice The launch position's liquidity when it is in range at the current price, else zero. Liquidity
        /// added by others is not counted.
        uint128 activeLockedLiquidity;
    }

    /// @notice One listed holder and what it can withdraw.
    struct HolderInfo {
        /// @notice The holder.
        address account;
        /// @notice The holder's market token balance, in token base units.
        uint256 balance;
        /// @notice Holder rewards on stream 0 the holder has earned and not yet been paid, in quote base units.
        uint256 rewardClaimable;
        /// @notice Social identity escrow rewards on stream 1 the holder can withdraw, in quote base units. Zero
        /// unless the market has a social identity lane whose claim deadline passed with no payout account
        /// verified.
        uint256 heldClaimable;
    }

    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @notice The fee ledger that holds creator fees until they reach the module.
    KraktFeeVault public immutable feeLedger;
    /// @notice The creator lock factory. Zero when not deployed on this chain.
    KraktLock public immutable creatorLock;

    /// @notice Connects the profile reader to the market records and creator lock.
    /// @param marketCore_ The market registry.
    /// @param feeLedger_ The fee ledger.
    /// @param creatorLock_ The creator lock factory, or zero.
    constructor(KraktMarket marketCore_, KraktFeeVault feeLedger_, KraktLock creatorLock_) {
        marketCore = marketCore_;
        feeLedger = feeLedger_;
        creatorLock = creatorLock_;
    }

    /// @notice Reads launch settings, reward reserves, creator vesting and launch liquidity.
    /// @dev An unregistered token returns an empty profile. A failed optional feature read leaves the mask at zero.
    /// @param token The market token.
    /// @return p The market's profile.
    function marketProfile(address token) public view returns (MarketProfile memory p) {
        Types.Market memory m = marketCore.market(token);
        if (m.token != token || token == address(0)) return p;

        p.token = token;
        p.quote = m.quote;
        p.creator = m.creator;
        p.module = m.module;
        p.launchTimestamp = m.launchTimestamp;
        p.startCap = m.startCap;
        p.typeId = m.typeId;
        p.protocolFeeBps = m.protocolFeeBps;
        p.projectFeeBps = m.projectFeeBps;
        p.metadataImmutable = true;
        p.unsweptProjectFees = feeLedger.projectOwed(token);

        if (m.module != address(0)) {
            _fillModule(p, KraktRewards(payable(m.module)));
        }
        p.isFullyImmutable = m.module == address(0) || p.manager == address(0);

        try RewardBase(token).features() returns (uint8 set) {
            p.features = set;
        } catch {}

        try RewardBase(token).rewardsOn() returns (bool on) {
            if (on) p.features |= TokenFeatures.REWARDS;
        } catch {}

        if (address(creatorLock) != address(0)) {
            address box = creatorLock.boxFor(token);
            if (box.code.length != 0) {
                KraktLockBox b = KraktLockBox(payable(box));
                p.lockBox = box;
                p.lockedAmount = b.amount();
                p.lockedClaimed = b.claimed();
                p.unlockAt = b.unlockAt();
                p.vestEnd = b.vestEnd();
            }
        }

        KraktLiquidity adapter = KraktLiquidity(payable(m.adapter));
        KraktLiquidity.MarketLiquidity memory ml = adapter.marketLiquidity(token);
        p.launchLiquidity = ml.launch.liquidity;
        (uint160 sqrtPrice,,,) = adapter.poolManager().getSlot0(PoolId.wrap(m.marketId));
        p.activeLockedLiquidity = adapter.lockedLiquidityAt(token, sqrtPrice);
    }

    /// @notice The profiles of several markets, in the order given.
    /// @param tokens The market tokens.
    /// @return items One profile per token. Empty for an address that is not a registered market.
    function marketProfiles(address[] calldata tokens) external view returns (MarketProfile[] memory items) {
        items = new MarketProfile[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            items[i] = marketProfile(tokens[i]);
        }
    }

    /// @notice A page of all market profiles, in launch order or newest first.
    /// @dev Returns no items when `offset` is not below `total`.
    /// @param offset Number of markets to skip from the start of the chosen order.
    /// @param limit Most markets to return. Capped at `MAX_PAGE`.
    /// @param descending True for newest first.
    /// @return total Number of markets.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's profiles.
    function marketProfilesPage(uint256 offset, uint256 limit, bool descending)
        external
        view
        returns (uint256 total, uint256 nextOffset, MarketProfile[] memory items)
    {
        total = marketCore.marketCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new MarketProfile[](count);
        for (uint256 i; i < count; ++i) {
            uint256 idx = descending ? total - 1 - (offset + i) : offset + i;
            items[i] = marketProfile(marketCore.marketAt(idx));
        }
    }

    /// @notice Reads a page of indexed reward holders and their stream balances.
    /// @dev The index excludes balances below MIN_INDEX_BALANCE and can reorder on transfers. Use the same block
    /// for all pages. Escrow balances are available only for two-stream markets.
    /// @param token The market token.
    /// @param offset Number of holders to skip.
    /// @param limit Most holders to return. Capped at `MAX_PAGE`.
    /// @return total Number of listed holders.
    /// @return nextOffset `offset` plus the number of items returned.
    /// @return items The page's holders.
    function holdersPage(address token, uint256 offset, uint256 limit)
        external
        view
        returns (uint256 total, uint256 nextOffset, HolderInfo[] memory items)
    {
        RewardBase rewards = RewardBase(token);

        uint8 streams;
        try rewards.streams() returns (uint8 streamCount) {
            streams = streamCount;
        } catch {}
        if (streams == 0) return (0, 0, new HolderInfo[](0));
        total = rewards.holderCount();
        uint256 count = _pageSize(total, offset, limit);
        nextOffset = offset + count;
        items = new HolderInfo[](count);

        bool escrowClaimable;
        address modAddr = marketCore.market(token).module;
        if (streams > 1 && modAddr != address(0)) {
            KraktRewards mod = KraktRewards(payable(modAddr));
            try mod.social() returns (bytes32 idHash, uint64 deadline, uint48, address payoutAcc, uint256) {
                if (idHash != bytes32(0) && payoutAcc == address(0) && block.timestamp > deadline) {
                    escrowClaimable = true;
                }
            } catch {}
        }

        for (uint256 i; i < count; ++i) {
            address account = rewards.holderAt(offset + i);
            uint256 bal = IERC20(token).balanceOf(account);
            uint256 r0 = rewards.withdrawable(0, account);
            uint256 r1 = escrowClaimable ? rewards.withdrawable(1, account) : 0;
            items[i] = HolderInfo(account, bal, r0, r1);
        }
    }

    /// @dev Copies the module's lane settings, manager, social identity state, reserves and payout wallets into
    /// `p`.
    function _fillModule(MarketProfile memory p, KraktRewards mod) private view {
        (p.payoutBps, p.rewardBps,, p.creatorTarget) = mod.laneConfig();
        p.manager = mod.manager();
        (p.identityHash, p.claimDeadline,, p.payoutAccount,) = mod.social();
        (p.holderReserve, p.payoutReserve, p.rewardWaiting, p.escrowTotal,, p.creatorOwed) = mod.reserves();
        uint256 count = mod.recipientCount();
        p.recipients = new address[](count);
        p.recipientShares = new uint16[](count);
        for (uint256 i; i < count; ++i) {
            address r = mod.recipientAt(i);
            p.recipients[i] = r;
            p.recipientShares[i] = mod.payoutShare(r);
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
