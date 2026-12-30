// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {RewardBase} from "./RewardBase.sol";

/// @title KraktToken
/// @custom:project Krakt
/// @notice ERC-20 token with a single initial mint, burns, EIP-2612 permits and fixed metadata pointers.
/// @dev Each clone embeds its feature mask, name, symbol and contract URI in its runtime code.
///      `RewardBase` tracks reward activation independently of the immutable launch mask.
contract KraktToken is RewardBase {
    /// @dev Offset of the low byte of the first ABI word after the 45-byte proxy runtime.
    uint256 private constant FEATURES_OFFSET = 0x4c;

    /// @notice Fixes the protocol addresses and locks the implementation, so only its clones can be initialized.
    /// @param factory_ The launch factory, the only address that may set a clone's module.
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
    ) RewardBase(factory_, adapter_, poolManager_, hook_, feeLedger_, router_) {
        _disableInitializers();
    }

    /// @notice Mints the entire initial supply and validates the clone's launch configuration once.
    /// @dev The supply must fit in a nonzero uint128. The escrow stream requires holder rewards at launch.
    ///      Eligible recipients accrue rewards from the mint when the reward feature is enabled.
    /// @param recipient Account receiving the full supply.
    /// @param supply Initial amount in token base units with 18 decimals.
    function initialize(address recipient, uint256 supply) external initializer {
        _mint(recipient, supply);
        __RewardBase_init();
    }

    /// @inheritdoc RewardBase
    /// @dev Reads a single byte to avoid decoding dynamic metadata on each transfer.
    function features() public view override returns (uint8 set) {
        assembly ("memory-safe") {
            mstore(0x00, 0)
            extcodecopy(address(), 0x1f, FEATURES_OFFSET, 0x01)
            set := mload(0x00)
        }
    }

    /// @notice The token name, read from the clone's code.
    /// @return value The name.
    function name() public view override returns (string memory value) {
        (, value,,) = _settings();
    }

    /// @notice The token symbol, read from the clone's code.
    /// @return value The symbol.
    function symbol() public view override returns (string memory value) {
        (,, value,) = _settings();
    }

    /// @notice Returns the immutable ERC-7572 metadata pointer embedded in the clone.
    /// @return value Metadata URI, or an empty string if omitted at launch.
    function contractURI() external view returns (string memory value) {
        (,,, value) = _settings();
    }

    /// @dev Decodes the settings the clone was created with from its own code.
    function _settings() private view returns (uint8, string memory, string memory, string memory) {
        return abi.decode(Clones.fetchCloneArgs(address(this)), (uint8, string, string, string));
    }
}
