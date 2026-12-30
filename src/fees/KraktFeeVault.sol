// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {InkV1} from "./InkV1.sol";
import {KraktBurner} from "./KraktBurner.sol";
import {KraktFeeConverter, withinStockTolerance} from "./KraktFeeConverter.sol";
import {KraktSwap} from "../market/KraktSwap.sol";
import {IWeth9} from "../libraries/V3PoolDiscovery.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Types} from "../libraries/Types.sol";
import {KraktReferrals} from "./KraktReferrals.sol";

/// @title IFeeSource
/// @custom:project Krakt
/// @notice The Krakt hook, which holds its collected fees as Uniswap v4 PoolManager claims and pays them out on
/// the ledger's instruction.
interface IFeeSource {
    /// @notice Pays `amount` of `quote` to `to`. For use while the PoolManager is already unlocked, during the
    /// hook's own jobs.
    /// @param quote The quote token, or zero for native ETH.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to Address receiving the redeemed fee proceeds.
    function redeem(address quote, uint256 amount, address to) external;

    /// @notice Pays `amount` of `quote` to `to`, unlocking the PoolManager to do so. For use outside a trade.
    /// @param quote The quote token, or zero for native ETH.
    /// @param amount Amount to pay, in the quote token's base units.
    /// @param to Address receiving the redeemed fee proceeds.
    function redeemUnlocking(address quote, uint256 amount, address to) external;

    /// @notice Pays several quote amounts to `to` in one PoolManager unlock. Zero amounts are skipped.
    /// @param quotes The quote tokens, zero for native ETH.
    /// @param amounts Amount of each quote token to pay, in its base units.
    /// @param to Address receiving the redeemed fee proceeds.
    function redeemManyUnlocking(address[] calldata quotes, uint256[] calldata amounts, address to) external;

    /// @notice Where a market's creator fees go.
    /// @param token The market's token.
    /// @return quote The market's quote token, or zero for native ETH.
    /// @return module The market's module, or zero when it has none.
    function projectFeeDestination(address token) external view returns (address quote, address module);

    /// @notice Marks a market's module busy when the module reports automatic work waiting.
    /// @param token The market's token.
    function wakeModule(address token) external;
}

/// @title IFeeModule
/// @custom:project Krakt
/// @notice A market's fee module, which is told when it receives creator fees.
interface IFeeModule {
    /// @notice Called by the fee ledger after `amount` of `asset` was paid to the module.
    /// @param asset The quote token paid, or zero for native ETH.
    /// @param amount The amount paid, in the asset's base units.
    function onProjectFeeReceived(address asset, uint256 amount) external;
}

/// @title KraktFeeVault
/// @custom:project Krakt
/// @notice Platform fees fund ETH-only claims. Project fees keep their original quote and module.
/// @dev Hook credits use PoolManager claims. External fees arrive here. Non-native fees settle in asset-specific batches.
/// Signed attribution selects beneficiaries for one order. It never authorizes payouts from existing credits.
contract KraktFeeVault is Ownable2Step, EIP712, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Identifies a batch by its original fee asset and sequence number.
    struct BatchKey {
        /// @notice Token collected before conversion, including WETH for an unwrap.
        address asset;
        /// @notice Zero-based sequence number for this asset.
        uint256 id;
    }

    /// @notice Tracks an asset's conversion to ETH and the distribution of its proceeds.
    struct Batch {
        /// @notice Fee units allocated for sale. The first conversion fixes this denominator.
        uint256 total;
        /// @notice Unsold units still backed by the hook's PoolManager claims.
        uint256 hookRemaining;
        /// @notice Units removed from the batch, including any permitted stock rounding loss.
        uint256 sold;
        /// @notice Cumulative ETH received in wei.
        uint256 proceeds;
        /// @notice Wei credited to beneficiaries, including any final rounding remainder.
        uint256 settled;
        /// @notice Units whose beneficiaries have settled after the last sale.
        uint256 finalizedUnits;
        /// @notice Treasury at first funding, entitled to residual wei once all units are finalized.
        address roundingTreasury;
    }

    /// @notice The contract that decides when and how fee coins are sold. Zero until `setConverter`.
    KraktFeeConverter public converter;
    /// @notice The chain's WETH, taken from the swap router.
    address public wrappedNative;
    /// @notice The batch of an asset that new fees join.
    mapping(address asset => uint256 id) public currentBatch;
    /// @notice Units reserved in the vault for sales and direct burns. Excludes amounts still held by the hook.
    mapping(address asset => uint256 amount) public directReserves;
    /// @notice Unsold units across all batches, including Hook claims. Excludes donations and direct burns.
    mapping(address asset => uint256 amount) public pendingSale;
    /// @notice A fee coin was sold through its reviewed wrapper.
    /// @param asset The fee coin.
    /// @param id Conversion batch number for this fee asset.
    /// @param requested The units the sale asked for.
    /// @param hookShortfall The units lost to rounding when the hook delivered them.
    /// @param debited The units that left the vault.
    event WrapperSettlement(address indexed asset, uint256 indexed id, uint256 requested, uint256 hookShortfall, uint256 debited);
    /// @notice The totals of one batch of an asset.
    mapping(address asset => mapping(uint256 id => Batch)) public batches;
    /// @notice The units of a batch that belong to one beneficiary.
    mapping(address asset => mapping(uint256 id => mapping(address beneficiary => uint256 units))) public batchUnits;
    /// @notice The wei of a batch already moved to one beneficiary's credit.
    mapping(address asset => mapping(uint256 id => mapping(address beneficiary => uint256 weiSettled))) public batchSettled;
    /// @notice True once a beneficiary's part of a fully sold batch is settled for good.
    mapping(address asset => mapping(uint256 id => mapping(address beneficiary => bool))) public finalized;
    /// @notice The ETH from sold batches that a beneficiary can withdraw now, in wei.
    mapping(address beneficiary => uint256 amount) public convertedCredit;

    /// @notice The converter was bound.
    /// @param converter Contract authorized to coordinate fee conversions.
    event ConverterSet(address indexed converter);
    /// @notice A fee joined a batch.
    /// @param asset The fee coin.
    /// @param id Conversion batch number for this fee asset.
    /// @param fee The units to be sold. KRAKT set aside for burning is not included.
    /// @param fromHook True when the hook still holds the units.
    event BatchFunded(address indexed asset, uint256 indexed id, uint256 fee, bool fromHook);
    /// @notice A part of a batch was exchanged for ETH.
    /// @param asset The fee coin.
    /// @param id Conversion batch number for this fee asset.
    /// @param sold Units retired from the batch, including any stock delivery shortfall.
    /// @param received The ETH received, in wei.
    /// @param remaining The units of the batch still to be sold.
    event BatchConverted(address indexed asset, uint256 indexed id, uint256 sold, uint256 received, uint256 remaining);
    /// @notice A beneficiary's part of a batch became withdrawable ETH.
    /// @param asset The fee coin.
    /// @param id Conversion batch number for this fee asset.
    /// @param beneficiary The account credited.
    /// @param amount The credit in wei.
    event BatchSettled(address indexed asset, uint256 indexed id, address indexed beneficiary, uint256 amount);
    /// @notice The rounding remainder of a finished batch went to the treasury.
    /// @param asset The fee coin.
    /// @param id Conversion batch number for this fee asset.
    /// @param treasury The treasury when the batch began.
    /// @param amount The credit in wei.
    event RoundingCredited(address indexed asset, uint256 indexed id, address indexed treasury, uint256 amount);

    /// @notice Allocation of the platform fee in basis points. All four entries sum to 10,000.
    struct Shares {
        /// @notice Base share before unused rewards and rounding remainders.
        uint16 treasury;
        /// @notice Share for an eligible referrer.
        uint16 referral;
        /// @notice Combined share for up to two eligible creators.
        uint16 creator;
        /// @notice Share reserved for direct KRAKT burns or for purchases by the burner.
        uint16 buyback;
    }

    /// @notice Beneficiaries and validity constraints for a single signed order attribution.
    struct Attribution {
        /// @notice Referrer to credit, or zero for none.
        address referrer;
        /// @notice Primary creator. Zero disables both creator rewards.
        address creator;
        /// @notice Optional second creator, entitled to half the creator share rounded down.
        address secondCreator;
        /// @notice Single-use nonce scoped to the trader across both routers.
        uint256 nonce;
        /// @notice Last Unix timestamp in seconds at which the proof is valid.
        uint256 deadline;
    }

    /// @notice The EIP-712 type hash of a signed attribution.
    bytes32 public constant ATTRIBUTION_TYPEHASH = keccak256(
        "Attribution(address router,address trader,bytes32 orderHash,address referrer,address creator,address secondCreator,uint256 nonce,uint256 deadline,uint256 version)"
    );

    /// @notice The Krakt hook that records and holds pool fees.
    address public immutable hook;
    /// @notice Registry kept for compatibility. It cannot generate an additional credit.
    KraktReferrals public immutable referrals;
    /// @notice The wallet credited with Krakt's part of future fees.
    address public treasury;
    /// @notice Burner contract bound by configureFees. Receives ETH credited to buybacks.
    address public buybackWallet;
    /// @notice The KRAKT coin, taken from the burner. Fees in this coin are partly burned instead of sold.
    address public krakt;
    /// @notice All KRAKT set aside to be burned, in base units.
    uint256 public pendingKraktBurn;
    /// @notice The part of `pendingKraktBurn` that the hook still holds.
    uint256 public hookKraktBurn;
    /// @notice The buyback part of a fee taken in KRAKT was set aside to be burned.
    /// @param amount The amount in base units.
    /// @param fromHook True when the hook still holds it.
    event KraktBurnReserved(uint256 amount, bool fromHook);
    /// @notice Reserved KRAKT was destroyed.
    /// @param amount The amount in base units.
    event KraktFeesBurned(uint256 amount);
    /// @notice Address authorized to sign order attribution. Zero disables new reward attribution.
    address public attributionSigner;
    /// @notice The router of Krakt launches and their trades.
    address public launchRouter;
    /// @notice The router of all other swaps, which also carries out fee sales.
    address public swapRouter;
    /// @notice How each platform fee is divided, in basis points of the fee.
    Shares public shares = Shares(5_000, 1_000, 1_000, 3_000);
    /// @notice Raised when the signer or the shares change, which voids every proof signed before.
    uint256 public version;
    /// @notice True once a trader's signed attribution with this nonce was used.
    mapping(address trader => mapping(uint256 nonce => bool used)) public usedAttribution;
    /// @notice Project fees awaiting payment to each market's module, in quote base units.
    mapping(address token => uint256 amount) public projectOwed;
    /// @dev Native credits redeemed through the hook at withdrawal.
    mapping(address beneficiary => uint256 amount) private _hookEth;
    /// @dev Native fees already held here, including V1 receipts.
    mapping(address beneficiary => uint256 amount) private _directEth;

    /// @notice Both routers were bound.
    /// @param launchRouter The router of Krakt launches.
    /// @param swapRouter The router of all other swaps.
    event FeeRoutersSet(address indexed launchRouter, address indexed swapRouter);
    /// @notice The attribution signer was changed.
    /// @param signer The new signer, or zero for none.
    /// @param version The new version.
    event AttributionSignerSet(address indexed signer, uint256 version);
    /// @notice A valid attribution was accepted for an order.
    /// @param trader Account whose order consumed the attribution nonce.
    /// @param router The router that carries out the order.
    /// @param nonce The nonce that is now used.
    /// @param orderHash The hash of the order.
    event AttributionUsed(address indexed trader, address indexed router, uint256 nonce, bytes32 orderHash);
    /// @notice The burner was bound.
    /// @param wallet The burner.
    event BuybackWalletSet(address indexed wallet);
    /// @notice The division of platform fees was set, in basis points of the fee.
    /// @param treasury The treasury's part.
    /// @param referral The inviter's part.
    /// @param creator The creators' part.
    /// @param buyback The KRAKT buyback's part.
    event SharesSet(uint16 treasury, uint16 referral, uint16 creator, uint16 buyback);
    /// @notice A trade credited one of the creators who led to it.
    /// @param token The token traded.
    /// @param trader Account whose trade generated the creator credit.
    /// @param creator The account credited.
    /// @param quote The fee asset, or zero for ETH.
    /// @param amount The credit in the fee asset's base units.
    event CreatorCredited(address indexed token, address indexed trader, address indexed creator, address quote, uint256 amount);
    /// @notice One platform fee was divided. The four parts always add up to the fee.
    /// @param asset The fee asset, or zero for ETH.
    /// @param trader The trader, or zero for a fee that belongs to no order.
    /// @param router The router of the trade, the payer of a fee without a trade, or zero for V1 fees without an order.
    /// @param fee The whole fee in the asset's base units.
    /// @param treasuryAmount The treasury's part, including the parts of an absent inviter or creator.
    /// @param referralAmount The inviter's part.
    /// @param creatorAmount The creators' part.
    /// @param buybackAmount The KRAKT buyback's part.
    event PlatformFeeAllocated(
        address indexed asset,
        address indexed trader,
        address indexed router,
        uint256 fee,
        uint256 treasuryAmount,
        uint256 referralAmount,
        uint256 creatorAmount,
        uint256 buybackAmount
    );
    /// @notice A caller other than a bound router calls a router-only function.
    error NotRouter();

    /// @notice Emitted when a trade creates a nonzero direct referral credit.
    /// @param token Market token traded.
    /// @param trader Trader reported by the trusted router.
    /// @param referrer Beneficiary named by the signed order attribution.
    /// @param quote Quote asset, or zero for ETH.
    /// @param amount Credit in quote base units.
    event ReferralCredited(address indexed token, address indexed trader, address indexed referrer, address quote, uint256 amount);

    /// @notice The module received the market's accumulated project fees.
    /// @param token The market's token.
    /// @param module The market's module, which received the payment.
    /// @param quote The quote token paid, or zero for native ETH.
    /// @param amount The amount sent, in quote token base units.
    event ProjectFeePaid(address indexed token, address indexed module, address indexed quote, uint256 amount);

    /// @notice The module received its project fees, but its notification callback reverted.
    /// @param token The market's token.
    /// @param module The market's module.
    event ModuleCallbackFailed(address indexed token, address indexed module);

    /// @notice The vault paid ETH from a beneficiary's credit.
    /// @param quote Always zero for an ETH withdrawal.
    /// @param beneficiary Account whose balance was debited.
    /// @param to ETH recipient.
    /// @param amount Amount paid in wei.
    event QuoteClaimed(address indexed quote, address indexed beneficiary, address indexed to, uint256 amount);

    /// @notice The treasury was changed.
    /// @param treasury The new treasury.
    event TreasurySet(address indexed treasury);

    /// @notice A caller other than the hook calls a hook-only function.
    error NotHook();
    /// @notice Invalid configuration, input or measured asset balance.
    error InvalidValue();
    /// @notice No eligible balance exists for the requested claim or direct burn.
    error NothingToClaim();

    /// @dev Reverts with `NotHook` unless the caller is `hook`.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Creates the vault with an immutable hook and referral registry.
    /// @dev Rejects zero dependencies and a treasury equal to this vault.
    /// @param owner_ The owner, who may change fee destinations, shares and the API signer.
    /// @param hook_ The Krakt hook.
    /// @param referrals_ The referral registry.
    /// @param treasury_ The first treasury.
    constructor(address owner_, address hook_, KraktReferrals referrals_, address treasury_)
        Ownable(owner_)
        EIP712("Krakt Fee Vault", "1")
    {
        if (hook_ == address(0) || treasury_ == address(this) || treasury_ == address(0) || address(referrals_) == address(0)) revert InvalidValue();
        hook = hook_;
        referrals = referrals_;
        treasury = treasury_;
    }

    /// @notice Binds both routers and the burner once. Until then the treasury receives all platform fees.
    /// @param router Launch and market trade router.
    /// @param swap Swap router authorized to deposit fees and report V1 trades.
    /// @param buyback Burner bound to this vault. Its KRAKT address determines which fees burn directly.
    /// @param signer Initial signer for reward attribution.
    function configureFees(address router, address swap, address buyback, address signer) external onlyOwner {
        if (
            launchRouter != address(0) || router.code.length == 0 || swap.code.length == 0 || router == swap || signer == address(0)
                || signer == buyback || signer == treasury
        ) revert InvalidValue();
        launchRouter = router;
        swapRouter = swap;
        emit FeeRoutersSet(router, swap);
        if (buyback.code.length == 0 || buyback == treasury || buyback == address(this)) revert InvalidValue();
        KraktBurner burner = KraktBurner(payable(buyback));
        if (address(burner.vault()) != address(this)) revert InvalidValue();
        krakt = burner.krakt();
        buybackWallet = buyback;
        emit BuybackWalletSet(buyback);
        _setSigner(signer);
        emit SharesSet(shares.treasury, shares.referral, shares.creator, shares.buyback);
    }

    /// @notice Binds the converter once and reads the wrapped native token from its router.
    /// @param next Converter configured for this vault and its bound swap router.
    function setConverter(KraktFeeConverter next) external onlyOwner {
        if (address(converter) != address(0) || address(next) == address(0) || next.vault() != this || address(next.router()) != swapRouter)
        {
            revert InvalidValue();
        }
        wrappedNative = next.router().wrappedNative();
        converter = next;
        emit ConverterSet(address(next));
    }

    /// @dev Transient slot for the expected native V1 redemption, cleared after the claim.
    bytes32 private constant V1_RECEIPT = keccak256("KraktFeeVault.v1Receipt");

    /// @notice Fees owed by the V1 contracts were collected.
    /// @param asset The fee asset, or zero for ETH.
    /// @param token The V1 coin traded, or zero when no order is open.
    /// @param trader The trader, or zero when no order is open.
    /// @param gross The amount V1 owed.
    /// @param received The amount that arrived.
    /// @param tradeFee The part that came from this trade.
    event V1Collected(address indexed asset, address indexed token, address indexed trader, uint256 gross, uint256 received, uint256 tradeFee);

    /// @notice Accepts ETH from WETH withdrawals, swap proceeds or an expected V1 redemption.
    receive() external payable {
        if (msg.sender == wrappedNative || msg.sender == swapRouter) return;
        // V1 native redemptions arrive from its PoolManager during exactly one claim.
        bytes32 slot = V1_RECEIPT;
        uint256 expected;
        assembly ("memory-safe") {
            expected := tload(slot)
        }
        if (msg.sender != InkV1.MANAGER || expected == 0 || msg.value != expected) revert InvalidValue();
    }

    /// @notice Collects the vault's outstanding V1 fees without assigning any trade rewards.
    /// @dev Anyone can collect previously accrued credits after a V1 treasury rotation.
    /// @param quote V1 quote asset, or zero for ETH.
    /// @return Amount credited in quote base units, capped at the V1 ledger balance.
    function collectV1(address quote) external nonReentrant returns (uint256) {
        return _collectV1(address(0), quote, address(0), 0);
    }

    /// @notice Collects V1 fees and attributes only the current swap's portion to its order.
    /// @dev KraktSwap calls after the V1 unlock returns and before closing attribution.
    /// @param token V1 market token traded.
    /// @param quote V1 quote asset, or zero for ETH.
    /// @param trader Account executing the order through KraktSwap.
    /// @param eligible Increase in the vault's V1 credit from this hop, in quote base units.
    function recordV1(address token, address quote, address trader, uint256 eligible) external nonReentrant {
        if (msg.sender != swapRouter) revert NotRouter();
        _collectV1(token, quote, trader, eligible);
    }

    /// @dev Claims the full V1 balance and prorates transfer losses between prior fees and this trade.
    function _collectV1(address token, address quote, address trader, uint256 eligible) private returns (uint256 received) {
        if (block.chainid != InkV1.CHAIN || address(converter) == address(0)) revert InvalidValue();
        uint256 gross = InkV1.LEDGER.quoteOwed(quote, address(this));
        if (gross == 0) revert NothingToClaim();
        if (eligible > gross) revert InvalidValue();
        bool native = quote == address(0);
        uint256 before = native ? address(this).balance : IERC20(quote).balanceOf(address(this));
        bytes32 slot = V1_RECEIPT;
        if (native) {
            assembly ("memory-safe") {
                tstore(slot, gross)
            }
        }
        if (InkV1.LEDGER.claimQuote(quote, address(this)) != gross) revert InvalidValue();
        if (native) {
            assembly ("memory-safe") {
                tstore(slot, 0)
            }
            received = address(this).balance - before;
            if (received != gross) revert InvalidValue();
        } else {
            received = Math.min(IERC20(quote).balanceOf(address(this)) - before, gross);
            if (received == 0) revert InvalidValue();
        }
        // V1 claims the entire quote balance. Scale any transfer shortfall proportionally across
        // both parts. Only the isolated hop can see this router's recipients.
        uint256 tradeFee = Math.mulDiv(received, eligible, gross);
        emit V1Collected(quote, token, trader, gross, received, tradeFee);
        if (received > tradeFee) _recordPlatform(Accrual(address(0), quote, address(0), address(0), received - tradeFee, false));
        if (tradeFee != 0) _recordPlatform(Accrual(token, quote, trader, msg.sender, tradeFee, false));
    }

    /// @notice Address changes affect future credits only. Previously credited beneficiaries retain their claims.
    /// @param next Treasury for new fees and newly funded batches.
    function setTreasury(address next) external onlyOwner {
        if (next == address(0) || next == address(this) || next == buybackWallet || next == attributionSigner) revert InvalidValue();
        treasury = next;
        emit TreasurySet(next);
    }

    /// @notice Zero immediately disables new reward attribution. Existing claims stay open.
    /// @param next New signer, or zero to disable attribution.
    function setAttributionSigner(address next) external onlyOwner {
        _setSigner(next);
    }

    /// @dev Every update advances the signed version, even when restoring an earlier signer.
    function _setSigner(address next) private {
        if (next != address(0) && (next == treasury || next == buybackWallet || next == address(this))) revert InvalidValue();
        attributionSigner = next;
        emit AttributionSignerSet(next, ++version);
    }

    /// @notice Sets the allocation of future fees and invalidates outstanding attribution signatures.
    /// @dev The four shares must sum to 10,000 basis points of the fee.
    /// @param treasuryBps Treasury share before unused rewards and rounding.
    /// @param referralBps Referrer's share.
    /// @param creatorBps Combined creator share.
    /// @param buybackBps Buyback or direct burn share.
    function setShares(uint16 treasuryBps, uint16 referralBps, uint16 creatorBps, uint16 buybackBps) public onlyOwner {
        if (uint256(treasuryBps) + referralBps + creatorBps + buybackBps != Types.BPS) revert InvalidValue();
        shares = Shares(treasuryBps, referralBps, creatorBps, buybackBps);
        ++version;
        emit SharesSet(treasuryBps, referralBps, creatorBps, buybackBps);
    }

    /// @notice Routes all future platform fees to the treasury and preserves existing credits.
    function routeAllToTreasury() external onlyOwner {
        setShares(Types.BPS, 0, 0, 0);
    }

    /// @notice The EIP-712 digest the signer signs for one order.
    /// @param router The router that will carry out the order.
    /// @param trader Trading account bound to the signed attribution.
    /// @param orderHash The hash of the order.
    /// @param a Who earns, with a nonce and a deadline.
    /// @return The digest for the current `version`.
    function attributionDigest(address router, address trader, bytes32 orderHash, Attribution memory a) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ATTRIBUTION_TYPEHASH, router, trader, orderHash, a, version)));
    }

    /// @dev Each non-reentrant router has its own temporary context for the duration of exactly one order.
    function _context(address router) private pure returns (bytes32) {
        return keccak256(abi.encode("KraktFeeVault.attribution", router));
    }

    /// @notice Opens reward attribution for the calling router's order. Invalid proofs are ignored.
    /// @param trader Trader whose nonce and identity are bound to the order.
    /// @param orderHash Router-specific hash of the trade instructions.
    /// @param proof ABI-encoded Attribution followed by the signer's 65-byte ECDSA signature.
    function openAttribution(address trader, bytes32 orderHash, bytes calldata proof) external {
        if (msg.sender != launchRouter && msg.sender != swapRouter) revert NotRouter();
        if (proof.length != 225 || attributionSigner == address(0) || trader == address(0)) return;
        // Decode to integers first. Malformed address padding must fall back rather than revert.
        (uint256 ref, uint256 first, uint256 second, uint256 nonce, uint256 deadline) =
            abi.decode(proof[:160], (uint256, uint256, uint256, uint256, uint256));
        if ((ref | first | second) > type(uint160).max || deadline < block.timestamp || usedAttribution[trader][nonce]) return;
        Attribution memory a = Attribution(address(uint160(ref)), address(uint160(first)), address(uint160(second)), nonce, deadline);
        (address recovered, ECDSA.RecoverError err,) =
            ECDSA.tryRecoverCalldata(attributionDigest(msg.sender, trader, orderHash, a), proof[160:]);
        if (err != ECDSA.RecoverError.NoError || recovered != attributionSigner) return;
        usedAttribution[trader][nonce] = true;
        bytes32 slot = _context(msg.sender);
        assembly ("memory-safe") {
            tstore(slot, trader)
            tstore(add(slot, 1), ref)
            tstore(add(slot, 2), first)
            tstore(add(slot, 3), second)
        }
        emit AttributionUsed(trader, msg.sender, nonce, orderHash);
    }

    /// @notice Forgets who earns from the calling router's order. Only a bound router, at the end of the order.
    function closeAttribution() external {
        if (msg.sender != launchRouter && msg.sender != swapRouter) revert NotRouter();
        bytes32 slot = _context(msg.sender);
        assembly ("memory-safe") {
            tstore(slot, 0)
            tstore(add(slot, 1), 0)
            tstore(add(slot, 2), 0)
            tstore(add(slot, 3), 0)
        }
    }

    /// @dev Match both trader and router. Exclude self-rewards, the vault and duplicate creators.
    function _recipients(address router, address trader) private view returns (address ref, address first, address second) {
        if (trader == address(0) || (router != launchRouter && router != swapRouter)) return (address(0), address(0), address(0));
        bytes32 slot = _context(router);
        assembly ("memory-safe") {
            if eq(tload(slot), trader) {
                ref := tload(add(slot, 1))
                first := tload(add(slot, 2))
                second := tload(add(slot, 3))
            }
        }
        if (ref == trader || ref == address(this)) ref = address(0);
        if (first == trader || first == address(this)) first = address(0);
        if (second == trader || second == address(this) || second == first || first == address(0)) second = address(0);
    }

    /// @notice Records hook-backed fees and keeps project fees separate from platform rewards.
    /// @param token Market token whose module earns the project fee.
    /// @param quote Market quote asset, or zero for ETH.
    /// @param trader Trader reported by the hook.
    /// @param router Router whose transient attribution applies to this trader.
    /// @param platformFee Platform fee in quote base units.
    /// @param projectFee Additional amount owed to the market module in quote base units.
    /// @param projectThreshold Minimum accumulated project fee for a payment job. Zero disables the signal.
    /// @return workWaiting True when this accrual brings or keeps project fees at or above a nonzero threshold.
    function record(
        address token,
        address quote,
        address trader,
        address router,
        uint256 platformFee,
        uint256 projectFee,
        uint256 projectThreshold
    ) external onlyHook returns (bool workWaiting) {
        uint256 projAfter;
        if (projectFee != 0) {
            projAfter = projectOwed[token] + projectFee;
            projectOwed[token] = projAfter;
        }
        if (platformFee != 0) _recordPlatform(Accrual(token, quote, trader, router, platformFee, true));
        workWaiting = projAfter >= projectThreshold && projectThreshold != 0;
    }

    /// @notice Credits the fee collected by KraktSwap on external paths, net of transfer taxes.
    /// @param asset Fee asset, or zero for ETH.
    /// @param token Token reported in reward events.
    /// @param trader Account whose open order determines the recipients.
    /// @param amount Nominal fee in asset base units. For ETH this must equal msg.value.
    /// @return received Actual fee credited in base units, capped at the nominal amount.
    function depositSwapFee(address asset, address token, address trader, uint256 amount)
        external
        payable
        nonReentrant
        returns (uint256 received)
    {
        if (msg.sender != swapRouter) revert NotRouter();
        return _deposit(asset, token, trader, amount);
    }

    /// @notice Deposits a platform fee unrelated to a trade. Unused reward shares go to the treasury.
    /// @dev Anyone can deposit ETH or approve the vault to pull ERC-20 tokens.
    /// @param asset The fee asset, or zero for ETH, which is sent along.
    /// @param amount The fee in the asset's base units.
    /// @return received The amount that arrived and was divided.
    function depositFee(address asset, uint256 amount) external payable nonReentrant returns (uint256 received) {
        return _deposit(asset, address(0), address(0), amount);
    }

    /// @dev Measure the token receipt and cap it at the requested fee before allocating shares.
    function _deposit(address asset, address token, address trader, uint256 amount) private returns (uint256 received) {
        if (asset == address(0)) {
            if (msg.value != amount) revert InvalidValue();
            received = amount;
        } else {
            if (msg.value != 0) revert InvalidValue();
            IERC20 coin = IERC20(asset);
            uint256 before = coin.balanceOf(address(this));
            coin.safeTransferFrom(msg.sender, address(this), amount);
            received = coin.balanceOf(address(this)) - before;
            if (received > amount) received = amount;
        }
        if (received != 0) _recordPlatform(Accrual(token, asset, trader, msg.sender, received, false));
    }

    /// @notice A platform fee and the order context used to allocate it.
    struct Accrual {
        /// @notice Market or swap token reported in reward events.
        address token;
        /// @notice Asset in which the fee was paid, or zero for ETH.
        address asset;
        /// @notice Trader for reward attribution, or zero for an unassigned fee.
        address trader;
        /// @notice Source address used to look up the order's transient attribution.
        address router;
        /// @notice Fee in asset base units before allocation.
        uint256 fee;
        /// @notice True when the hook retains custody through PoolManager claims.
        bool fromHook;
    }

    /// @dev All routes share one allocation. Select its backing before any credits are recorded.
    function _credits(Accrual memory a) private returns (mapping(address => uint256) storage) {
        if (a.asset == address(0)) {
            if (a.fromHook) return _hookEth;
            return _directEth;
        }
        uint256 id = currentBatch[a.asset];
        Batch storage b = batches[a.asset][id];
        // The direct burn is never a claim on the sold portion, including after a change of shares.
        uint256 burn = a.asset == krakt ? _part(a.fee, shares.buyback) : 0;
        uint256 forSale = a.fee - burn;
        if (burn != 0) {
            pendingKraktBurn += burn;
            if (a.fromHook) hookKraktBurn += burn;
            emit KraktBurnReserved(burn, a.fromHook);
        }
        if (b.total == 0 && forSale != 0) b.roundingTreasury = treasury;
        pendingSale[a.asset] += forSale;
        b.total += forSale;
        if (a.fromHook) b.hookRemaining += forSale;
        else directReserves[a.asset] += a.fee;
        emit BatchFunded(a.asset, id, forSale, a.fromHook);
        return batchUnits[a.asset][id];
    }

    /// @dev Split the quotient and remainder so the full amount need never be multiplied by the rate.
    function _part(uint256 amount, uint16 bps) private pure returns (uint256) {
        return amount / Types.BPS * bps + (amount % Types.BPS) * bps / Types.BPS;
    }

    /// @dev Credit the treasury with unassigned shares and division remainders. For KRAKT, _credits reserves the burn.
    function _recordPlatform(Accrual memory a) private {
        mapping(address => uint256) storage credits = _credits(a);
        (address ref, address first, address second) = _recipients(a.router, a.trader);
        Shares memory s = shares;
        uint256 inviter = ref == address(0) ? 0 : _part(a.fee, s.referral);
        uint256 creators = first == address(0) ? 0 : _part(a.fee, s.creator);
        uint256 burn = swapRouter == address(0) ? 0 : _part(a.fee, s.buyback);
        uint256 rest = a.fee - inviter - creators - burn;
        credits[treasury] += rest;
        if (burn != 0 && (a.asset == address(0) || a.asset != krakt)) credits[buybackWallet] += burn;
        if (inviter != 0) {
            credits[ref] += inviter;
            emit ReferralCredited(a.token, a.trader, ref, a.asset, inviter);
        }
        if (creators != 0) {
            uint256 other = second == address(0) ? 0 : creators / 2;
            credits[first] += creators - other;
            emit CreatorCredited(a.token, a.trader, first, a.asset, creators - other);
            if (other != 0) {
                credits[second] += other;
                emit CreatorCredited(a.token, a.trader, second, a.asset, other);
            }
        }
        emit PlatformFeeAllocated(a.asset, a.trader, a.router, a.fee, rest, inviter, creators, burn);
    }

    /// @notice Sends accumulated project fees to the market module once they reach the threshold.
    /// @dev Only the hook, as the first step of a trade's fee jobs, while the PoolManager is unlocked. Returns
    /// false without effect when the balance is below `threshold` or `module` is zero. A reverting module callback
    /// does not undo the payment. It emits `ModuleCallbackFailed`. With a zero threshold the call pays even when
    /// nothing is owed.
    /// @param token The market's token.
    /// @param quote The market's quote token, or zero for native ETH.
    /// @param module The market's module.
    /// @param threshold Smallest balance to pay, in quote token base units.
    /// @return True when a payment was made.
    function payModule(address token, address quote, address module, uint256 threshold) external onlyHook returns (bool) {
        uint256 amount = projectOwed[token];
        if (amount < threshold || module == address(0)) return false;
        projectOwed[token] = 0;
        IFeeSource(hook).redeem(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        return true;
    }

    /// @notice Sends pending project fees to the registered module without waiting for the threshold.
    /// @dev Anyone can call outside a PoolManager unlock. The vault redeems the balance through the hook and
    /// requests a work check after notifying the module.
    /// @param token The market's token.
    /// @return amount The amount sent, in quote token base units.
    function flushProjectFees(address token) external returns (uint256 amount) {
        amount = projectOwed[token];
        if (amount == 0) return 0;
        (address quote, address module) = IFeeSource(hook).projectFeeDestination(token);
        if (module == address(0)) return 0;
        projectOwed[token] = 0;
        IFeeSource(hook).redeemUnlocking(quote, amount, module);
        emit ProjectFeePaid(token, module, quote, amount);
        try IFeeModule(module).onProjectFeeReceived(quote, amount) {}
        catch {
            emit ModuleCallbackFailed(token, module);
        }
        IFeeSource(hook).wakeModule(token);
    }

    /// @notice Anyone can destroy the reserved KRAKT without an ETH sale, even with trading paused.
    /// @dev The PoolManager must be locked on entry. Never redeem from inside the trade that records the fee.
    /// @return amount KRAKT destroyed in base units.
    function burnKraktFees() external nonReentrant returns (uint256 amount) {
        amount = _burnKraktFees();
        if (amount == 0) revert NothingToClaim();
    }

    /// @dev Redeem the hook-backed portion and verify both the supply decrease and the vault's remaining balance.
    function _burnKraktFees() private returns (uint256 amount) {
        amount = pendingKraktBurn;
        if (amount == 0) return 0;
        ERC20Burnable coin = ERC20Burnable(krakt);
        uint256 pull = hookKraktBurn;
        pendingKraktBurn = 0;
        hookKraktBurn = 0;
        uint256 held = coin.balanceOf(address(this));
        if (held < directReserves[krakt]) revert InvalidValue();
        directReserves[krakt] -= amount - pull;
        if (pull != 0) {
            IFeeSource(hook).redeemUnlocking(krakt, pull, address(this));
            if (coin.balanceOf(address(this)) != held + pull) revert InvalidValue();
        }
        uint256 supply = coin.totalSupply();
        coin.burn(amount);
        if (coin.totalSupply() != supply - amount || coin.balanceOf(address(this)) != held + pull - amount) revert InvalidValue();
        emit KraktFeesBurned(amount);
    }

    /// @notice Converts part of a fee batch to ETH under the converter's price and liquidity limits.
    /// @dev The first sale freezes the batch total. A KRAKT sale also burns any pending direct burn reserve.
    /// @param asset Original fee token, excluding WETH. Use unwrapBatch for WETH.
    /// @param id Batch sequence number for this asset.
    /// @param amount Requested slice in original fee token units, before any wrapping.
    /// @param least Caller-supplied minimum ETH proceeds in wei.
    /// @param deadline Last Unix timestamp in seconds for execution.
    /// @param paths Routes from the converter's selected input token to ETH.
    /// @return received ETH received in wei, or zero if the converter deferred the sale.
    function convertBatch(address asset, uint256 id, uint128 amount, uint256 least, uint256 deadline, KraktSwap.Path[] calldata paths)
        external
        nonReentrant
        returns (uint256 received)
    {
        Batch storage b = batches[asset][id];
        if (asset == address(0) || asset == wrappedNative || amount == 0 || amount > b.total - b.sold) revert InvalidValue();
        KraktFeeConverter.Sale memory sale = converter.planSale(msg.sender, asset, amount, least, deadline, paths);
        if (sale.minimum == 0) return 0;
        if (asset == krakt) _burnKraktFees();
        bool wrapped = sale.input != asset;
        uint256 missing = _prepare(asset, id, b, amount, wrapped);
        uint256 debit;
        (received, debit) = _sell(asset, amount - missing, deadline, paths, sale);
        directReserves[asset] -= debit;
        if (wrapped) emit WrapperSettlement(asset, id, amount, missing, debit);
        // Any unspent stock stays in this batch. A measured transfer shortfall has already left the Hook.
        _fund(asset, id, b, debit + missing, received);
    }

    /// @notice Anyone may unwrap a whole WETH batch. Neither the output nor the recipient is caller-controlled.
    /// @param id WETH batch sequence number.
    /// @return received Wei received and added to the batch proceeds.
    function unwrapBatch(uint256 id) external nonReentrant returns (uint256 received) {
        address asset = wrappedNative;
        Batch storage b = batches[asset][id];
        uint256 amount = b.total;
        if (asset == address(0) || amount == 0 || b.sold != 0) revert InvalidValue();
        _prepare(asset, id, b, amount, false);
        directReserves[asset] -= amount;
        uint256 beforeEth = address(this).balance;
        uint256 beforeWeth = IERC20(asset).balanceOf(address(this));
        IWeth9(asset).withdraw(amount);
        received = address(this).balance - beforeEth;
        if (received != amount || IERC20(asset).balanceOf(address(this)) != beforeWeth - amount) revert InvalidValue();
        _fund(asset, id, b, amount, received);
    }

    /// @dev Keep reserves across every batch covered. Only reviewed share-based stock may round down by 1 part in 1e9.
    function _prepare(address asset, uint256 id, Batch storage b, uint256 amount, bool wrapped) private returns (uint256 missing) {
        uint256 before = IERC20(asset).balanceOf(address(this));
        if (before < directReserves[asset]) revert InvalidValue();
        if (b.sold == 0) {
            if (currentBatch[asset] != id) revert InvalidValue();
            currentBatch[asset] = id + 1;
        }
        uint256 direct = b.total - b.sold - b.hookRemaining;
        if (amount > direct) {
            uint256 pull = amount - direct;
            b.hookRemaining -= pull;
            IFeeSource(hook).redeemUnlocking(asset, pull, address(this));
            uint256 delivered = IERC20(asset).balanceOf(address(this)) - before;
            if (delivered != pull && (!wrapped || !withinStockTolerance(delivered, pull))) revert InvalidValue();
            if (delivered < pull) missing = pull - delivered;
            directReserves[asset] += pull - missing;
        }
    }

    /// @dev Verify the router's report against balance changes and clear both swap and wrapper approvals.
    function _sell(address asset, uint256 amount, uint256 deadline, KraktSwap.Path[] calldata paths, KraktFeeConverter.Sale memory sale)
        private
        returns (uint256 received, uint256 debit)
    {
        IERC20 original = IERC20(asset);
        IERC20 input = IERC20(sale.input);
        uint256 held = original.balanceOf(address(this));
        uint256 sharesBefore;
        uint256 vaultBefore;
        if (asset != sale.input) {
            // A rounded Hook delivery may only reduce the mint. Keep the floor for the full nominal quote.
            uint256 preview = IERC4626(sale.input).previewDeposit(amount);
            if (preview == 0 || preview > sale.units || !withinStockTolerance(IERC4626(sale.input).convertToAssets(preview), amount)) {
                revert InvalidValue();
            }
            sale.units = preview;
            sharesBefore = input.balanceOf(address(this));
            vaultBefore = original.balanceOf(sale.input);
            original.forceApprove(sale.input, amount);
            uint256 minted = IERC4626(sale.input).deposit(amount, address(this));
            original.forceApprove(sale.input, 0);
            if (
                minted != sale.units || input.balanceOf(address(this)) != sharesBefore + minted
                    || original.allowance(address(this), sale.input) != 0
            ) revert InvalidValue();
        }
        input.forceApprove(swapRouter, sale.units);
        uint256 beforeEth = address(this).balance;
        uint256 reported = KraktSwap(payable(swapRouter)).swapFees(sale.input, address(0), sale.units, sale.minimum, deadline, paths);
        received = address(this).balance - beforeEth;
        input.forceApprove(swapRouter, 0);
        debit = held - original.balanceOf(address(this));
        if (
            received != reported || received < sale.minimum || input.allowance(address(this), swapRouter) != 0 || debit > amount
                || (debit != amount && (asset == sale.input || !withinStockTolerance(debit, amount)))
        ) revert InvalidValue();
        if (asset != sale.input) {
            IERC4626 wrapper = IERC4626(sale.input);
            if (
                wrapper.asset() != asset || input.balanceOf(address(this)) != sharesBefore
                    || !withinStockTolerance(original.balanceOf(sale.input) - vaultBefore, amount)
                    || !withinStockTolerance(wrapper.convertToAssets(sale.units), amount)
            ) revert InvalidValue();
        }
    }

    /// @dev Reduce pending units by the actual debit plus any delivery shortfall and accrue measured ETH.
    function _fund(address asset, uint256 id, Batch storage b, uint256 amount, uint256 received) private {
        pendingSale[asset] -= amount;
        b.sold += amount;
        b.proceeds += received;
        emit BatchConverted(asset, id, amount, received, b.total - b.sold);
    }

    /// @notice Calculates the unsettled share of a batch's ETH proceeds, including partial sales.
    /// @param asset Original fee token.
    /// @param id Batch sequence number for this asset.
    /// @param beneficiary Account whose units determine the payout.
    /// @return Wei available for settlement, excluding amounts already credited.
    function batchClaimable(address asset, uint256 id, address beneficiary) public view returns (uint256) {
        Batch storage b = batches[asset][id];
        if (b.proceeds == 0) return 0;
        return Math.mulDiv(batchUnits[asset][id][beneficiary], b.proceeds, b.total) - batchSettled[asset][id][beneficiary];
    }

    /// @notice Credits a beneficiary with proceeds from the selected batches without transferring ETH.
    /// @param keys Batches to settle. The list must be nonempty.
    /// @param beneficiary Account that owns the batch units. Anyone may settle on its behalf.
    /// @return amount Newly credited wei, excluding any separate treasury rounding credit.
    function settleBatches(BatchKey[] calldata keys, address beneficiary) external nonReentrant returns (uint256 amount) {
        if (beneficiary == address(0) || keys.length == 0) revert InvalidValue();
        return _settle(keys, beneficiary);
    }

    /// @dev Calculate a cumulative fraction, then subtract prior settlements. Rounding is independent of sale chunking.
    function _settle(BatchKey[] calldata keys, address beneficiary) private returns (uint256 amount) {
        for (uint256 i; i < keys.length; ++i) {
            address asset = keys[i].asset;
            uint256 id = keys[i].id;
            Batch storage b = batches[asset][id];
            uint256 units = batchUnits[asset][id][beneficiary];
            if (units == 0 || b.proceeds == 0 || finalized[asset][id][beneficiary]) continue;
            uint256 due = batchClaimable(asset, id, beneficiary);
            if (due != 0) {
                batchSettled[asset][id][beneficiary] += due;
                b.settled += due;
                amount += due;
                emit BatchSettled(asset, id, beneficiary, due);
            }
            // No dust may move until every beneficiary's final entitlement has been accounted for.
            if (b.sold == b.total) {
                finalized[asset][id][beneficiary] = true;
                b.finalizedUnits += units;
                if (b.finalizedUnits == b.total && b.proceeds > b.settled) {
                    uint256 dust = b.proceeds - b.settled;
                    b.settled += dust;
                    convertedCredit[b.roundingTreasury] += dust;
                    emit RoundingCredited(asset, id, b.roundingTreasury, dust);
                }
            }
        }
        if (amount != 0) convertedCredit[beneficiary] += amount;
    }

    /// @notice Settle selected batches and withdraw the caller's converted ETH, optionally including native fee credits.
    /// @param keys Batches to settle first. An empty list withdraws existing credits only.
    /// @param to ETH recipient.
    /// @param includeNative Whether to withdraw native fee credits alongside conversion proceeds.
    /// @return amount Total wei paid to the recipient.
    function claimConverted(BatchKey[] calldata keys, address to, bool includeNative) external nonReentrant returns (uint256 amount) {
        _settle(keys, msg.sender);
        return _payEth(msg.sender, to, includeNative);
    }

    /// @notice Withdraws the caller's native fees and already settled conversion proceeds.
    /// @param quote Must be zero for ETH. Token units cannot be withdrawn.
    /// @param to ETH recipient.
    /// @return amount Total wei paid to the recipient.
    function claimQuote(address quote, address to) external nonReentrant returns (uint256 amount) {
        return _claim(quote, msg.sender, to);
    }

    /// @notice Sends the current treasury's native fees and settled proceeds to the treasury.
    /// @param quote Must be zero for ETH.
    /// @return amount Total wei paid to the treasury.
    function payTreasury(address quote) external nonReentrant returns (uint256 amount) {
        return _claim(quote, treasury, treasury);
    }

    /// @notice Sends native fees and settled buyback proceeds to the bound burner.
    /// @param quote Must be zero for ETH.
    /// @return amount Total wei paid to the burner.
    function payBuyback(address quote) external nonReentrant returns (uint256 amount) {
        return _claim(quote, buybackWallet, buybackWallet);
    }

    /// @dev Preserve the quote-based claim interface while restricting payouts to ETH.
    function _claim(address quote, address beneficiary, address to) private returns (uint256) {
        if (to == address(0) || to == address(this)) revert InvalidValue();
        if (quote != address(0)) revert NothingToClaim();
        return _payEth(beneficiary, to, true);
    }

    /// @dev Clear each included balance before redeeming hook claims and paying locally held ETH.
    function _payEth(address beneficiary, address to, bool includeNative) private returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert InvalidValue();
        uint256 pool = includeNative ? _hookEth[beneficiary] : 0;
        uint256 direct = includeNative ? _directEth[beneficiary] : 0;
        uint256 converted = convertedCredit[beneficiary];
        amount = pool + direct + converted;
        if (amount == 0) revert NothingToClaim();
        if (pool != 0) _hookEth[beneficiary] = 0;
        if (direct != 0) _directEth[beneficiary] = 0;
        if (converted != 0) convertedCredit[beneficiary] = 0;
        emit QuoteClaimed(address(0), beneficiary, to, amount);
        if (pool != 0) IFeeSource(hook).redeemUnlocking(address(0), pool, to);
        if (direct + converted != 0) Currency.wrap(address(0)).transfer(to, direct + converted);
    }

    /// @notice Withdraws the caller's available ETH once using the first native entry.
    /// @param quotes Asset list containing at least one zero address for ETH.
    /// @param to ETH recipient.
    /// @return amounts Wei paid at the first ETH index and zero at every other index.
    function claimQuotes(address[] calldata quotes, address to) external nonReentrant returns (uint256[] memory amounts) {
        if (to == address(0) || to == address(this) || quotes.length == 0) revert InvalidValue();
        amounts = new uint256[](quotes.length);
        for (uint256 i; i < quotes.length; ++i) {
            if (quotes[i] == address(0)) {
                amounts[i] = _payEth(msg.sender, to, true);
                return amounts;
            }
        }
        revert NothingToClaim();
    }

    /// @notice ETH withdrawable now, or raw units in the current open batch for a non-native asset.
    /// @dev Use batchUnits and batchClaimable for frozen batches, including partially converted ones.
    /// @param quote Fee asset, or zero for ETH.
    /// @param beneficiary Account whose balance to read.
    /// @return Withdrawable wei for ETH or open batch units for a token.
    function quoteOwed(address quote, address beneficiary) external view returns (uint256) {
        if (quote == address(0)) return nativeOwed(beneficiary);
        return batchUnits[quote][currentBatch[quote]][beneficiary];
    }

    /// @notice Native fees and settled conversion proceeds, in wei. Excludes unsettled batch entitlements.
    /// @param beneficiary Account whose ETH credits to sum.
    /// @return Wei available without further batch settlement.
    function nativeOwed(address beneficiary) public view returns (uint256) {
        return _hookEth[beneficiary] + _directEth[beneficiary] + convertedCredit[beneficiary];
    }

    /// @notice Checks whether accumulated project fees reach the job threshold.
    /// @dev The quote argument is unused because project fees are keyed by market.
    /// @param token The market's token.
    /// @param threshold The market's job threshold, in quote base units.
    /// @return True when the accumulated balance reaches the threshold.
    function hasWork(address token, address, uint256 threshold) external view returns (bool) {
        return projectOwed[token] >= threshold;
    }

    /// @notice Checks whether accumulated project fees reach the supplied overdue limit.
    /// @dev The quote argument is unused because project fees are keyed by market.
    /// @param token The market's token.
    /// @param limit The level that counts as overdue, in quote base units.
    /// @return True when the accumulated balance reaches the limit.
    function overdue(address token, address, uint256 limit) external view returns (bool) {
        return projectOwed[token] >= limit;
    }
}
