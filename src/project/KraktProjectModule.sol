// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktRewards} from "../modules/KraktRewards.sol";
import {Types} from "../libraries/Types.sol";
import {IWorkTool} from "./PoolTool.sol";

/// @title IToolInit
/// @custom:project Krakt
/// @notice One-time set-up of a project tool.
interface IToolInit {
    /// @notice Sets up a buyback or liquidity tool.
    function initialize() external;

    /// @notice Sets up the market's own NFT collection.
    /// @param data The encoded `KraktCollection.Settings` and `KraktCoinNft.Rules`.
    function initialize(bytes calldata data) external;
}

/// @title KraktProjectModule
/// @custom:project Krakt
/// @notice Allocates project creator fees among token holders, wallets and optional project tools.
/// @dev Buybacks, locked liquidity and NFT rewards use dedicated tool clones as payout recipients.
///      The manager must announce a split before activating it. The holder allocation cannot decrease.
///      Changes to the creator fee rate itself use the separate launch limits.
contract KraktProjectModule is KraktRewards {
    /// @notice Number of tools. Index 0 is buyback and burn, 1 locked liquidity, 2 the market's own NFTs.
    uint256 public constant TOOLS = 3;
    /// @notice Time, in seconds, between announcing a new split and the earliest moment it can start.
    uint256 public constant SPLIT_DELAY = 48 hours;
    /// @notice Time, in seconds, after that moment in which an announced split can still start.
    uint256 public constant SPLIT_WINDOW = 7 days;
    /// @dev Index of the market's own NFTs.
    uint256 private constant NFTS = 2;
    /// @dev Extra gas for an ETH payment to a tool, whose receiving code runs behind a proxy.
    uint256 private constant TOOL_RECEIVE_GAS = 30_000;

    /// @notice How creator fees are divided. The wallet and tool shares divide what holders do not get, and together must
    /// total 10,000 basis points.
    struct Split {
        /// @notice Share of creator fees for holders, in basis points. Never less than the current one. At 10,000 the
        /// wallets and tools below get nothing.
        uint16 rewardBps;
        /// @notice Up to five distinct wallets.
        address[] wallets;
        /// @notice Share of each wallet, in basis points.
        uint16[] walletShares;
        /// @notice Share of each tool, in basis points, by tool index. Zero for a tool that gets nothing.
        uint16[3] toolShares;
    }

    /// @notice The launch configuration of a Project market, encoded as a single tuple.
    /// @dev The first five fields are those of `KraktRewards.Config`, which the factory reads. A social identity cannot
    /// be combined with tools.
    struct ProjectConfig {
        /// @notice Share of creator fees divided by the split below, in basis points.
        uint16 payoutBps;
        /// @notice Share of creator fees for holders, in basis points. Together with `payoutBps` this must total 10,000.
        uint16 rewardBps;
        /// @notice Hash of the social identity to pay instead of a split, or zero.
        bytes32 identityHash;
        /// @notice Wallets of the split.
        address[] recipients;
        /// @notice Shares of those wallets, in basis points.
        uint16[] shares;
        /// @notice Shares of the tools, in basis points, by tool index.
        uint16[3] toolShares;
        /// @notice The encoded `KraktCollection.Settings` and `KraktCoinNft.Rules` of the market's own NFTs, or empty.
        bytes nfts;
    }

    /// @dev Implementation of the buyback tool.
    address private immutable _buyback;
    /// @dev Implementation of the liquidity tool.
    address private immutable _liquidity;
    /// @dev Implementation of the market's own NFTs. Zero when this module does not offer them.
    address private immutable _nfts;

    /// @notice This market's tools, by tool index. Zero for one never used.
    address[3] public tools;
    /// @notice Whether an address is one of this market's tools.
    mapping(address account => bool) public isTool;
    /// @notice Hash of the announced split, or zero.
    bytes32 public announcedSplit;
    /// @notice Unix time, in seconds, from which the announced split can start.
    uint64 public splitStartsAt;
    /// @dev Counter that rotates automatic work between payouts and tools.
    uint8 private _turn;

    /// @notice A tool was created for this market.
    /// @param index The tool index.
    /// @param tool Contract deployed in the specified project tool slot.
    event ToolCreated(uint256 indexed index, address tool);
    /// @notice The manager announced a new split.
    /// @param split Proposed allocation of future project fees.
    /// @param startsAt Unix time, in seconds, from which it can start.
    event SplitAnnounced(Split split, uint256 startsAt);
    /// @notice The announced split was called off.
    event SplitCancelled();
    /// @notice A tool's automatic step failed. It is tried again later.
    /// @param tool Project tool whose automatic call failed.
    event ToolFailed(address indexed tool);

    /// @notice A split that was not announced, not at least `SPLIT_DELAY` ago, or too long ago.
    error SplitNotReady();
    /// @notice A split on a Project market has to be announced first. See `announceSplit`.
    error AnnounceFirst();

    /// @notice Deploys the implementation that every Project market's module clones.
    /// @param marketCore_ The market registry.
    /// @param hook_ The `KraktHook`.
    /// @param feeLedger_ The `KraktFeeVault`.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param verifier_ Initial signer of social identity claims.
    /// @param claimWindow_ Social identity claim window, in seconds.
    /// @param governor_ Contract whose owner may change the verifier.
    /// @param tools_ The tool implementations, by tool index. The last may be zero for a module without own NFTs, so that
    /// Coin + NFT launches can be switched off on their own.
    constructor(
        KraktMarket marketCore_,
        address hook_,
        address feeLedger_,
        KraktLiquidity adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_,
        address[3] memory tools_
    ) KraktRewards(marketCore_, hook_, feeLedger_, adapter_, verifier_, claimWindow_, governor_) {
        for (uint256 i; i < TOOLS; ++i) {
            if (tools_[i].code.length == 0 && (i != NFTS || tools_[i] != address(0))) revert InvalidModuleConfig();
        }
        (_buyback, _liquidity, _nfts) = (tools_[0], tools_[1], tools_[2]);
    }

    /// @notice Records the manager's proposed allocation and resets the activation delay.
    /// @dev Stores a hash of the encoded split. Allocation checks occur on activation.
    /// @param split Proposed reward, wallet and tool shares.
    function announceSplit(Split calldata split) external {
        if (msg.sender != manager) revert NotManager();
        announcedSplit = keccak256(abi.encode(split));
        splitStartsAt = uint64(block.timestamp + SPLIT_DELAY);
        emit SplitAnnounced(split, splitStartsAt);
    }

    /// @notice Cancels the pending allocation. Only the manager may call.
    function cancelSplit() external {
        if (msg.sender != manager) revert NotManager();
        if (announcedSplit == bytes32(0)) revert SplitNotReady();
        delete announcedSplit;
        emit SplitCancelled();
    }

    /// @notice Activates a previously announced split after settling accrued fees under the old allocation.
    /// @dev Only the manager may activate from `splitStartsAt` through `splitStartsAt + SPLIT_WINDOW`, inclusive.
    ///      Increasing the holder share may activate token rewards. Existing holders can use `indexHolders`
    ///      to join automatic payouts without transferring tokens.
    /// @param split Exact allocation supplied to `announceSplit`.
    function startSplit(Split calldata split) external nonReentrant {
        uint256 startsAt = splitStartsAt;
        if (announcedSplit != keccak256(abi.encode(split)) || block.timestamp < startsAt || block.timestamp > startsAt + SPLIT_WINDOW) {
            revert SplitNotReady();
        }
        _settleForManager();
        // A tool cannot claim by itself, so each gets its credit now, in case the new split leaves it out. One that cannot
        // be paid keeps it for `payWallet`.
        for (uint256 i; i < TOOLS; ++i) {
            if (payoutOwed[tools[i]] != 0) _payWallet(tools[i]);
        }
        delete announcedSplit;
        (address[] memory accounts, uint16[] memory shares) = _withTools(split.wallets, split.walletShares, split.toolShares);
        _setRecipients(accounts, shares);
        uint16 rewardBps = split.rewardBps;
        uint16 current = laneConfig.rewardBps;
        if (rewardBps < current || rewardBps > Types.BPS) revert InvalidModuleConfig();
        uint16 payoutBps = uint16(Types.BPS) - rewardBps;
        if (rewardBps != current) {
            _holderRewardsOn();
            laneConfig = LaneConfig(payoutBps, rewardBps, true, TARGET_WALLETS);
        }
        marketCore.emitMarketConfigured(
            market(), msg.sender, payoutBps, rewardBps, TARGET_WALLETS, accounts, shares, bytes32(0), 0
        );
    }

    /// @notice Reverts with `AnnounceFirst` for every recipient and share array.
    /// @dev Project markets require `announceSplit` followed by `startSplit` to change recipients.
    function setRecipients(address[] calldata, uint16[] calldata) public pure override {
        revert AnnounceFirst();
    }

    /// @notice Reverts with `AnnounceFirst`. Increasing the holder share requires the split announcement process.
    function giveCreatorShareToHolders() public pure override {
        revert AnnounceFirst();
    }

    /// @notice Whether a market without a creator fee may use this module. The factory asks the implementation.
    /// @return True for a module that offers the market's own NFTs, which need no fee.
    function worksWithoutFee() external view returns (bool) {
        return _nfts != address(0);
    }

    /// @inheritdoc KraktRewards
    function hasReadyWork() public view override returns (bool) {
        return super.hasReadyWork() || _readyTool(0) != address(0);
    }

    /// @dev Alternates payout opportunities with a rotating tool selection. A failed `work` call emits
    ///      `ToolFailed` and leaves the tool available for future trades.
    function _work() internal override returns (bool) {
        uint256 turn = _turn;
        _turn = uint8((turn + 1) % (2 * TOOLS));
        if (turn & 1 == 1) {
            address tool = _readyTool(turn >> 1);
            if (tool != address(0)) {
                try IWorkTool(tool).work() {}
                catch {
                    emit ToolFailed(tool);
                }
                return hasReadyWork();
            }
        }
        return super._work() || _readyTool(0) != address(0);
    }

    /// @dev The first tool with work to do, looking from place `first` on: buyback, liquidity, own NFTs. Zero
    /// when there is none.
    function _readyTool(uint256 first) private view returns (address tool) {
        for (uint256 i; i < TOOLS; ++i) {
            tool = tools[(first + i) % TOOLS];
            if (tool != address(0) && IWorkTool(tool).hasWork()) return tool;
        }
        return address(0);
    }

    /// @inheritdoc KraktRewards
    function _readConfig(bytes calldata config) internal virtual override returns (Config memory cfg) {
        ProjectConfig memory p = abi.decode(config, (ProjectConfig));
        (cfg.payoutBps, cfg.rewardBps, cfg.identityHash) = (p.payoutBps, p.rewardBps, p.identityHash);
        // A type with NFTs always has them, from the launch on, also when no part of the fees goes to their holders.
        if ((_nfts == address(0)) != (p.nfts.length == 0)) revert InvalidModuleConfig();
        if (p.nfts.length != 0) IToolInit(_create(NFTS, _nfts)).initialize(p.nfts);
        (cfg.recipients, cfg.shares) = _withTools(p.recipients, p.shares, p.toolShares);
    }

    /// @dev The payout list of a split: its wallets, then each tool with a share. Creates tools used for the first time.
    function _withTools(address[] memory wallets, uint16[] memory walletShares, uint16[3] memory toolShares)
        private
        returns (address[] memory accounts, uint16[] memory shares)
    {
        uint256 count = wallets.length;
        if (count != walletShares.length || count > MAX_RECIPIENTS) revert InvalidModuleConfig();
        uint256 total = count;
        for (uint256 i; i < TOOLS; ++i) {
            if (toolShares[i] != 0) ++total;
        }
        accounts = new address[](total);
        shares = new uint16[](total);
        for (uint256 i; i < count; ++i) {
            (accounts[i], shares[i]) = (wallets[i], walletShares[i]);
        }
        for (uint256 i; i < TOOLS; ++i) {
            if (toolShares[i] == 0) continue;
            (accounts[count], shares[count]) = (_tool(i), toolShares[i]);
            ++count;
        }
    }

    /// @dev This market's tool at `index`, created on first use. The market's own NFTs can only be created at launch.
    function _tool(uint256 index) private returns (address tool) {
        tool = tools[index];
        if (tool != address(0)) return tool;
        if (index == NFTS) revert InvalidModuleConfig();
        tool = _create(index, index == 0 ? _buyback : _liquidity);
        IToolInit(tool).initialize();
    }

    /// @dev Clones a tool for this market. The caller sets it up.
    function _create(uint256 index, address implementation) private returns (address tool) {
        if (implementation == address(0)) revert InvalidModuleConfig();
        tool = Clones.cloneWithImmutableArgs(implementation, abi.encode(market(), quote(), address(this), minPayout()));
        tools[index] = tool;
        isTool[tool] = true;
        emit ToolCreated(index, tool);
    }

    /// @inheritdoc KraktRewards
    function _maxRecipients() internal pure override returns (uint256) {
        return MAX_RECIPIENTS + TOOLS;
    }

    /// @inheritdoc KraktRewards
    function _autoNativeGas(address to) internal view override returns (uint256) {
        return isTool[to] ? TOOL_RECEIVE_GAS : super._autoNativeGas(to);
    }
}
