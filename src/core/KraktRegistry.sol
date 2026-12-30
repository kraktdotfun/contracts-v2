// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Types} from "../libraries/Types.sol";

/// @title KraktRegistry
/// @custom:project Krakt
/// @notice Defines the token types, liquidity adapters and quote assets available to new markets.
/// @dev Only the owner may update policy. Existing markets retain their launch settings.
contract KraktRegistry is Ownable2Step {
    /// @notice Legacy identifier for plain tokens. New types must use TOKEN_UNIFIED.
    uint8 public constant TOKEN_PLAIN = 0;
    /// @notice Legacy identifier for single-stream tokens. New types must use TOKEN_UNIFIED.
    uint8 public constant TOKEN_REWARD = 1;
    /// @notice Legacy identifier for escrow tokens. New types must use TOKEN_UNIFIED.
    uint8 public constant TOKEN_REWARD_ESCROW = 2;
    /// @notice The only supported token kind. Each launch selects its own reward features.
    uint8 public constant TOKEN_UNIFIED = 4;
    /// @notice Highest value `TokenType.protocolFeeBps` accepts, 100 basis points (1%).
    uint16 public constant MAX_PROTOCOL_FEE_BPS = Types.MAX_PLATFORM_FEE_BPS;
    /// @notice Mask allowing every creator fee band from 0% through 3%.
    uint8 public constant MAX_PROJECT_FEE_MASK = 0x0F;
    /// @notice The ERC-1820 interface registry, at the same address on every chain where it is deployed.
    address public constant ERC1820_REGISTRY = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;
    /// @notice ERC-1820 interface hash used to identify ERC-777 tokens.
    bytes32 public constant ERC777_TOKEN_HASH = keccak256("ERC777Token");

    /// @notice Policy and implementation references for future launches of one type.
    struct TokenType {
        /// @notice Implementation cloned for fee handling or fee-independent features. Zero disables cloning.
        address moduleImplementation;
        /// @notice Compatibility field in basis points, capped at `MAX_PROTOCOL_FEE_BPS`.
        /// The hook supplies the live platform fee for each market.
        uint16 protocolFeeBps;
        /// @notice Bit 0 allows no creator fee. Bit `n` (1 to 3) allows any rate above `n - 1`% up to `n`%.
        uint8 projectFeeMask;
        /// @notice Must equal TOKEN_UNIFIED.
        uint8 tokenKind;
        /// @notice Whether the creator or caller must be the factory owner.
        bool ownerOnly;
        /// @notice When false, new launches of this type revert.
        bool enabled;
        /// @notice Registered deployer address. Must have code. KraktFactory creates this type's tokens through it.
        address tokenDeployer;
    }

    /// @notice Enables unlisted quote contracts that pass the registry checks.
    /// @dev Denied assets remain blocked. Native ETH requires an explicit listing. Registry acceptance does not
    /// establish a price or guarantee ERC-20 compatibility.
    bool public openQuotes;
    /// @notice Token type definition by id. A zero `tokenDeployer` means the id is not set.
    mapping(bytes32 typeId => TokenType definition) public tokenTypes;
    /// @notice Adapter address by id. Zero means new launches may not use that id.
    mapping(bytes32 adapterId => address adapter) public adapters;
    /// @notice Whether a quote is listed for new launches.
    mapping(address quote => bool listed) public listedQuote;
    /// @notice Whether a quote is blocked from new launches. A denial overrides both listing and `openQuotes`.
    mapping(address quote => bool blocked) public deniedQuote;

    /// @notice A token type was set or replaced. Affects future launches only.
    /// @param typeId Id of the token type.
    /// @param moduleImplementation Fee module implementation the type's markets clone, or zero for none.
    /// @param protocolFeeBps Recorded compatibility value in basis points. See `TokenType.protocolFeeBps`.
    /// @param projectFeeMask Bit 0 permits no creator fee. Bit n permits rates above n - 1 up to n percent.
    /// @param tokenKind The unified token kind.
    /// @param ownerOnly Whether the creator or caller must be the factory owner.
    /// @param enabled True when new launches of the type are allowed.
    /// @param tokenDeployer Deployer address recorded in the registry.
    event TokenTypeSet(
        bytes32 indexed typeId,
        address moduleImplementation,
        uint16 protocolFeeBps,
        uint8 projectFeeMask,
        uint8 tokenKind,
        bool ownerOnly,
        bool enabled,
        address tokenDeployer
    );

    /// @notice Emitted when the owner assigns or clears an adapter for future launches.
    /// @param adapterId Id of the adapter.
    /// @param adapter The adapter contract. Zero removes the id for new launches.
    event AdapterSet(bytes32 indexed adapterId, address adapter);

    /// @notice A quote was listed or unlisted for new launches.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param listed True when the quote is listed.
    event QuoteListed(address indexed quote, bool listed);

    /// @notice A quote was denied or allowed again for new launches.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param denied True when the quote is denied.
    event QuoteDenied(address indexed quote, bool denied);

    /// @notice Open quotes were switched on or off.
    /// @param open Whether eligible unlisted contracts may serve as quotes.
    event OpenQuotesSet(bool open);

    /// @notice A setter receives an id, address or token type definition that fails validation.
    error InvalidValue();

    /// @notice Creates an empty registry.
    /// @param owner_ The owner, who manages every list in this registry.
    constructor(address owner_) Ownable(owner_) {}

    /// @notice Registers or replaces the policy for future launches of a unified token type.
    /// @dev Only the owner may set a nonzero type ID. The fee mask must allow at least one supported rate. A
    /// nonzero module implementation must accept an empty call.
    /// @param typeId Id of the token type. Must not be zero.
    /// @param definition The token type definition.
    function setTokenType(bytes32 typeId, TokenType calldata definition) external onlyOwner {
        if (
            typeId == bytes32(0) || definition.protocolFeeBps > MAX_PROTOCOL_FEE_BPS || definition.projectFeeMask == 0
                || definition.projectFeeMask > MAX_PROJECT_FEE_MASK || definition.tokenKind != TOKEN_UNIFIED
                || definition.tokenDeployer.code.length == 0
                || (definition.moduleImplementation != address(0) && definition.moduleImplementation.code.length == 0)
        ) revert InvalidValue();

        if (definition.moduleImplementation != address(0)) {
            (bool receives,) = definition.moduleImplementation.call("");
            if (!receives) revert InvalidValue();
        }
        tokenTypes[typeId] = definition;
        emit TokenTypeSet(
            typeId,
            definition.moduleImplementation,
            definition.protocolFeeBps,
            definition.projectFeeMask,
            definition.tokenKind,
            definition.ownerOnly,
            definition.enabled,
            definition.tokenDeployer
        );
    }

    /// @notice Points an adapter id at an adapter for future launches, or removes it with address zero. Owner only.
    /// @dev Reverts with `InvalidValue` on a zero id. Markets already launched keep the adapter they recorded.
    /// @param adapterId Id of the adapter. Must not be zero.
    /// @param adapter The adapter contract, or address zero to remove the id.
    function setAdapter(bytes32 adapterId, address adapter) external onlyOwner {
        if (adapterId == bytes32(0)) revert InvalidValue();
        adapters[adapterId] = adapter;
        emit AdapterSet(adapterId, adapter);
    }

    /// @notice Lists or unlists a quote for future launches. Owner only.
    /// @dev Address zero is native ETH. Reverts with `InvalidValue` when listing a non-zero address with no code.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param listed True to list, false to unlist.
    function setListedQuote(address quote, bool listed) external onlyOwner {
        if (listed && quote != address(0) && quote.code.length == 0) revert InvalidValue();
        listedQuote[quote] = listed;
        emit QuoteListed(quote, listed);
    }

    /// @notice Denies a quote for future launches, or lifts the denial. A denial overrides listing and open quotes.
    /// Owner only.
    /// @param quote The quote token, or address zero for native ETH.
    /// @param denied True to deny, false to lift the denial.
    function setDeniedQuote(address quote, bool denied) external onlyOwner {
        deniedQuote[quote] = denied;
        emit QuoteDenied(quote, denied);
    }

    /// @notice Switches open quotes on or off for future launches. Owner only.
    /// @param open True to accept unlisted contracts that pass the denial and ERC-777 checks.
    function setOpenQuotes(bool open) external onlyOwner {
        openQuotes = open;
        emit OpenQuotesSet(open);
    }

    /// @notice Checks whether a quote asset may be used for a new launch.
    /// @dev A denial overrides an explicit listing. Open mode also accepts unlisted contracts unless the ERC-1820
    /// lookup identifies an ERC-777 token. Native ETH requires an explicit listing.
    /// @param quote The quote token, or address zero for native ETH.
    /// @return True when a new launch may use `quote`.
    function quoteAllowed(address quote) external view returns (bool) {
        if (deniedQuote[quote]) return false;
        if (listedQuote[quote]) return true;
        return openQuotes && quote != address(0) && quote.code.length != 0 && !_isErc777(quote);
    }

    /// @dev Recognizes tokens registered as their own ERC-777 implementer. A missing registry, failed query
    /// or return length other than 32 bytes yields false.
    function _isErc777(address token) private view returns (bool) {
        if (ERC1820_REGISTRY.code.length == 0) return false;
        (bool ok, bytes memory data) =
            ERC1820_REGISTRY.staticcall(abi.encodeWithSignature("getInterfaceImplementer(address,bytes32)", token, ERC777_TOKEN_HASH));
        return ok && data.length == 32 && abi.decode(data, (address)) == token;
    }
}
