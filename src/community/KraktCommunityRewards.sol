// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktRewards} from "../modules/KraktRewards.sol";
import {KraktTakeover} from "./KraktTakeover.sol";

/// @title KraktCommunityRewards
/// @custom:project Krakt
/// @notice Community market rewards with a holder vote to replace the payout manager.
/// @dev The takeover contract changes management authority without rewriting payouts or accrued balances.
contract KraktCommunityRewards is KraktRewards {
    /// @notice The only contract that may replace the manager without the manager's consent.
    KraktTakeover public immutable takeover;

    /// @notice Only the configured takeover contract may execute a vote result.
    error NotTakeover();
    /// @notice The manager tried to relinquish control while a vote was open or awaiting execution.
    error TakeoverPending();

    /// @notice Deploys a rewards implementation for community markets with holder governance.
    /// @param marketCore_ The market registry.
    /// @param hook_ The `KraktHook`.
    /// @param feeLedger_ The `KraktFeeVault`.
    /// @param adapter_ The Uniswap v4 adapter.
    /// @param verifier_ Initial signer of social identity claims.
    /// @param claimWindow_ Social identity claim window, in seconds.
    /// @param governor_ Contract whose owner controls the verifier and the claim window for future launches.
    /// @param takeover_ Nonzero contract authorized to execute successful votes.
    constructor(
        KraktMarket marketCore_,
        address hook_,
        address feeLedger_,
        KraktLiquidity adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_,
        KraktTakeover takeover_
    ) KraktRewards(marketCore_, hook_, feeLedger_, adapter_, verifier_, claimWindow_, governor_) {
        if (address(takeover_) == address(0)) revert InvalidModuleConfig();
        takeover = takeover_;
    }

    /// @notice Assigns management of this market to the winner of a takeover vote.
    /// @dev Only the takeover contract may call. The market must still have a manager.
    /// @param next Incoming manager. Must differ from zero and the market token.
    function setManagerFromTakeover(address next) external {
        if (msg.sender != address(takeover)) revert NotTakeover();
        if (manager == address(0)) revert NotManager();
        _setManager(next);
    }

    /// @inheritdoc KraktRewards
    /// @dev Renunciation is blocked while holders can still vote or execute a successful proposal.
    function renounceManager() public override {
        _requireNoVote();
        super.renounceManager();
    }

    /// @inheritdoc KraktRewards
    /// @dev The manager cannot give away the creator share during a vote or its execution window.
    function giveCreatorShareToHolders() public override {
        _requireNoVote();
        super.giveCreatorShareToHolders();
    }

    /// @dev Reverts while a takeover may still be decided.
    function _requireNoVote() private view {
        if (takeover.takeoverPending(market())) revert TakeoverPending();
    }
}
