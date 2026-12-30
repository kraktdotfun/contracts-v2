# Dual Activation for Krakt V2

The NFT deployment registers Dual as a public launch type. Application visibility is configured separately. This document describes the onchain lifecycle, reward accounting and integration checks for an unreleased candidate.

## What creators choose

Dual is the first choice for a new coin-backed NFT launch when it is enabled for the selected deployment. An explicit legacy selection keeps its own rules. Plain coins, Project coins, 404 cards and standalone drops remain separate. Existing assets and listings are not converted. The mobile launcher opens the web creator with a network and launch type. Users review and sign the transaction there.

Supply is capped at 100,000 simultaneous artworks. One unit reserves a fixed number of project coins, specified in the coin's smallest units. It must be positive and divisible by 50, and the product of unit and supply must fit the coin supply. The creator publishes an IPFS folder ending in a slash, with files numbered from 1 through the maximum supply and a .json suffix. The contract enforces the prefix and slash. Creators must check the CID, metadata and referenced image contents and maintain pinning. Artwork is visible before ordering. The random assignment is revealed later.

### Optional resale royalties

Every Dual launch sets one ERC-2981 royalty for both the backed and permanent ERC-721 collections. The web and SDK default is 0%. Enter a percentage in steps of 0.01% up to 10%. With a positive rate the creator can use the launching wallet or select another nonzero EVM address. Check the receiver before signing. Both fields are permanent, including after manager changes, transfers and upgrades. A wallet that loses access cannot redirect future royalties. For a managed project, consider a payout address whose signers the project can rotate.

The last two settings are royaltyBps and royaltyReceiver. Disabled terms must be (0, zero address). Enabled terms must use 1 through 1,000 basis points and a nonzero receiver. The controller validates and stores the terms at initialization and publishes RoyaltySet once. It initializes each edition with identical terms in the same transaction. There is no setter or per-token override.

Both editions support ERC-165 interface ID 0x2a55205a. Call royaltyInfo(tokenId, salePrice) on the edition contract. The quote is collection-wide, can be read before a mint, and is independent of token existence. Confirm current ownership separately. The amount rounds down to whole units of the sale currency. A 3.75% royalty on a sale of 100 USDC with six decimals quotes 3,750,000 base units. A zero sale price yields zero.

The marketplace decides whether to pay. The NFT contract never takes payment during a transfer. The royalty does not reduce the backing, alter any reward weights, change the fixed NFT trading-fee allocation, or add a charge to reveal, return, redemption or upgrade. It does not apply to trades of the project coin. An upgrade retires the old serial and the new permanent serial uses the same royalty.

### How much each NFT earns

Choose one reward mode when creating the collection. Equal is the app and SDK default. The project must fund NFT rewards in every mode. The NFT fee floor, mode, boundaries and weights are fixed in the launch transaction. The creator can still manage the rest of the Project fee. The three rules are mutually exclusive.

| Mode | Backed | Permanent | Effect of upgrade |
| --- | --- | --- | --- |
| 0 · Equal | 1× | 1× | Same weight |
| 1 · Rarity | Artwork tier | Same artwork tier | Same tier and weight |
| 2 · Commitment | 1× | 1.5× | Only future earnings use the higher weight |

The mode affects the share of a common reward budget. It never changes the number of coins reserved or returned. When only a 1× NFT and a 2× NFT are active throughout an interval, they share the interval's distributable rewards in a 1 to 2 ratio, subject to rounding. There is no guaranteed payout or fixed yield.

For Rarity, provide 2 to 8 inclusive artwork boundaries and the same number of weights. Both arrays strictly increase. The first boundary must be positive and the last must equal the artwork supply. A raw weight is twice the displayed multiplier. The first must be 2 and the largest allowed value is 10. The creator chooses how many artworks each tier contains. A higher weight does not guarantee that fewer artworks have it. For Equal and Commitment both arrays must be empty.

For example, a supply of 1,000 with tierEnds [800, 980, 1000] and tierWeights [2, 4, 10] gives art 1–800 a 1× weight, art 801–980 a 2× weight and art 981–1000 a 5× weight. These counts describe the initial supply. Available artwork changes with each draw, return and redemption. The contract never consults the art's JSON, a marketplace rank or a server to determine economic rarity.

### Revealing and checking the result

Read previews(previewId) for the owner, expiry and artwork number. Before the holder acts, read artworkRewards(art) for the tier and both raw weights. Rarity tiers start at 1. Tier 0 means the project uses Equal or Commitment. The preview and issuance use the same calculation. After activation compare weight(id), isPermanent(id), and artOf(id) on the correct edition with the preview. The controller's serial number, preview ID and artwork number have different meanings. A weight of zero means that the serial is absent or retired. In particular, a weight of 3 can describe a backed rarity NFT.

The random assignment uses the Pyth Entropy callback, queue order and the available artwork pool. No holder chooses an artwork by number. The callback reveals the artwork before the holder commits to a permanent burn. The holder can return a result and try again. Each such return burns 2% of the fixed unit and each new request pays a provider fee. This makes repeat attempts costly. It does not prevent rarity hunting, preference for particular images, concentration of high weights or changing odds as the pool empties. A returned artwork retains its original tier if drawn again. Public launch review should consider these incentives and tier concentrations.

## What holders do

| Action | Effect on the holder and the reserve |
| --- | --- |
| Request 1–10 previews | Approve only the required coins. Read orderCapacity, MAX_PER_ORDER and orderFee just before signing. The controller reserves the coins and the sender pays the Pyth request fee in native currency. |
| Wait for randomness | The controller processes answered orders in queue order. Anyone can call deliver to continue a pending batch. Before activation the preview is nontransferable, has no ERC-721 token and earns no rewards. |
| No answer after 24 hours | Anyone can call callOff on an unanswered request. The original buyer receives the reserved project coins in full. The Pyth fee was spent when requesting randomness. |
| Choose Backed | The chosen artwork becomes a backed ERC-721 at the displayed backed weight. Its project coins stay in the controller. |
| Choose Permanent | The controller burns the entire unit and issues a permanent ERC-721 at the displayed permanent weight. There is no redemption right. |
| Return or expire | A preview can be returned by the buyer before the deadline. At or after 72 hours from delivery, anyone can settle it for the buyer. The contract burns 2% and returns 98%. Expiration alone sends no transaction. |
| Redeem a backed NFT | Its owner retires the serial and receives 98% of the backing. The contract burns 2%. The artwork may re-enter a future draw. |
| Upgrade a backed NFT | Its owner retires the old serial, burns all of its backing and receives the same artwork under a fresh serial in the permanent collection. This cannot be reversed. |

The two editions have different ERC-721 addresses. Only the current owner can redeem or upgrade a backed token. An approved marketplace operator can transfer it under its approval. A listing references the old collection and serial, which cannot transfer after retirement. A subsequent reissue of the same artwork has a new serial. Marketplaces may still show stale offers. Display chain, contract, serial, current owner and backing state, and never infer a redemption right from the image.

## Fee policy and accounting

Dual uses the ordinary Project manager for the remaining fee. The launch locks a positive NFT fee in basis points of trade volume within the total project rate. A creator may adjust the project fee within the cap and above or at the locked floor. They retain the ordinary controls over the rest, including delayed split updates. No fee-management renunciation is required.

For example, with a 100 bps project fee and 50 bps locked, a trade of 10,000 quote units funds 50 for NFT holders and 50 for the remaining project split, plus the separate platform fee. With a 200 bps project rate the NFT portion is still 50 and the remainder becomes 150. Amounts are subject to integer rounding. A changed rate requires successful settlement at the old rate first.

The vault receives the actual project fee. The module allocates a cumulative rounded-up fraction at the fixed-to-current rate, carrying the division remainder forward while the rate stays constant. The hook rejects a request to reapply the same rate. The previous carry and pending fees remain intact. A different rate starts a new interval. Read previewNftPayout with the actual incoming project fee to project the next amount. Repeated rate changes and smallest-unit rounding deserve explicit economic review. The project tools array uses index 2 for this controller, with zero discretionary share. A manager cannot redirect the fixed share as a normal payee.

Rewards stream over seven days by default with the active weights in half units. Read `PERIOD()` for the next funded period. A registry update leaves current accruals in place until the next eligible funding event. Only activated NFTs count. The controller stores the edition and weight separately and updates the denominator at issuance and retirement. Ordinary trades do not scan the tier table or enumerate holders. Claims attached to an active NFT move with it on sale. Retiring a backed serial credits accrued rewards to its former owner, who withdraws them separately. A newly issued serial starts at the current accounting checkpoint. Tiny unallocated rounding units can remain reserved. A failed best-effort reward sync can be retried separately. Check balances and liabilities throughout a period and at completion.

## Contract and integration references

| Item | Expected value |
| --- | --- |
| Type and UI | keccak256 of KRAKT_TYPE_DUAL_NFT, SDK DUAL_NFT, creator NFT_DUAL, link type=dual |
| Deployment | Explicit --nfts, DUAL_MODULE, MARKET_TOKEN_DEPLOYER, drops and packs open |
| Registry | Enabled for everyone, fee mask 0x0e, token kind 4, protocol fee 100. The website offers it once it is shown in admin. |
| Manager setup | ProjectConfig, identityHash zero, initial payoutBps positive, toolShares[2] zero. Encode the settings tuple in nfts. |
| Settings tuple | string name, string symbol, string baseURI, uint32 supply, uint128 coinsPerNft, uint16 nftFeeBps, uint8 rewardMode, uint32[] tierEnds, uint16[] tierWeights, uint16 royaltyBps, address royaltyReceiver |
| Reward policy | Confirm RewardModeSet, rewardMode(), tiers() and maxSupply() on the controller. Re-encode launches with the current SDK. Discard earlier serialized drafts. The six-field and nine-field Dual tuples are obsolete. |
| Royalty policy | Compare RoyaltySet with royaltyBps() and royaltyReceiver(). Verify both editions support ERC-2981 and quote the same recipient and amount. |
| Discover editions | Read market.module, module.tools(2), controller.backed() and controller.permanent(). Confirm controller.fundingFixed(). |
| Events | Resolve events by network and emitting address. Cross-check controller and edition creation, ERC-721 transfers, art IDs, preview IDs, retirement, replacement and withdrawal. ERC-721 transfers must stay separate from fungible transfers. |

Verify the pinned artwork and encoded metadata before submitting a launch.

## Review and verification

Use the Solidity compiler, dependencies, source paths, line endings and settings supplied with this package. Run from the contract package root.

~~~sh
forge build src --sizes
node script/check-abi.mjs --strict
GJ_IDX=0 GJ_MARKET=0 forge test --no-match-path '**/*.fork.t.sol'
forge test --isolate --match-path 'test/suite/nft/DualLaunch.t.sol' --match-test 'test_gas' -vv
INK_RPC="$INK_ARCHIVE_URL" INK_BLOCK="$REVIEWED_BLOCK" forge test --match-path '**/*.fork.t.sol'
~~~

The historical callback test pins block 64,792,984 independently of the general block. The archive endpoint must serve that block. Without INK_RPC, fork tests skip. A passing replay cannot show whether a live provider will fulfill a new paid request.

Review the following properties across mixed operations.

- Project coins in custody cover promised orders, outstanding previews and backed NFTs. Track donated coins independently. A permanent serial has zero backing.
- The available pool, deferred returns, previews and active editions conserve artwork inventory. Promised slots are included in available. Returned artwork must not change pending draws. Evaluate wait times and inventory availability under continuous ordering.
- Callbacks can arrive out of order. Unanswered orders allow full coin recovery after the timeout. Review answered but undelivered orders and gas-bounded delivery for the largest batch.
- Check both royalty quotes at zero, one basis point and the 1,000 basis point cap. Reject an inconsistent receiver or a rate above the cap. Recheck after transfers, fee changes and upgrades. Verify that a marketplace can skip payment without blocking exits.
- The reward denominator equals the sum of weight(id) for every active serial across both editions. Match each to its artwork and mode. Check every tier edge, returns, recycled artwork and credit on upgrade. Reconcile funded amounts against paid, owed, credited, streaming, waiting and rounding amounts. Validate quote failures and subsequent recovery.
- Direct transfers, operator approvals, listing order, repeated artwork, upgrades, expiry, cancellations and credit withdrawals preserve the correct beneficiary. Activation mints to the requesting account, so contract wallets must be able to manage ERC-721s.
- Test empty, small and active markets with native and six-decimal quotes. Compare equivalent trading paths, including automatic payout work. Ordinary buys and sells must never request entropy.
- Review the shared KraktRewards and KraktProjectModule changes for ordinary launches as well as Dual. Recheck the runtime size limit on every build.
- Validate visibility against the exact deployment and registry. Confirm that suspending creation leaves existing settlement and claims usable. Review owner controls and check the on-chain flags independently of any admin display.
