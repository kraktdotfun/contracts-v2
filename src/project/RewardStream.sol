// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {IWorkTool, ToolClone} from "./PoolTool.sol";

/// @title RewardStream
/// @custom:project Krakt
/// @notice Distributes quote asset deposits over time in proportion to the active shares.
/// @dev When a deposit qualifies, the remaining stream and deposit are spread over the current `PERIOD()`.
///      Time without shares extends the end of the stream. Rounding residuals remain reserved.
abstract contract RewardStream is ToolClone, IWorkTool {
    using SafeERC20 for IERC20;

    /// @notice Registry shared by every NFT reward tool, including existing market clones.
    KraktMarket public immutable marketCore;
    /// @dev New money smaller than a tenth of what is still to pay waits up to this long, in seconds, so tiny payments
    /// cannot stretch the period again and again.
    uint256 private constant SMALL_WAIT = 1 days;
    /// @dev Fixed-point scale of the money earned by one share.
    uint256 private constant SCALE = 1 << 128;
    /// @dev Fixed-point scale of the money paid per second.
    uint256 private constant RATE_SCALE = 1 << 64;

    /// @dev Money earned by one share since the start, times `SCALE`.
    uint256 internal _perShare;
    /// @dev Money paid out per second, times `RATE_SCALE`.
    uint256 private _rate;
    /// @dev Money received that is still owed to shares or still to be paid out.
    uint256 private _reserved;
    /// @dev Unix time, in seconds, up to which `_perShare` is worked out.
    uint64 private _updatedAt;
    /// @dev Unix time, in seconds, at which the current period ends.
    uint64 private _endsAt;
    /// @dev Unix time, in seconds, at which new money last started a period.
    uint64 private _startedAt;

    /// @notice A deposit started or renewed the reward stream.
    /// @param added Newly reserved quote amount in base units.
    /// @param endsAt Scheduled end time in Unix seconds, subject to later deposits and time without shares.
    event StreamStarted(uint256 added, uint256 endsAt);

    /// @notice There is nothing to pay.
    error NothingToClaim();
    /// @notice Sending native ETH failed.
    error TransferFailed();

    /// @notice Binds the implementation and its clones to the market registry.
    /// @param marketCore_ Registry that supplies the duration for each new payout period.
    constructor(KraktMarket marketCore_) {
        marketCore = marketCore_;
    }

    /// @notice Duration in seconds for the next funded period. A change alone leaves current accrual untouched.
    /// @return The duration configured by the registry owner.
    function PERIOD() public view returns (uint256) {
        return marketCore.nftRewardDuration();
    }

    /// @notice Money received but not yet taken into a payout period, in quote base units.
    /// @return Unreserved balance in quote base units, floored at zero.
    function waiting() public view returns (uint256) {
        uint256 held = _quoteBalance();
        return held > _reserved ? held - _reserved : 0;
    }

    /// @notice Reports the stored stream schedule before any pending deposits or idle time adjustments.
    /// @return perSecond Aggregate quote rate in whole base units per second, zero after the scheduled end.
    /// @return endsAt Scheduled end time in Unix seconds.
    function stream() external view returns (uint256 perSecond, uint256 endsAt) {
        return (block.timestamp < _endsAt ? _rate / RATE_SCALE : 0, _endsAt);
    }

    /// @notice Accrues rewards for the current shares and incorporates eligible deposits. Anyone may call.
    function sync() external {
        _sync(_shares());
    }

    /// @inheritdoc IWorkTool
    /// @dev Moves no money, so it is safe in the middle of any trade.
    function work() external onlyModule returns (bool more) {
        _sync(_shares());
        return false;
    }

    /// @inheritdoc IWorkTool
    /// @dev False while nobody has a share and while a small sum waits, so trades carry no empty turn.
    function hasWork() external view returns (bool) {
        if (_shares() == 0) return false;
        (uint256 added,) = _toTakeIn();
        return added != 0;
    }

    /// @dev `_perShare` as it stands now with `shares` in total.
    function _perShareNow(uint256 shares) internal view returns (uint256) {
        if (shares == 0) return _perShare;
        uint256 until = block.timestamp < _endsAt ? block.timestamp : _endsAt;
        if (until <= _updatedAt) return _perShare;
        return _perShare + Math.mulDiv(_rate * (until - _updatedAt), SCALE / RATE_SCALE, shares);
    }

    /// @dev Money earned by `shares` since `entry`, rounded down.
    function _earned(uint256 shares, uint256 entry, uint256 nowPerShare) internal pure returns (uint256) {
        return Math.mulDiv(shares, nowPerShare - entry, SCALE);
    }

    /// @dev Accrues rewards before changing the share supply, then restarts the schedule for eligible deposits.
    /// @param shares Total shares active during the elapsed interval.
    function _sync(uint256 shares) internal {
        _advance(shares);
        if (shares == 0) return;
        (uint256 added, uint256 left) = _toTakeIn();
        if (added == 0) return;
        uint256 duration = PERIOD();
        _reserved += added;
        _rate = (left + added * RATE_SCALE) / duration;
        _startedAt = uint64(block.timestamp);
        _endsAt = uint64(block.timestamp + duration);
        emit StreamStarted(added, _endsAt);
    }

    /// @dev Accrues rewards or postpones the end of the stream while the share supply is zero.
    function _advance(uint256 shares) internal {
        if (shares == 0) {
            // Nobody to pay: move the rest of the period along instead of letting it run out.
            if (_endsAt > _updatedAt) _endsAt = uint64(block.timestamp) + (_endsAt - _updatedAt);
        } else {
            _perShare = _perShareNow(shares);
        }
        _updatedAt = uint64(block.timestamp);
    }

    /// @dev Releases forfeited rewards from reserves so they qualify for a future period.
    function _giveUp(uint256 amount) internal {
        _reserved -= amount;
    }

    /// @dev Applies the minimum deposit, amount bounds and small deposit delay.
    /// @return added Eligible deposit in base units, or zero when no period should start.
    /// @return left Unaccrued quote scaled by `RATE_SCALE` when a period can start.
    function _toTakeIn() private view returns (uint256 added, uint256 left) {
        added = waiting();
        if (added == 0 || added < minimum() || added > type(uint128).max) return (0, 0);
        left = block.timestamp < _endsAt ? _rate * (_endsAt - block.timestamp) : 0;
        if (left != 0 && added * RATE_SCALE < left / 10 && block.timestamp < _startedAt + SMALL_WAIT) return (0, 0);
    }

    /// @dev All shares together, as they stand now.
    function _shares() internal view virtual returns (uint256);

    /// @dev Sends `amount` of earned quote to `to`.
    function _payOut(address to, uint256 amount) internal {
        _reserved -= amount;
        address quote_ = quote();
        if (quote_ == address(0)) {
            (bool sent,) = to.call{value: amount}("");
            if (!sent) revert TransferFailed();
        } else {
            IERC20(quote_).safeTransfer(to, amount);
        }
    }
}
