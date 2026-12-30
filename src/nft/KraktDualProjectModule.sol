// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {KraktMarket} from "../core/KraktMarket.sol";
import {KraktLiquidity} from "../market/KraktLiquidity.sol";
import {KraktProjectModule} from "../project/KraktProjectModule.sol";
import {KraktDualNft} from "./KraktDualNft.sol";

/// @title KraktDualProjectModule
/// @custom:project Krakt
/// @notice Reserves a fixed NFT reward rate from each Dual market's project fee.
/// @dev The manager controls the remaining project allocation. The NFT tool occupies index 2 and must have
/// zero weight in discretionary splits.
contract KraktDualProjectModule is KraktProjectModule {
    /// @notice The part of each trade that always goes to the NFTs, in basis points. Fixed at launch.
    uint16 public nftFeeBps;
    uint16 private _currentBps;
    uint16 private _carry;

    /// @notice The NFT part of the fee was fixed at launch.
    /// @param token The market's token.
    /// @param nft The NFT tool that receives it.
    /// @param feeBps The fixed part of each trade, in basis points.
    event NftRateLocked(address indexed token, address indexed nft, uint16 feeBps);
    /// @notice The market's fee would be lower than the fixed NFT part, or that part is zero.
    error BelowNftRate();

    /// @notice Creates the shared implementation. Each launch uses its own clone.
    /// @param marketCore_ The registry of all Krakt markets.
    /// @param hook_ The Krakt hook.
    /// @param feeLedger_ The fee vault.
    /// @param adapter_ The liquidity contract.
    /// @param verifier_ The signer that verifies social accounts.
    /// @param claimWindow_ The time a social account has to claim, in seconds.
    /// @param governor_ The contract whose owner governs the module.
    /// @param tools_ The implementations of the three fee tools. The NFT tool must be set.
    constructor(
        KraktMarket marketCore_,
        address hook_,
        address feeLedger_,
        KraktLiquidity adapter_,
        address verifier_,
        uint64 claimWindow_,
        Ownable governor_,
        address[3] memory tools_
    ) KraktProjectModule(marketCore_, hook_, feeLedger_, adapter_, verifier_, claimWindow_, governor_, tools_) {
        if (tools_[2] == address(0)) revert InvalidModuleConfig();
    }

    /// @dev Validate the manager and NFT floor, then seed the carry for cumulative upward rounding.
    function _readConfig(bytes calldata config) internal override returns (Config memory cfg) {
        cfg = super._readConfig(config);
        // V2 does not assign a manager or a payout rotation to a social or holder-only launch.
        if (cfg.identityHash != bytes32(0) || cfg.payoutBps == 0) revert InvalidModuleConfig();
        uint16 fixedBps = KraktDualNft(payable(tools[2])).nftFeeBps();
        uint16 rate = marketCore.market(market()).projectFeeBps;
        if (fixedBps == 0 || fixedBps > rate) revert BelowNftRate();
        nftFeeBps = fixedBps;
        _currentBps = rate;
        _carry = rate - 1;
        emit NftRateLocked(market(), tools[2], fixedBps);
    }

    /// @notice Changes the project fee after settling pending fees at the old rate. Only the manager may call.
    /// @dev A failed flush reverts the change. A new rate starts a new rounding interval.
    /// @param next Project fee in basis points, at least `nftFeeBps` and at most the market's launch cap.
    function setFee(uint16 next) external override nonReentrant {
        if (msg.sender != manager) revert NotManager();
        if (next < nftFeeBps) revert BelowNftRate();
        _flushAndAccount(true);
        marketCore.setProjectFee(market(), next);
        // Reapplying the same fee must not restart rounding.
        if (_currentBps != next) {
            _currentBps = next;
            _carry = next - 1;
        }
    }

    /// @dev The third tool receives the reserved Dual NFT allocation.
    function _fixedPayee() internal view override returns (address) {
        return tools[2];
    }

    /// @notice Exact NFT portion of the next incoming project fee at the current rate and carry.
    /// @param incoming Project fee received in quote asset base units.
    /// @return amount Quote units allocated to the NFT tool after applying the current rounding carry.
    function previewNftPayout(uint256 incoming) external view returns (uint256 amount) {
        (amount,) = _nftAllocation(incoming);
    }

    /// @dev Use the actual project fee collected by V2. Round the cumulative NFT portion up
    /// once per constant-rate interval. Carry the remainder so splitting a flush cannot
    /// repeatedly collect a whole unit. Dividing first avoids a large intermediate product.
    function _nftAllocation(uint256 incoming) private view returns (uint256 amount, uint16 carry) {
        if (incoming == 0) return (0, _carry);
        uint256 rate = _currentBps;
        uint256 locked = nftFeeBps;
        uint256 tail = (incoming % rate) * locked + _carry;
        amount = (incoming / rate) * locked + tail / rate;
        carry = uint16(tail % rate);
    }

    /// @dev Accrue the NFT reserve and carry fractional units forward. Return the balance for the other lanes.
    function _afterFixedAllocation(uint256 incoming) internal override returns (uint256) {
        if (incoming == 0) return 0;
        uint256 amount;
        (amount, _carry) = _nftAllocation(incoming);
        payoutOwed[tools[2]] += amount;
        reserves.payout += amount;
        return incoming - amount;
    }

    /// @notice Always reverts because Dual markets do not support social creator claims.
    /// @dev Retains the inherited interface. Both the expiry and signature are ignored.
    function claimCreator(uint64, bytes calldata) external pure override {
        revert InvalidModuleConfig();
    }
}
