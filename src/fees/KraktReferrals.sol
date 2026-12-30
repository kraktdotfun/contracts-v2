// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title KraktReferrals
/// @custom:project Krakt
/// @notice Records one permanent direct referrer per trader.
/// @dev Legacy lookups only. The V2 fee vault ignores bindings and requires signed attribution per order.
contract KraktReferrals is Ownable2Step {
    /// @notice True when the registry accepts new bindings and resolves existing ones.
    bool public enabled;

    /// @notice Stored referrer, including while the program is disabled.
    mapping(address => address) public referrerOf;

    /// @notice Accounts permitted to request a binding on behalf of a trader.
    mapping(address => bool) public authorizedBinder;

    /// @notice Emitted when the owner sets the program status.
    /// @param enabled Whether binding and resolution are active.
    event ReferralProgramSet(bool enabled);

    /// @notice Emitted once when a trader acquires a direct referrer.
    /// @param trader Account with a direct relationship.
    /// @param referrer Account recorded as the direct referrer.
    event ReferralBound(address indexed trader, address indexed referrer);

    /// @notice Emitted when the owner changes a binder's permission.
    /// @param binder Account whose permission was set.
    /// @param authorized Whether the account may bind for traders.
    event BinderSet(address indexed binder, bool authorized);

    /// @notice A binder address was zero or a proposed direct relationship was invalid.
    error InvalidReferral();

    /// @notice A trader requested a binding while the program was disabled.
    error ReferralUnavailable();

    /// @notice The caller already has a permanent referrer.
    error AlreadyBound();

    /// @notice Creates a disabled registry with no authorized binders.
    /// @param owner_ Account allowed to manage the switch and binder permissions.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Enables or suspends new bindings and lookups.
    /// @dev Owner only. Existing bindings are preserved.
    /// @param active Whether the program should be active.
    function setEnabled(bool active) external onlyOwner {
        enabled = active;
        emit ReferralProgramSet(active);
    }

    /// @notice Grants or revokes permission to bind on behalf of traders.
    /// @dev Owner only. Revocation leaves previously recorded bindings intact.
    /// @param binder Nonzero account, typically the launch router.
    /// @param authorized True to grant permission.
    function setAuthorizedBinder(address binder, bool authorized) external onlyOwner {
        if (binder == address(0)) revert InvalidReferral();
        authorizedBinder[binder] = authorized;
        emit BinderSet(binder, authorized);
    }

    /// @notice Permanently associates the caller with a direct referrer.
    /// @dev Requires an active program. Rejects zero addresses, self-referrals, reciprocal pairs and replacement of
    /// an existing binding.
    /// @param referrer Account to record as the direct referrer.
    function bind(address referrer) external {
        if (!enabled) revert ReferralUnavailable();
        if (referrerOf[msg.sender] != address(0)) revert AlreadyBound();
        if (!_bind(msg.sender, referrer)) revert InvalidReferral();
    }

    /// @notice Attempts to bind a trader to a permanent direct referrer.
    /// @dev Only authorized binders can create a relationship. A disabled program, unauthorized caller, invalid
    /// pair or existing binding returns false so the router can continue the purchase.
    /// @param trader Account placing the order.
    /// @param referrer Proposed direct beneficiary.
    /// @return True only if this call stored a new binding.
    function tryBind(address trader, address referrer) external returns (bool) {
        if (!enabled || !authorizedBinder[msg.sender]) return false;
        return _bind(trader, referrer);
    }

    /// @notice Returns the active legacy binding. This grants no reward.
    /// @param trader Account attributed to the swap.
    /// @return Direct referrer, or zero if the program is disabled or the trader has no binding.
    function resolve(address trader) external view returns (address) {
        return enabled && trader != address(0) ? referrerOf[trader] : address(0);
    }

    /// @dev Reject a direct two-way relationship without traversing the referral graph. Settlement never follows a
    /// second edge.
    function _bind(address trader, address referrer) private returns (bool) {
        if (trader == address(0) || referrer == address(0) || trader == referrer || referrerOf[trader] != address(0)) return false;

        if (referrerOf[referrer] == trader) return false;
        referrerOf[trader] = referrer;
        emit ReferralBound(trader, referrer);
        return true;
    }
}
