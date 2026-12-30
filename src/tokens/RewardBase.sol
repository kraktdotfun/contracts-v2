// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {ERC20BurnableUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20BurnableUpgradeable.sol";
import {ERC20PermitUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title TokenFeatures
/// @custom:project Krakt
/// @notice Defines launch-time reward flags and token metadata limits.
library TokenFeatures {
    /// @notice Enables holder reward accounting at launch.
    uint8 internal constant REWARDS = 1;
    /// @notice Permits one-way activation of holder rewards by the market module.
    uint8 internal constant CONVERTIBLE = 2;
    /// @notice A second reward stream that carries the social identity escrow. Valid only together with `REWARDS`.
    uint8 internal constant ESCROW_STREAM = 4;
    /// @notice Every feature bit together. A set with any other bit is not valid.
    uint8 internal constant ALL = 7;
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 internal constant MAX_CONTRACT_URI_BYTES = 512;
}

/// @title RewardBase
/// @custom:project Krakt
/// @notice Tracks eligible supply and each holder's earned share of up to two quote distributions.
/// @dev Stream 0 carries ordinary rewards and stream 1 carries social escrow. Per-account corrections preserve
/// accrued earnings across transfers. Transient balances defer gains on newly received tokens until the next
/// transaction.
abstract contract RewardBase is ERC20BurnableUpgradeable, ERC20PermitUpgradeable {
    /// @notice Bit mask for holder rewards enabled at launch.
    uint8 public constant FEATURE_REWARDS = TokenFeatures.REWARDS;
    /// @notice Bit mask allowing the module to activate holder rewards permanently.
    uint8 public constant FEATURE_CONVERTIBLE = TokenFeatures.CONVERTIBLE;
    /// @notice Feature bit of the second reward stream, which carries the social identity escrow. Valid only with
    /// `FEATURE_REWARDS`.
    uint8 public constant FEATURE_ESCROW_STREAM = TokenFeatures.ESCROW_STREAM;
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 public constant MAX_CONTRACT_URI_BYTES = TokenFeatures.MAX_CONTRACT_URI_BYTES;
    /// @notice Threshold of 10,000 tokens for automatic holder indexing. Smaller eligible balances can still earn
    /// and claim.
    uint256 public constant MIN_INDEX_BALANCE = 10_000e18;
    /// @notice Minimum eligible supply of one whole token for distribution. Smaller totals defer the allocation.
    uint256 public constant MIN_ELIGIBLE_SUPPLY = 1e18;
    /// @dev The burn address tokens are commonly sent to. It earns no rewards.
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @dev Fixed-point scale of the reward per token, so small rewards over a large supply do not round to zero.
    uint256 private constant MAGNITUDE = 2 ** 128;
    /// @dev Fixed, arbitrary tag that places the fresh-token amounts in their own transient storage slots, apart
    /// from any other transient data (see `_freshSlot`). Transient storage clears at the end of every transaction,
    /// so these slots never grow permanent storage.
    uint256 private constant FRESH_TAG = 0x7b9f4e6a3c1d2e5f8a0b9c4d7e6f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f;
    /// @dev The same kind of tag as `FRESH_TAG`, for the fresh-token weights (see `_freshWeightSlot`).
    uint256 private constant FRESH_WEIGHT_TAG = 0x9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d;
    /// @notice The launch factory, the only address that may set the module. It earns no rewards.
    address public immutable factory;
    /// @notice The adapter that holds every market's liquidity. It earns no rewards.
    address public immutable adapter;
    /// @notice The Uniswap v4 pool manager, which holds the tokens of every pool. It earns no rewards.
    address public immutable poolManager;
    /// @notice The protocol's Uniswap v4 hook. It earns no rewards.
    address public immutable hook;
    /// @notice The fee ledger. It earns no rewards.
    address public immutable feeLedger;
    /// @notice The protocol's router. It earns no rewards.
    address public immutable router;
    /// @notice Fee module authorized to distribute rewards and record payouts. Zero until assigned by the factory.
    /// @dev Its own balance is excluded from eligible supply.
    address public module;
    /// @dev True once the module turned holder rewards on for a token launched without `FEATURE_REWARDS`. It never
    /// goes back to false. Packed with `module`, so a transfer reads both from one slot.
    bool private _rewardsActivated;
    /// @dev The feature set of a token that keeps it in storage, packed with `module` so a transfer reads both from
    /// one slot. Unused (zero) on a token whose `features()` reads the set from its own code.
    uint8 internal _storedFeatures;
    /// @dev Largest reward per token that keeps `rewardPerToken * balance` inside int256 for any balance up to the
    /// supply cap. Written only once rewards are on.
    uint256 private _maxRewardPerToken;
    /// @dev Total balance, in token base units, of the addresses that earn rewards. Kept only while rewards are on.
    uint256 private _eligibleSupply;
    /// @dev Sentinel replacing the holder list position after a permanent opt-out.
    uint256 private constant LEFT = type(uint256).max;
    /// @notice Position of an address in the holder list, plus one. Zero means not listed, and the largest uint256
    /// means the account left holder rewards (see `leaveRewards`).
    mapping(address account => uint256 indexPlusOne) public holderIndexPlusOne;
    /// @dev Tokens held by accounts that left, so a later activation counts the eligible supply without them.
    uint256 private _leftSupply;
    /// @dev Eligible accounts indexed for bounded automatic payouts.
    address[] private _holders;
    /// @dev Running reward per token of each stream, scaled by `MAGNITUDE`.
    uint256[2] private _rewardPerToken;
    /// @dev Per-stream correction of each holder, scaled by `MAGNITUDE`. Added to `rewardPerToken * balance`, it
    /// gives what the holder has earned.
    mapping(address account => int256)[2] private _corrections;
    /// @dev Per-stream payouts recorded for each holder, in the reward asset's base units.
    mapping(address account => uint256)[2] private _paid;
    /// @dev Magnified rewards forfeited by fresh tokens, per stream, waiting to be added to the next distribution.
    uint256[2] private _forfeited;

    /// @notice The fee module was set.
    /// @param module The market module.
    event ModuleSet(address indexed module);

    /// @notice Holder rewards were turned on for a token launched without them.
    /// @param eligibleSupply The eligible supply at that moment, in token base units.
    event RewardsActivated(uint256 eligibleSupply);

    /// @notice An address joined the holder list.
    /// @param account Wallet recorded in the holder index.
    /// @param index Its zero-based position in the list.
    event HolderIndexed(address indexed account, uint256 indexed index);

    /// @notice An address left the holder list.
    /// @param account The former holder.
    /// @param index The position it held. Unless it was the last entry, the holder that was last now sits at this
    /// position.
    event HolderRemoved(address indexed account, uint256 indexed index);

    /// @notice An address left holder rewards for good. Its later balance earns nothing.
    /// @param account The address that left.
    event RewardsLeft(address indexed account);

    /// @notice Rewards were shared across eligible holders.
    /// @param stream The reward stream.
    /// @param amount Rewards shared, in the reward asset's base units. Earlier forfeited rewards may be shared with
    /// it.
    /// @param eligibleSupply The eligible supply the rewards were shared across, in token base units.
    event RewardsDistributed(uint8 indexed stream, uint256 amount, uint256 eligibleSupply);

    /// @notice A payout to `account` was recorded.
    /// @param stream The reward stream.
    /// @param account The holder paid.
    /// @param amount The amount paid, in the reward asset's base units.
    event PayoutRecorded(uint8 indexed stream, address indexed account, uint256 amount);

    /// @notice A caller other than the factory sets the module.
    error NotFactory();
    /// @notice A caller other than the module calls a module-only function.
    error NotModule();
    /// @notice The module is set a second time.
    error ModuleAlreadySet();
    /// @notice Rewards are turned on for a token that already has them.
    error RewardsAlreadyOn();
    /// @notice Rewards are turned on for a token without `FEATURE_CONVERTIBLE`, which can never get them after
    /// launch.
    error RewardsNotAvailable();
    /// @notice The metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`.
    error ContractURITooLong();
    /// @notice A stream index is not below `streams()`.
    error InvalidStream();
    /// @notice An initialization value, the feature set or the module address is not valid.
    error InvalidValue();
    /// @notice A recorded payout is larger than what the holder can withdraw.
    error PayoutTooLarge();

    /// @notice Fixes the protocol addresses of the token implementation.
    /// @dev Every clone reads them from the implementation's code. No address is checked. A zero address only means
    /// that role does not exist on this chain.
    /// @param factory_ The launch factory.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    constructor(
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_
    ) {
        factory = factory_;
        adapter = adapter_;
        poolManager = poolManager_;
        hook = hook_;
        feeLedger = feeLedger_;
        router = router_;
    }

    /// @dev Validates the supply cap (non-zero, at most 2^128 - 1) and the feature set (known bits only, the escrow
    /// stream only with rewards), and on a token with rewards derives the reward-per-token ceiling from the cap.
    /// `features()` and `_supplyCap()` must already return the token's final values. Reverts with `InvalidValue`
    /// otherwise.
    function __RewardBase_init() internal onlyInitializing {
        uint256 set = features();
        uint256 supplyCap = _supplyCap();
        if (supplyCap == 0 || supplyCap > type(uint128).max || set > TokenFeatures.ALL) revert InvalidValue();
        if ((set & TokenFeatures.REWARDS) == 0) {
            if ((set & TokenFeatures.ESCROW_STREAM) != 0) revert InvalidValue();
        } else {
            _maxRewardPerToken = uint256(type(int256).max) / supplyCap;
        }
    }

    /// @dev Upper bound on any account balance used to keep magnified reward corrections within int256.
    function _supplyCap() internal view virtual returns (uint256) {
        return totalSupply();
    }

    /// @dev The EIP-712 domain reads the token name and version "1" live, so a clone needs no EIP-712
    /// initialization.
    function _EIP712Name() internal view override returns (string memory) {
        return name();
    }

    /// @dev The EIP-712 domain version, fixed at "1".
    function _EIP712Version() internal pure override returns (string memory) {
        return "1";
    }

    /// @notice Returns the immutable launch flags for rewards, conversion and escrow.
    /// @dev Read rewardsOn to include any later activation.
    /// @return The feature bits.
    function features() public view virtual returns (uint8) {
        return _storedFeatures;
    }

    /// @notice Reports whether holder rewards are active, including activation after launch.
    /// @return True when rewards are on.
    function rewardsOn() public view returns (bool) {
        return (features() & TokenFeatures.REWARDS) != 0 || _rewardsActivated;
    }

    /// @notice Returns the number of active reward streams.
    /// @dev Ordinary rewards use stream 0. Social escrow uses stream 1.
    /// @return Number of configured reward streams.
    function streams() public view returns (uint8) {
        uint256 set = features();
        if ((set & TokenFeatures.REWARDS) == 0) return _rewardsActivated ? 1 : 0;
        return (set & TokenFeatures.ESCROW_STREAM) != 0 ? 2 : 1;
    }

    /// @notice Checks whether an account is excluded from eligible supply and holder distributions.
    /// @param account The address to check.
    /// @return True when the address is excluded.
    function rewardExcluded(address account) public view returns (bool) {
        return _excluded(account, module);
    }

    /// @notice Total balance, in token base units, of the addresses that earn rewards (all holders not in
    /// `rewardExcluded`).
    /// @dev A token whose rewards are on keeps the figure in storage. Any other token computes it on the call, as
    /// the supply on this chain less the balances of the excluded addresses.
    /// @return The eligible supply.
    function eligibleSupply() public view returns (uint256) {
        return rewardsOn() ? _eligibleSupply : _computedEligibleSupply();
    }

    /// @dev The supply on this chain less the balances of the excluded addresses, read from the balances
    /// themselves.
    function _computedEligibleSupply() private view returns (uint256) {
        address[10] memory excluded = [address(this), DEAD, factory, adapter, poolManager, hook, feeLedger, router, module, _alsoExcluded()];
        uint256 supply = ERC20Upgradeable.totalSupply();
        for (uint256 i; i < excluded.length; ++i) {
            address account = excluded[i];

            bool repeated;
            for (uint256 j; j < i; ++j) {
                if (excluded[j] == account) {
                    repeated = true;
                    break;
                }
            }
            if (!repeated) supply -= balanceOf(account);
        }
        return supply - _leftSupply;
    }

    /// @notice Checks whether an account permanently opted out of holder rewards.
    /// @param account Address to check.
    /// @return True if the account called `leaveRewards` while eligible to opt out.
    function leftRewards(address account) public view returns (bool) {
        return holderIndexPlusOne[account] == LEFT;
    }

    /// @notice Permanently excludes the caller from future holder rewards, including on later deposits.
    /// @dev Existing balances can opt out without a transfer. Previously earned rewards remain claimable,
    ///      subject to the same-transaction rules for newly received tokens. Already excluded callers have no effect.
    function leaveRewards() external {
        address account = msg.sender;
        if (_excluded(account, module)) return;
        uint256 held = balanceOf(account);
        if (held != 0 && features() & (TokenFeatures.CONVERTIBLE | TokenFeatures.REWARDS) != 0) {
            _leftSupply += held;
            if (rewardsOn()) {
                // The same bookkeeping as sending the whole balance away.
                _eligibleSupply -= held;
                uint256 count = streams();
                for (uint256 stream; stream < count; ++stream) {
                    _corrections[stream][account] += int256(_rewardPerToken[stream] * held);
                }
                _spendFresh(account, held, count);
            }
        }
        _unindex(account);
        holderIndexPlusOne[account] = LEFT;
        emit RewardsLeft(account);
    }

    /// @notice Sets the market's fee module, which distributes rewards and from then on earns none itself.
    /// @dev Only the factory, once. Reverts with `NotFactory` for another caller, `InvalidValue` on the zero
    /// address and `ModuleAlreadySet` on a second call. Allowed on a token with any feature set. On a token whose
    /// rewards are on, a balance the module already holds leaves the eligible supply.
    /// @param module_ The market module.
    function setModule(address module_) external {
        if (msg.sender != factory) revert NotFactory();
        if (module_ == address(0)) revert InvalidValue();
        if (module != address(0)) revert ModuleAlreadySet();
        if (rewardsOn() && !_excluded(module_, address(0))) {
            uint256 held = balanceOf(module_);
            if (held != 0) {
                _eligibleSupply -= held;
                _unindex(module_);
            }
        }
        module = module_;
        emit ModuleSet(module_);
    }

    /// @notice Permanently activates rewards on a convertible token.
    /// @dev Only the module may activate once. Existing eligible balances earn immediately. Automatic payouts
    /// require indexing, either on transfer or through indexHolders.
    function activateRewards() external {
        if (msg.sender != module) revert NotModule();
        uint256 set = features();
        if ((set & TokenFeatures.REWARDS) != 0 || _rewardsActivated) revert RewardsAlreadyOn();

        if ((set & TokenFeatures.CONVERTIBLE) == 0) revert RewardsNotAvailable();
        uint256 supply = _computedEligibleSupply();
        _eligibleSupply = supply;
        _maxRewardPerToken = uint256(type(int256).max) / _supplyCap();
        _rewardsActivated = true;
        emit RewardsActivated(supply);
    }

    /// @notice Brings the holder list up to date for the given accounts. Anyone may call, for any accounts.
    /// @dev Lists each account that earns rewards, holds at least `MIN_INDEX_BALANCE` and is not listed yet. Takes off
    /// each listed one that holds less and is owed no automatic payment. Skips every other entry without reverting. Does
    /// nothing while rewards are off or no module is set. Meant for holders who held their tokens before rewards were
    /// turned on. Transfers and payments keep the list by themselves.
    /// @param accounts The accounts to check.
    function indexHolders(address[] calldata accounts) external {
        address module_ = module;
        if (module_ == address(0) || !rewardsOn()) return;
        for (uint256 i; i < accounts.length; ++i) {
            address account = accounts[i];
            if (_excluded(account, module_)) continue;
            if (balanceOf(account) >= MIN_INDEX_BALANCE) _index(account);
            else if (_listed(account) && !_owedAutomatically(account, streams())) _unindex(account);
        }
    }

    /// @notice Allocates quote rewards to eligible balances on a single stream.
    /// @dev Only the module may distribute. The module retains custody. The per-token increment rounds down and
    /// includes previously forfeited gains. A false result leaves the amount available for retry.
    /// @param stream The reward stream.
    /// @param amount Rewards to share, in the reward asset's base units.
    /// @return distributed True when the rewards were shared.
    function distribute(uint8 stream, uint256 amount) external returns (bool distributed) {
        if (msg.sender != module) revert NotModule();
        if (stream >= streams()) revert InvalidStream();
        uint256 supply = _eligibleSupply;
        if (supply < MIN_ELIGIBLE_SUPPLY || amount == 0 || amount > type(uint128).max) return false;
        uint256 forfeited = _forfeited[stream];
        uint256 increase = Math.mulDiv(amount, MAGNITUDE, supply) + forfeited / supply;
        if (increase == 0) return false;
        uint256 next = _rewardPerToken[stream] + increase;
        if (next > _maxRewardPerToken) return false;
        _rewardPerToken[stream] = next;
        if (forfeited >= supply) _forfeited[stream] = forfeited % supply;
        emit RewardsDistributed(stream, amount, supply);
        return true;
    }

    /// @notice Records that `amount` was paid to `account` on `stream`.
    /// @dev Only the module. Reverts with `PayoutTooLarge` when `amount` exceeds `withdrawable(stream, account)`.
    /// @param stream The reward stream.
    /// @param account The holder paid.
    /// @param amount The amount paid, in the reward asset's base units.
    function recordPayout(uint8 stream, address account, uint256 amount) external {
        if (msg.sender != module) revert NotModule();
        if (amount > withdrawable(stream, account)) revert PayoutTooLarge();
        _paid[stream][account] += amount;
        emit PayoutRecorded(stream, account, amount);
        // A holder who sold out stays listed only until the rewards they were owed are paid.
        if (_listed(account) && balanceOf(account) < MIN_INDEX_BALANCE && !_owedAutomatically(account, streams())) _unindex(account);
    }

    /// @notice What `account` has earned on `stream` and not yet been paid.
    /// @dev Leaves out what tokens received in the current transaction earned since they arrived. Reverts on an
    /// unknown stream.
    /// @param stream The reward stream.
    /// @param account Wallet whose unclaimed balance is requested.
    /// @return The amount, in the reward asset's base units.
    function withdrawable(uint8 stream, address account) public view returns (uint256) {
        if (stream >= streams()) revert InvalidStream();
        uint256 earned = accumulated(stream, account);
        uint256 unavailable = _paid[stream][account] + _freshGain(stream, account) / MAGNITUDE;
        return earned > unavailable ? earned - unavailable : 0;
    }

    /// @notice Everything `account` has earned on `stream`, paid or not.
    /// @dev Rounds down. Zero for an excluded address. Reverts on an unknown stream.
    /// @param stream The reward stream.
    /// @param account Wallet whose cumulative entitlement is requested.
    /// @return The amount, in the reward asset's base units.
    function accumulated(uint8 stream, address account) public view returns (uint256) {
        if (stream >= streams()) revert InvalidStream();
        uint256 balance = _excluded(account, module) ? 0 : balanceOf(account);
        int256 magnified = int256(_rewardPerToken[stream] * balance) + _corrections[stream][account];
        return uint256(magnified) / MAGNITUDE;
    }

    /// @notice Number of addresses on the holder list.
    /// @return Current length of the enumerable holder list.
    function holderCount() external view returns (uint256) {
        return _holders.length;
    }

    /// @notice The holder at position `index` of the holder list. The order changes as holders leave.
    /// @dev Reverts when `index` is not below `holderCount()`.
    /// @param index Zero-based position.
    /// @return The holder.
    function holderAt(uint256 index) external view returns (address) {
        return _holders[index];
    }

    /// @dev One more address that earns no rewards, for a token that has one beyond the shared list. Zero for none.
    function _alsoExcluded() internal view virtual returns (address) {
        return address(0);
    }

    /// @dev Whether `account` earns no rewards, given the token's module. The zero address counts as excluded, so a
    /// mint has no earning sender and a burn no earning receiver.
    function _excluded(address account, address module_) private view returns (bool) {
        return account == address(0) || account == module_ || account == address(this) || account == DEAD || account == factory
            || account == adapter || account == poolManager || account == hook || account == feeLedger || account == router
            || account == _alsoExcluded() || holderIndexPlusOne[account] == LEFT;
    }

    /// @dev Whether `account` has a position in the holder list.
    function _listed(address account) private view returns (bool) {
        uint256 position = holderIndexPlusOne[account];
        return position != 0 && position != LEFT;
    }

    /// @dev Whether any of the token's `count` streams owes `account` at least the module's automatic payout minimum. The
    /// escrow stream does not count once its money went to the verified identity. A module that does not answer counts as
    /// no.
    function _owedAutomatically(address account, uint256 count) private view returns (bool) {
        (bool ok, bytes memory data) = module.staticcall(abi.encodeWithSignature("minPayout()"));
        if (!ok || data.length != 32) return false;
        uint256 minimum = abi.decode(data, (uint256));
        if (count == 2) {
            (ok, data) = module.staticcall(abi.encodeWithSignature("escrowGone()"));
            if (ok && data.length == 32 && abi.decode(data, (uint256)) == 1) count = 1;
        }
        for (uint256 stream; stream < count; ++stream) {
            uint256 owed = withdrawable(uint8(stream), account);
            if (owed != 0 && owed >= minimum) return true;
        }
        return false;
    }

    /// @dev Move balances first. Skip reward bookkeeping for plain tokens and dormant convertible tokens. Once
    /// active, update eligible supply and preserve accrued rewards across transfers, mints and burns.
    function _update(address from, address to, uint256 value) internal virtual override {
        super._update(from, to, value);
        uint256 set = features();
        if ((set & (TokenFeatures.CONVERTIBLE | TokenFeatures.REWARDS)) == 0) return;
        // Followed from launch, also while rewards are off, so an activation can leave these balances out.
        // One side of every trade is the pool manager, which never leaves, so a trade reads one slot at most.
        if (from != poolManager && holderIndexPlusOne[from] == LEFT) _leftSupply -= value;
        if (to != poolManager && holderIndexPlusOne[to] == LEFT) _leftSupply += value;

        address module_;
        bool activated;
        assembly ("memory-safe") {
            // The module address and activation flag share one slot. Use their compiler-provided offsets.
            let packed := sload(module.slot)
            module_ := and(shr(mul(module.offset, 8), packed), 0xffffffffffffffffffffffffffffffffffffffff)
            activated := and(shr(mul(_rewardsActivated.offset, 8), packed), 0xff)
        }
        if ((set & TokenFeatures.REWARDS) == 0 && !activated) return;

        bool fromEarns = !_excluded(from, module_);
        bool toEarns = !_excluded(to, module_);
        // Transfers between two eligible accounts change ownership but leave eligible supply constant.
        if (fromEarns != toEarns) {
            if (fromEarns) _eligibleSupply -= value;
            else _eligibleSupply += value;
        }

        if (module_ != address(0)) {
            uint256 count = (set & TokenFeatures.ESCROW_STREAM) != 0 ? 2 : 1;
            for (uint256 stream; stream < count; ++stream) {
                uint256 perToken = _rewardPerToken[stream];
                if (perToken == 0) continue;
                // Cancel the balance change at the current rate so past distributions stay with the sender.
                int256 correction = int256(perToken * value);
                if (fromEarns) _corrections[stream][from] += correction;
                if (toEarns) _corrections[stream][to] -= correction;
            }

            if (fromEarns) _spendFresh(from, value, count);
            if (toEarns && from != address(0)) _addFresh(to, value, count);
            // A seller who is still owed an automatic payout stays listed until it is paid (see `recordPayout`).
            if (fromEarns && balanceOf(from) < MIN_INDEX_BALANCE && _listed(from) && !_owedAutomatically(from, count)) _unindex(from);
            if (toEarns && balanceOf(to) >= MIN_INDEX_BALANCE) _index(to);
        }
    }

    /// @dev Transient slot holding an account's fresh amount (low 192 bits) packed with the timestamp it was
    /// written at (high 64 bits). A value written at another timestamp is stale and read as zero. The timestamp
    /// keeps this true even where transient storage is not cleared between steps, such as multi-step simulations.
    function _freshSlot(address account) private pure returns (bytes32 slot) {
        assembly ("memory-safe") {
            mstore(0x00, FRESH_TAG)
            mstore(0x20, account)
            slot := keccak256(0x00, 0x40)
        }
    }

    /// @dev Transient slot for the sum of newly received amounts weighted by the stream rate at receipt.
    function _freshWeightSlot(uint256 stream, address account) private pure returns (bytes32 slot) {
        assembly ("memory-safe") {
            mstore(0x00, xor(FRESH_WEIGHT_TAG, stream))
            mstore(0x20, account)
            slot := keccak256(0x00, 0x40)
        }
    }

    /// @dev Magnified rewards that `account`'s fresh tokens gained on `stream` since they arrived in this
    /// transaction.
    function _freshGain(uint8 stream, address account) private view returns (uint256) {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount = uint192(raw);
        if (uint64(raw >> 192) != uint64(block.timestamp) || amount == 0) return 0;
        uint256 atNow = _rewardPerToken[stream] * amount;
        bytes32 wSlot = _freshWeightSlot(stream, account);
        uint256 atArrival;
        assembly ("memory-safe") {
            atArrival := tload(wSlot)
        }
        return atNow > atArrival ? atNow - atArrival : 0;
    }

    /// @dev Records `value` tokens arriving at `account` as fresh, with their weight at the current reward per
    /// token on each of the token's `count` streams. A stale entry from an earlier timestamp is reset first.
    function _addFresh(address account, uint256 value, uint256 count) private {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount;
        if (uint64(raw >> 192) != uint64(block.timestamp)) {
            for (uint256 stream; stream < count; ++stream) {
                bytes32 wSlot = _freshWeightSlot(stream, account);
                assembly ("memory-safe") {
                    tstore(wSlot, 0)
                }
            }
        } else {
            amount = uint192(raw);
        }
        amount += value;
        uint256 packed = (uint256(uint64(block.timestamp)) << 192) | uint192(amount);
        assembly ("memory-safe") {
            tstore(slot, packed)
        }
        for (uint256 stream; stream < count; ++stream) {
            uint256 added = _rewardPerToken[stream] * value;
            if (added == 0) continue;
            bytes32 wSlot = _freshWeightSlot(stream, account);
            assembly ("memory-safe") {
                tstore(wSlot, add(tload(wSlot), added))
            }
        }
    }

    /// @dev Spends newly received tokens first. The removed arrival weight rounds up proportionally.
    ///      Same-transaction gains on the spent portion become available for redistribution on that stream.
    function _spendFresh(address account, uint256 value, uint256 count) private {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount = uint192(raw);
        if (uint64(raw >> 192) != uint64(block.timestamp) || amount == 0) return;
        uint256 spent = value < amount ? value : amount;
        for (uint256 stream; stream < count; ++stream) {
            bytes32 wSlot = _freshWeightSlot(stream, account);
            uint256 weight;
            assembly ("memory-safe") {
                weight := tload(wSlot)
            }

            uint256 weightSpent = Math.mulDiv(weight, spent, amount, Math.Rounding.Ceil);
            if (weightSpent > weight) weightSpent = weight;
            uint256 atNow = _rewardPerToken[stream] * spent;
            if (atNow > weightSpent) {
                uint256 forfeited = atNow - weightSpent;
                _corrections[stream][account] -= int256(forfeited);
                _forfeited[stream] += forfeited;
            }
            uint256 remainingWeight = weight - weightSpent;
            assembly ("memory-safe") {
                tstore(wSlot, remainingWeight)
            }
        }
        uint256 packed = (uint256(uint64(block.timestamp)) << 192) | uint192(amount - spent);
        assembly ("memory-safe") {
            tstore(slot, packed)
        }
    }

    /// @dev Appends `account` to the holder list unless it is already listed.
    function _index(address account) private {
        if (holderIndexPlusOne[account] != 0) return;
        _holders.push(account);
        holderIndexPlusOne[account] = _holders.length;
        emit HolderIndexed(account, _holders.length - 1);
    }

    /// @dev Removes `account` from the holder list if it is listed. The last holder moves into the freed position,
    /// so the list stays dense and removal costs constant gas.
    function _unindex(address account) private {
        uint256 position = holderIndexPlusOne[account];
        if (position == 0) return;
        uint256 index = position - 1;
        uint256 lastIndex = _holders.length - 1;
        if (index != lastIndex) {
            address moved = _holders[lastIndex];
            _holders[index] = moved;
            holderIndexPlusOne[moved] = position;
        }
        _holders.pop();
        holderIndexPlusOne[account] = 0;
        emit HolderRemoved(account, index);
    }
}
