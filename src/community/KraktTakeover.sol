// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {Lock} from "@uniswap/v4-core/src/libraries/Lock.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {Types} from "../libraries/Types.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktLock, KraktLockBox} from "../market/KraktLock.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title ITakeoverModule
/// @custom:project Krakt
/// @notice Community module interface for reading and replacing the payout manager.
interface ITakeoverModule {
    /// @notice The contract that may replace the manager after a vote.
    /// @return The takeover contract.
    function takeover() external view returns (address);
    /// @notice The current manager. Zero when nobody manages the coin's fee.
    /// @return Account currently authorized to manage this market.
    function manager() external view returns (address);
    /// @notice Replaces the manager. Only the takeover contract may call.
    /// @param next The new manager.
    function setManagerFromTakeover(address next) external;
}

/// @title KraktTakeover
/// @custom:project Krakt
/// @notice Lets holders of community tokens elect a new manager for creator fees and recipient settings.
/// @dev The module must recognize this contract and still have a manager. Each proposal locks the
/// proposer's threshold as a yes vote. Holders vote by depositing tokens through the voting deadline.
/// Voting weight follows deposits, including tokens acquired after the proposal opened.
/// The candidate must accept, yes votes must exceed no votes and total turnout must meet the saved
/// quorum. Execution checks quorum against the larger of the initial and current holders' supply.
/// Anyone may execute a passing proposal during its execution window. Deposits earn no holder rewards
/// while locked and can be withdrawn after execution, replacement, defeat or expiry.
contract KraktTakeover {
    using SafeERC20 for IERC20;

    /// @dev Upper bounds limit how far back proposal queries must scan, even after timing changes.
    uint48 private constant MAX_VOTING_PERIOD = 14 days;
    uint48 private constant MAX_EXECUTION_WINDOW = 7 days;
    /// @notice Minimum eligible supply for proposing, in token base units. Equals 35% of launch supply.
    uint256 public constant MIN_HOLDERS_SUPPLY = Types.TOTAL_SUPPLY * 35 / 100;
    /// @notice Fraction of eligible supply locked by a proposer in basis points.
    uint16 public constant PROPOSAL_THRESHOLD_BPS = 100;
    /// @notice Maximum proposals open for voting concurrently on a single token.
    uint256 public constant MAX_ACTIVE_PROPOSALS = 10;
    /// @dev Exclude the burn address from eligible supply.
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice A proposal to replace a coin's manager.
    struct Proposal {
        /// @notice The coin.
        address token;
        /// @notice Unix time of the proposal, in seconds.
        uint48 startTime;
        /// @notice Unix time of the last second in which votes count.
        uint48 endTime;
        /// @notice The proposed manager.
        address candidate;
        /// @notice Whether the candidate accepted management before voting closed.
        bool accepted;
        /// @notice Whether the candidate was installed as manager.
        bool executed;
        /// @notice Account that proposed the candidate and locked the threshold.
        address proposer;
        /// @notice Holders' supply at the proposal, in token base units.
        uint128 holdersSupply;
        /// @notice Coins locked for yes, in token base units.
        uint128 yesVotes;
        /// @notice Coins locked for no, in token base units.
        uint128 noVotes;
    }

    /// @notice The market registry.
    KraktMarket public immutable marketCore;
    /// @notice The creator lock, whose unclaimed coins are left out of the holders' supply.
    KraktLock public immutable creatorLock;
    /// @notice Minimum market age for new proposals in seconds. Initially three days.
    uint48 public MIN_MARKET_AGE;
    /// @notice Minimum turnout for new proposals in basis points of eligible supply. Initially 3,500.
    uint16 public QUORUM_BPS;
    /// @notice Voting period in seconds for new proposals.
    uint48 public votingPeriod;
    /// @notice Time in seconds to execute a passed proposal after voting closes.
    uint48 public executionWindow;
    /// @notice Delay in seconds before the same account can propose on the same token again.
    uint48 public proposerCooldown;

    /// @notice Execution and turnout requirements fixed when a proposal opens.
    struct ProposalRules {
        /// @notice Last second in which the proposal can be executed if it passes.
        uint48 executeUntil;
        /// @notice Turnout required at the end of the vote and again at execution, in basis points.
        uint16 quorumBps;
    }

    /// @notice Every proposal by id. Ids start at 1.
    mapping(uint256 id => Proposal proposal) public proposals;
    /// @notice Each proposal's execution deadline and turnout requirement.
    mapping(uint256 id => ProposalRules rules) public proposalRules;
    /// @notice Coins an account locked for yes, in token base units.
    mapping(uint256 id => mapping(address voter => uint256 amount)) public yesLocked;
    /// @notice Coins an account locked for no, in token base units.
    mapping(uint256 id => mapping(address voter => uint256 amount)) public noLocked;
    /// @notice Unix time from which an account may propose again on a coin.
    mapping(address token => mapping(address proposer => uint48 time)) public nextProposalAt;
    /// @notice Unix timestamp of the latest takeover. It supersedes unexecuted proposals opened at or before it.
    mapping(address token => uint48 time) public lastTakeover;
    /// @notice Number of proposals ever made, which is also the latest id.
    uint256 public proposalCount;
    /// @dev The ids of every proposal on a coin, oldest first.
    mapping(address token => uint256[] ids) private _tokenProposals;

    /// @notice The registry owner changed the rules for future proposals.
    /// @param minAge Minimum age of a coin, in seconds.
    /// @param voting Duration of voting, in seconds.
    /// @param execution Duration of execution, in seconds.
    /// @param cooldown Delay before proposing again, in seconds.
    /// @param quorumBps Minimum turnout in basis points.
    event VotingRulesUpdated(uint48 minAge, uint48 voting, uint48 execution, uint48 cooldown, uint16 quorumBps);
    /// @notice A new manager was proposed.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param token Market token governed by the takeover vote.
    /// @param candidate The proposed manager.
    /// @param proposer The account that proposed.
    /// @param endTime Unix time of the last second in which votes count.
    /// @param holdersSupply Holders' supply at the proposal, in token base units.
    event TakeoverProposed(
        uint256 indexed id, address indexed token, address indexed candidate, address proposer, uint48 endTime, uint256 holdersSupply
    );
    /// @notice Votes were cast and locked.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param voter Account that locked voting tokens for this proposal.
    /// @param support True for yes.
    /// @param amount Coins locked, in token base units.
    event TakeoverVoted(uint256 indexed id, address indexed voter, bool support, uint256 amount);
    /// @notice The candidate agreed to serve.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param candidate Nominee who accepted the proposed management role.
    event TakeoverAccepted(uint256 indexed id, address indexed candidate);
    /// @notice The candidate became the coin's manager.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param token Market token governed by the takeover vote.
    /// @param manager The new manager.
    event TakeoverExecuted(uint256 indexed id, address indexed token, address indexed manager);
    /// @notice A voter took their coins back.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param voter Account whose voting tokens were released.
    /// @param amount Coins returned, in token base units.
    event TakeoverWithdrawn(uint256 indexed id, address indexed voter, uint256 amount);

    /// @notice Only the market registry's owner may change voting rules.
    error Unauthorized();
    /// @notice A duration or quorum is outside the permitted range.
    error InvalidVotingRules();
    /// @notice The module does not authorize this takeover contract or no active manager remains.
    error NoTakeover();
    /// @notice The proposer does not hold the threshold, or a vote is zero.
    error NotEnoughVotes();
    /// @notice The proposal is no longer open to votes or candidate acceptance.
    error VotingClosed();
    /// @notice The candidate is not valid, or someone else tries to accept.
    error NotCandidate();
    /// @notice Proposal state or turnout precludes the action, or a required constructor period is zero.
    error NotReady();
    /// @notice The proposer's cooldown on this token has not elapsed.
    error ProposerCooldown();
    /// @notice The coin already has `MAX_ACTIVE_PROPOSALS` proposals in voting.
    error TooManyProposals();
    /// @notice The caller has no coins locked on the proposal.
    error NothingToWithdraw();
    /// @notice The coin is younger than `MIN_MARKET_AGE`.
    error MarketTooYoung();
    /// @notice Eligible supply is below `MIN_HOLDERS_SUPPLY`.
    error TooFewHolders();
    /// @notice A proposal or execution attempted to measure supply while the pool manager was unlocked.
    error PoolManagerUnlocked();

    /// @notice Sets the voting schedule with a three-day minimum age and 35% initial quorum.
    /// @param marketCore_ The market registry.
    /// @param creatorLock_ The creator lock.
    /// @param votingPeriod_ How long votes count, 1 to 14 days in seconds.
    /// @param executionWindow_ How long a passed proposal can be executed, 1 to 7 days in seconds.
    /// @param proposerCooldown_ Wait between two proposals of one account on a coin, 1 to 30 days in seconds.
    constructor(
        KraktMarket marketCore_,
        KraktLock creatorLock_,
        uint48 votingPeriod_,
        uint48 executionWindow_,
        uint48 proposerCooldown_
    ) {
        if (votingPeriod_ == 0 || executionWindow_ == 0) revert NotReady();
        marketCore = marketCore_;
        creatorLock = creatorLock_;
        _setVotingRules(3 days, votingPeriod_, executionWindow_, proposerCooldown_, 3_500);
    }

    /// @notice Updates timing and turnout requirements for future proposals on all participating markets.
    /// @dev Only the market registry owner may call. Recorded deadlines, cooldowns and quorum stay fixed.
    /// @param minAge Minimum age of a coin, 1 to 90 days in seconds.
    /// @param voting Duration of voting, 1 to 14 days in seconds.
    /// @param execution Duration of execution, 1 to 7 days in seconds.
    /// @param cooldown Delay before proposing again, 1 to 30 days in seconds.
    /// @param quorumBps Minimum turnout, 1,000 to 10,000 basis points.
    function setVotingRules(uint48 minAge, uint48 voting, uint48 execution, uint48 cooldown, uint16 quorumBps) external {
        if (msg.sender != marketCore.owner()) revert Unauthorized();
        _setVotingRules(minAge, voting, execution, cooldown, quorumBps);
        emit VotingRulesUpdated(minAge, voting, execution, cooldown, quorumBps);
    }

    /// @dev Enforces the same bounds on initial and updated rules. Existing proposals read their stored terms.
    function _setVotingRules(uint48 minAge, uint48 voting, uint48 execution, uint48 cooldown, uint16 quorumBps) private {
        if (
            minAge < 1 days || minAge > 90 days || voting < 1 days || voting > MAX_VOTING_PERIOD
                || execution < 1 days || execution > MAX_EXECUTION_WINDOW || cooldown < 1 days || cooldown > 30 days
                || quorumBps < 1_000 || quorumBps > Types.BPS
        ) revert InvalidVotingRules();
        MIN_MARKET_AGE = minAge;
        votingPeriod = voting;
        executionWindow = execution;
        proposerCooldown = cooldown;
        QUORUM_BPS = quorumBps;
    }

    /// @notice Proposes a new manager and locks the proposal threshold as a yes vote.
    /// @dev The proposer must approve the threshold. Self-nomination counts as acceptance. Proposal creation
    /// and execution require a locked pool manager to measure eligible supply outside a pool operation.
    /// @param token Market token governed by the takeover vote.
    /// @param candidate The proposed manager. Not zero, the coin or the current manager.
    /// @return id The new proposal's id.
    function propose(address token, address candidate) external returns (uint256 id) {
        Types.Market memory market = marketCore.market(token);
        address manager = _managerOf(market.module);
        if (manager == address(0)) revert NoTakeover();
        if (candidate == address(0) || candidate == token || candidate == manager) revert NotCandidate();
        if (block.timestamp < uint256(market.launchTimestamp) + MIN_MARKET_AGE) revert MarketTooYoung();
        uint48 now_ = uint48(block.timestamp);
        if (now_ < nextProposalAt[token][msg.sender]) revert ProposerCooldown();
        // A proposal made in the second of a takeover would be void at once.
        if (now_ <= lastTakeover[token]) revert NotReady();
        if (activeProposalIds(token).length >= MAX_ACTIVE_PROPOSALS) revert TooManyProposals();
        _requireLocked(market.adapter);

        uint256 supply = holdersSupply(token);
        if (supply < MIN_HOLDERS_SUPPLY) revert TooFewHolders();
        uint256 threshold = _threshold(supply);
        if (IERC20(token).balanceOf(msg.sender) < threshold) revert NotEnoughVotes();

        nextProposalAt[token][msg.sender] = now_ + proposerCooldown;
        id = ++proposalCount;
        _tokenProposals[token].push(id);
        Proposal storage proposal = proposals[id];
        proposal.token = token;
        proposal.startTime = now_;
        proposal.endTime = now_ + votingPeriod;
        proposalRules[id] = ProposalRules(proposal.endTime + executionWindow, QUORUM_BPS);
        proposal.candidate = candidate;
        proposal.proposer = msg.sender;
        proposal.holdersSupply = uint128(supply);
        emit TakeoverProposed(id, token, candidate, msg.sender, proposal.endTime, supply);
        if (candidate == msg.sender) {
            proposal.accepted = true;
            emit TakeoverAccepted(id, candidate);
        }
        // Deposited votes must not accumulate rewards on behalf of the takeover contract.
        if (!RewardBase(token).leftRewards(address(this))) RewardBase(token).leaveRewards();
        _lock(proposal, id, true, threshold);
    }

    /// @notice Locks additional votes until the proposal reaches a terminal state.
    /// @dev The caller must have approved `amount`. Votes add up, and one account may vote on both sides.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @param support True for yes.
    /// @param amount Coins to vote with, in token base units.
    function vote(uint256 id, bool support, uint256 amount) external {
        Proposal storage proposal = proposals[id];
        if (!_open(proposal)) revert VotingClosed();
        if (amount == 0) revert NotEnoughVotes();
        _lock(proposal, id, support, amount);
    }

    /// @notice Records the nominated candidate's consent before voting closes.
    /// @param id Unique identifier assigned when the proposal was opened.
    function accept(uint256 id) external {
        Proposal storage proposal = proposals[id];
        if (msg.sender != proposal.candidate) revert NotCandidate();
        if (!_open(proposal)) revert VotingClosed();
        if (proposal.accepted) return;
        proposal.accepted = true;
        emit TakeoverAccepted(id, msg.sender);
    }

    /// @notice Installs the accepted candidate during the execution window. Anyone may call.
    /// @dev Rechecks turnout using live supply and supersedes all other pending proposals for the token.
    /// @param id Unique identifier assigned when the proposal was opened.
    function execute(uint256 id) external {
        Proposal storage proposal = proposals[id];
        address token = proposal.token;
        if (stateOf(id) != State.Passed) revert NotReady();
        Types.Market memory market = marketCore.market(token);
        _requireLocked(market.adapter);
        // An increase in eligible supply after the vote opened can raise the required turnout.
        if (!_turnoutMet(proposal, holdersSupply(token), proposalRules[id].quorumBps)) revert NotReady();
        if (_managerOf(market.module) == address(0)) revert NoTakeover();
        proposal.executed = true;
        lastTakeover[token] = uint48(block.timestamp);
        ITakeoverModule(market.module).setManagerFromTakeover(proposal.candidate);
        emit TakeoverExecuted(id, token, proposal.candidate);
    }

    /// @notice Withdraws the caller's votes after execution, defeat, expiry or replacement.
    /// @param ids The proposals. Each must be finished and hold coins of the caller.
    function withdraw(uint256[] calldata ids) external {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            State state = stateOf(id);
            if (state == State.None || state == State.Voting || state == State.Passed) revert NotReady();
            uint256 amount = yesLocked[id][msg.sender] + noLocked[id][msg.sender];
            if (amount == 0) revert NothingToWithdraw();
            delete yesLocked[id][msg.sender];
            delete noLocked[id][msg.sender];
            emit TakeoverWithdrawn(id, msg.sender, amount);
            IERC20(proposals[id].token).safeTransfer(msg.sender, amount);
        }
    }

    /// @notice Proposal lifecycle states.
    enum State {
        /// @notice No such proposal.
        None,
        /// @notice Votes count.
        Voting,
        /// @notice Passed under the initial supply snapshot and within the execution window.
        Passed,
        /// @notice The candidate took office through this proposal.
        Executed,
        /// @notice The vote missed quorum, tied, lost or lacked candidate acceptance.
        Failed,
        /// @notice Passed, but not executed in time.
        Expired,
        /// @notice Ended by the takeover of another proposal.
        Replaced
    }

    /// @notice Returns the proposal state, including whether the vote or execution window has closed.
    /// @dev `Passed` uses the initial supply. Execution checks quorum again against the larger of both supplies.
    /// @param id Unique identifier assigned when the proposal was opened.
    /// @return Current proposal phase after applying the voting and execution deadlines.
    function stateOf(uint256 id) public view returns (State) {
        Proposal storage proposal = proposals[id];
        if (proposal.token == address(0)) return State.None;
        if (proposal.executed) return State.Executed;
        if (proposal.startTime <= lastTakeover[proposal.token]) return State.Replaced;
        if (block.timestamp <= proposal.endTime) return State.Voting;
        ProposalRules storage rules = proposalRules[id];
        if (!proposal.accepted || proposal.yesVotes <= proposal.noVotes || !_turnoutMet(proposal, 0, rules.quorumBps)) {
            return State.Failed;
        }
        return block.timestamp <= rules.executeUntil ? State.Passed : State.Expired;
    }

    /// @notice Checks whether the token has an active manager governed by this takeover contract.
    /// @dev This check ignores market age, eligible supply and proposer-specific requirements.
    /// @param token Market token governed by the takeover vote.
    /// @return True when it can.
    function available(address token) external view returns (bool) {
        return _managerOf(marketCore.market(token).module) != address(0);
    }

    /// @notice Checks whether voting or execution remains open for any proposal on `token`.
    /// @param token Market token governed by the takeover vote.
    /// @return True while a proposal is in voting, or passed and not executed yet.
    function takeoverPending(address token) external view returns (bool) {
        uint256[] storage ids = _tokenProposals[token];
        uint48 replacedThrough = lastTakeover[token];
        for (uint256 i = ids.length; i != 0; --i) {
            uint256 id = ids[i - 1];
            // A newer proposal can end first. Only start times are ordered.
            uint48 start = proposals[id].startTime;
            if (start <= replacedThrough || block.timestamp > uint256(start) + MAX_VOTING_PERIOD + MAX_EXECUTION_WINDOW) break;
            if (block.timestamp > proposalRules[id].executeUntil) continue;
            State state = stateOf(id);
            if (state == State.Voting || state == State.Passed) return true;
        }
        return false;
    }

    /// @notice Computes the eligible supply used for proposal thresholds and turnout.
    /// @dev Excludes token, burn and protocol balances listed below, plus unclaimed creator allocations up
    /// to the balance of the lock box. Tokens deposited for votes remain in eligible supply.
    /// @param token Market token governed by the takeover vote.
    /// @return supply The holders' supply, in token base units.
    function holdersSupply(address token) public view returns (uint256 supply) {
        RewardBase coin = RewardBase(token);
        address[9] memory outside = [
            token, DEAD, coin.factory(), coin.adapter(), coin.poolManager(), coin.hook(), coin.feeLedger(), coin.router(), coin.module()
        ];
        supply = coin.totalSupply();
        for (uint256 i; i < outside.length; ++i) {
            supply -= coin.balanceOf(outside[i]);
        }
        address box = creatorLock.boxFor(token);
        if (box.code.length != 0) {
            KraktLockBox lockBox = KraktLockBox(payable(box));
            uint256 locked = uint256(lockBox.amount()) - lockBox.claimed();
            uint256 held = coin.balanceOf(box);
            supply -= locked < held ? locked : held;
        }
    }

    /// @notice Returns the current token deposit required to propose a new manager.
    /// @param token Market token governed by the takeover vote.
    /// @return The threshold, in token base units.
    function proposalThreshold(address token) external view returns (uint256) {
        return _threshold(holdersSupply(token));
    }

    /// @notice Number of proposals ever made on `token`.
    /// @param token Market token governed by the takeover vote.
    /// @return Number of proposals recorded for this market token.
    function tokenProposalCount(address token) external view returns (uint256) {
        return _tokenProposals[token].length;
    }

    /// @notice The id of a proposal on `token`, oldest first.
    /// @param token Market token governed by the takeover vote.
    /// @param index Zero-based position, below `tokenProposalCount`.
    /// @return The proposal id.
    function tokenProposalAt(address token, uint256 index) external view returns (uint256) {
        return _tokenProposals[token][index];
    }

    /// @notice Returns proposals still accepting votes on `token`, newest first. At most `MAX_ACTIVE_PROPOSALS`.
    /// @param token Market token governed by the takeover vote.
    /// @return ids The proposal ids.
    function activeProposalIds(address token) public view returns (uint256[] memory ids) {
        uint256[] storage all = _tokenProposals[token];
        ids = new uint256[](MAX_ACTIVE_PROPOSALS);
        uint256 found;
        uint48 replacedThrough = lastTakeover[token];
        for (uint256 i = all.length; i != 0; --i) {
            uint256 id = all[i - 1];
            Proposal storage proposal = proposals[id];
            // At most ten new proposals per day between takeovers. Older votes may last longer than newer votes.
            uint48 start = proposal.startTime;
            if (start <= replacedThrough || block.timestamp > uint256(start) + MAX_VOTING_PERIOD) break;
            if (block.timestamp <= proposal.endTime) ids[found++] = id;
        }
        assembly ("memory-safe") {
            mstore(ids, found)
        }
    }

    /// @dev Transfers voting tokens into custody and credits the selected side and voter.
    function _lock(Proposal storage proposal, uint256 id, bool support, uint256 amount) private {
        if (support) {
            yesLocked[id][msg.sender] += amount;
            proposal.yesVotes += uint128(amount);
        } else {
            noLocked[id][msg.sender] += amount;
            proposal.noVotes += uint128(amount);
        }
        emit TakeoverVoted(id, msg.sender, support, amount);
        // More than the caller holds reverts here, so the counts above never exceed the supply.
        IERC20(proposal.token).safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @dev Whether votes on a proposal still count.
    function _open(Proposal storage proposal) private view returns (bool) {
        address token = proposal.token;
        return token != address(0) && !proposal.executed && block.timestamp <= proposal.endTime
            && proposal.startTime > lastTakeover[token];
    }

    /// @dev Compares turnout against the greater of the initial and live supply without rounding down quorum.
    function _turnoutMet(Proposal storage proposal, uint256 live, uint16 quorumBps) private view returns (bool) {
        uint256 supply = proposal.holdersSupply;
        if (live > supply) supply = live;
        return (uint256(proposal.yesVotes) + proposal.noVotes) * Types.BPS >= supply * quorumBps;
    }

    /// @dev Rounds the proposal deposit down to a whole token base unit.
    function _threshold(uint256 supply) private pure returns (uint256) {
        return supply * PROPOSAL_THRESHOLD_BPS / Types.BPS;
    }

    /// @dev Returns zero when the module is absent or does not recognize this takeover contract.
    function _managerOf(address module) private view returns (address) {
        if (module.code.length == 0) return address(0);
        (bool ok, bytes memory data) = module.staticcall(abi.encodeCall(ITakeoverModule.takeover, ()));
        if (!ok || data.length != 32 || abi.decode(data, (uint256)) != uint160(address(this))) return address(0);
        return ITakeoverModule(module).manager();
    }

    /// @dev Reverts while the pool manager of the coin's pool is unlocked.
    function _requireLocked(address adapter) private view {
        address poolManager = address(KraktLiquidity(payable(adapter)).poolManager());
        if (IExttload(poolManager).exttload(Lock.IS_UNLOCKED_SLOT) != bytes32(0)) revert PoolManagerUnlocked();
    }
}
