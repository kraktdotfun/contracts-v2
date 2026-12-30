# V2 platform fees, batch conversions and ETH claims

## Where the money goes

The V2 Hook takes its live platform rate on the market quote. KraktSwap has its own outside rate. Each starts at 100 basis points and can be set independently from 0 to 100. It skips its extra fee on paths through a recognized Krakt Hook. V1 markets retain their original fee rates. After the separately authorized Ink cutover, their platform revenue enters this same V2 vault. Standalone NFT drops pay their platform fee into the same vault with `depositFee`. It belongs to no signed order, so the inviter and creator parts go to treasury and the buyback gets its 30%. The drop factory's owner can choose another receiver with `setTreasury`, which then keeps the whole fee. Project fees, holder distributions and market-specific buybacks remain separate.

Both V2 trading routes settle in KraktFeeVault. The Hook backs its credits with PoolManager claims. External paths deposit the actual received input or output fee in the vault. A mixed order can create credits from both sources. No beneficiary must accept a payment during the swap.

With a $1,000 fee base and a 1% fee, assume exactly $10 collected, before any transfer taxes. The amounts below represent value in the collected asset.

| Valid recipients | Treasury | Referrer | Creator total | KRAKT burn budget |
| --- | ---: | ---: | ---: | ---: |
| Both roles | $5 | $1 | $1 | $3 |
| Referrer only | $6 | $1 | $0 | $3 |
| Creator only | $6 | $0 | $1 | $3 |
| Neither role | $7 | $0 | $0 | $3 |

Each non-treasury share rounds down in base units. Treasury receives the remainder. A single eligible creator earns the whole creator allocation. A second distinct eligible creator receives half, rounded down. The primary creator receives any odd base unit. Submit the primary first. A second entry alone earns nothing. The trader and the vault cannot receive attribution for that trade. Select the referrer and creator roles independently. If a single wallet legitimately qualifies for both, the credits add up.

## Bringing V1 revenue into the same vault

The V1 Hook still records platform fees in its original ledger. The V2 deployment only reads the historical contracts. The Ink ledger, Hook, PoolManager, adapter and market core are pinned in `src/fees/InkV1.sol`. There is no new fee splitter, intermediate treasury or operator withdrawal key.

**Before activation**, a V1 trade through KraktSwap continues paying its existing V1 beneficiaries. A V2 proof cannot create rewards against those funds. Keep the app from promising V1 rewards until `KraktFeeConverter.v1RewardsActive()` is true.

**Activation is a later V1 owner decision.** The V1 ledger's `referralShareBps()` must be zero and its `treasury()` must identify the verified V2 **fee vault**. Use the vault address here, distinct from the beneficiary returned by V2's `treasury()`. Existing V1 treasury and referral credits remain owed to their original addresses. Project fees and holder payouts stay with their markets. V1 needs no new trusted router for this attribution.

| Source after activation | When V2 allocates | Reward treatment |
| --- | --- | --- |
| V1 pool via a KraktSwap reward entrypoint | After the V1 hop unlock returns, in the same order | Valid proof gives the usual referrer and creator shares |
| V1 pool via ordinary KraktSwap or invalid proof | Same settlement as a signed hop | Unused shares go to treasury |
| Legacy V1 router, direct trades, background jobs, fee sales or buybacks | A later eligible KraktSwap hop in that quote or `collectV1(quote)` | Treasury and burn only |
| V2 Hook and external swaps | At V2 settlement | Existing proof and fallback rules |

The V1 Hook charges the market's fee once. KraktSwap skips its own surcharge on a V1 path. Different pools on one route can each collect their own Hook fee. The order proof covers the full path and applies the same recipients to its eligible hops. A valid proof does not give anyone rewards on an unrelated trade or on an earlier balance.

For each V1 hop, KraktSwap snapshots the amount owed to the V2 vault immediately before the pool swap, after paying the input. It measures the increase before taking the output. The converter caps this change at the platform part of that hop's fee, excluding nested work. For an exact-input sale it uses the smallest gross output compatible with V1 rounding. An ambiguous base unit goes through the fallback allocation.

Once the PoolManager locks again, the V2 vault claims only its own V1 balance in that quote. V1 pays the entire balance at once. V2 measures the receipt and allocates the isolated hop and the remaining balance separately. For example, $30 of earlier fees and $10 from a newly signed hop with both roles give $26 to treasury, $1 to each role and $12 to burn at default shares. A token transfer shortfall scales the eligible amount proportionally. Native receipt must match exactly. Failed settlement reverts the transaction.

Anyone may call `collectV1(quote)` even after a future change of the V1 treasury. This operation has no selectable recipient, never uses a proof and can only recover credits already assigned to the V2 vault. It reverts on zero credit. Use the zero address for ETH. Sweep quiet assets periodically. Uncollected V1 revenue uses the shares and treasury in force when it enters V2. Collect outstanding assets before changing those settings if the old allocation must apply.

If the V1 referral rate is re-enabled, V2 stops assigning signed rewards for V1 hops to avoid double payment. V1 treasury credits belonging to V2 remain collectible with the fallback split. To reconcile, read `V1Collected` for the nominal credit, actual receipt and isolated trade fee. The trade fee is a portion of the receipt. Use `PlatformFeeAllocated` for the actual rewards, including zero when proof verification fails.

## Signing one trade

1. The API identifies the trader, eligible referrer and up to two eligible creators. Apply fraud checks before signing. A missing recipient is the zero address. For an external token with no verified creator, leave the creator fields empty. The legacy registry is disabled in production and a binding cannot earn a reward.
2. Read the current vault address, chain ID and `version()`. Build the order hash below from the exact Solidity ABI tuples. Generate an unused uint256 nonce for the trader across both routers. Choose a short Unix expiry. Use the configured ECDSA account for attribution only.
3. Sign the EIP-712 message. The domain has name `Krakt Fee Vault`, version `1`, the current chain ID and the vault as verifying contract. The numeric version inside the message is the current vault configuration version.
4. Send the proof as a separate bytes argument to the selected router. Trader signatures and token approvals remain independent. Clients may submit empty bytes on an attribution timeout. The contract does not call an HTTP service.

```text
Attribution(address router,address trader,bytes32 orderHash,address referrer,address creator,address secondCreator,uint256 nonce,uint256 deadline,uint256 version)
```

| Method | Trader | orderHash |
| --- | --- | --- |
| KraktRouter.tradeWithRewards, tradeWithPermitAndRewards | Caller | `keccak256(abi.encode(order))` using RewardOrder |
| KraktRouter.launchAndBuyWithRewards | Creator calling the method | `keccak256(abi.encode(tokenConfig, config, amountIn, minTokensOut, deadline))` |
| KraktRouter.buyForWithRewards | Signed trader | `buyOrderDigest(order)` |
| KraktRouter.launchAndBuyForWithRewards | Signed creator | `launchOrderDigest(tokenConfig, config, order)` |
| KraktSwap.swapWithRewards, swapSignedWithRewards | Caller | `keccak256(abi.encode(order, paths))` including every hop |

RewardOrder contains token, isBuy, amountIn, minOut, recipient, deadline and exactOutput in that order. For exact output use the maximum input and exact target output. Verify the digest against `attributionDigest(router, trader, orderHash, a)` where `a` is the vault Attribution tuple.

```solidity
bytes memory proof = bytes.concat(
    abi.encode(referrer, creator, secondCreator, nonce, deadline),
    abi.encodePacked(r, s, v)
);
```

The proof occupies 225 bytes with a 65-byte canonical signature and v of 27 or 28. The routers scope attribution to one non-reentrant order and explicitly clear transient data after settlement. A successful valid proof consumes its nonce. A reverted trade rolls the nonce back. Invalid, expired, malformed or reused proofs earn no new rewards. An already issued valid proof works while the API is offline. Removing a proof is possible and forfeits the rewards for that trade. A trade with a bad user signature, expired trade deadline, missing approval or insufficient output can still revert.

Unsigned methods, direct third-party trades and automated orders without proofs use the same treasury fallback. No later backfill or retroactive ban exists. Until application integration is complete all ordinary trades use this fallback.

## From fee units to ETH

At trade time the vault credits beneficiaries using the current addresses and shares. The API cannot revise these units later. Native ETH is claimable directly. Other platform fees enter per-asset batches, with one exception for fees already collected in KRAKT. Hook claims and direct deposits stay separately backed. The first executed sale freezes that batch and starts a new one for subsequent trades. A reference sample alone leaves the batch open.

### Direct KRAKT burns and V1 conversion

For every 100 KRAKT of platform fees entering V2 at the default shares, the vault reserves 30 KRAKT for direct destruction. Only 70 units enter the sale batch. With both reward roles present, treasury earns 50/70 of the realized ETH and the referrer and creators each earn 10/70. With neither role present, treasury earns all the ETH from the 70. No second buyback allocation applies to those sale proceeds.

The user trade only reserves the burn. Anyone may call `burnKraktFees()` outside the swap. An executing KRAKT sale also clears the entire outstanding reserve, including units from more recent trades. Burning uses the token's `burn` function and verifies both balance and supply changes. A failed sale rolls back any burn in that transaction. The separate burn call is available even when sales are paused.

KRAKT sales use exactly one direct V1 KRAKT to native ETH hop. The V1 Hook collects its normal fees. After cutover those fees enter the unsigned collection path. V2 credits only the ETH actually received. Deploying V2 neither reconfigures V1 nor collects old V1 balances.

No trade waits for a conversion. A selected batch can be sold in full or in slices. Only realized ETH is claimable. For each beneficiary the on-chain calculation uses full-precision multiplication and division.

```text
earnedWei = floor(batchUnits[beneficiary] * cumulativeEthReceived / totalBatchUnits)
availableToSettle = earnedWei - previouslySettledWei
```

For example, 1,000 trades might generate 10,000 USDC in platform fees. A referrer credited with 300 USDC of those fees owns 3% of the proceeds. If the first sale yields 2 ETH they can claim 0.06 ETH. If later sales bring the batch total to 4.98 ETH they earn 0.1494 ETH in all, leaving 0.0894 ETH after the first claim. No conversion loops over individual trades or beneficiaries. Each additional claim processes only the specified batch keys.

The denominator never changes after the first sale. Changing shares, rotating the treasury or disabling the signer affects future trades only. The final fractional-wei rounding remainder goes to the treasury recorded at batch creation once the entire batch has sold and every beneficiary has settled. Anyone can settle for a fixed beneficiary, even one whose individual rounding result is zero.

## Operator and route controls

Deploy with a dedicated `CONVERSION_OPERATOR`. The converter follows the vault owner and holds no funds. The operator proposes a sale using `convertBatch(asset, id, amount, least, deadline, paths)` on the vault. It cannot choose a payout wallet. The vault approves only the exact permitted input and verifies the debit, cleared allowance and ETH actually returned by KraktSwap. The conversion route charges no additional KraktSwap platform fee.

- Native ETH needs no conversion. Anyone can call `unwrapBatch(id)` on the configured WETH batch. It requires exact debits and one-for-one ETH receipt. An unwrap is available during a swap pause.
- Deployment registers USDC, USDG, USDT0 and wSPYx as bridges, allows the shared dynamic fee hook `0xe449…10cc` that holds most stock liquidity, and pins the TSLAx, AAPLx, NVDAx, SPCXx, SPYx and QQQx stock wrappers. Check `limits(asset)` for effective capacity before quoting. A zero cap means wait. No per-coin setup is needed for assets that meet automatic price and route checks.
- Fee sales and purchases use one shared ETH rate, `ethRate()` on the converter. It follows the qualified pool rate by at most 42 parts per million per second (about 15% an hour), and by at most 5% in one step after a quiet period. The deployment rate is the starting point. This is a second protection behind the approved pools below. Watch `EthRateSet` and pause the converter if it departs from the market.
- Each priced sale stores the new rate, and so does each buyback step through `syncRate()`, which only the burner can call. When ETH moves further than the allowance, a sale outside the price range returns zero and stores one step. Repeat the call later. Sales resume without an owner reset once the rate is close enough. Funded ETH claims, WETH unwrapping and direct KRAKT burns do not depend on an ETH price.
- `feePriceInfoDetailed` requires a pool price for automatic spending. The converter checks qualification and at least `feePoolDepthUsd` ($100 at first) of estimated depth at 1% price impact. It only reads pools the owner approved with `setFeePools(asset, pools)` on the valuation, up to eight per asset, and takes the middle price of those with at least that depth. With an even number of usable pools the two middle prices must be within `feePoolSpreadBps` of each other (5% at first), otherwise there is no price until they agree. A pool nobody approved never counts, whatever its size. The owner changes both with `setFeePoolRules(minDepthUsd, maxSpreadBps)` on the valuation. If the route and the valuation disagree, a sale can wait for convergence. Owner fallback rates cannot authorize automatic spending. Launch pricing uses its original rules and searches for pools.
- An approved pool pairs the asset with an approved dollar coin or with another asset that has approved pools, at most three pools deep. USDC permanently counts as one dollar. USDG and USDT0 start approved. The owner controls other dollar coins with `setFeeDollar`. Both direct automatic sales and launches paired with a dollar use the registered coin's decimals. Removing a dollar removes that automatic dollar valuation, including on paired launches. A route through a coin still needs separate bridge approval. Use `setLimits` with a zero cap to quarantine an asset even when manual limits are configured. Approve three or more pools on different exchanges where the market has them: one false price among three, or two among five, changes nothing. An asset with a single approved pool follows that pool, so keep only deep ones. Read `feeAssets()` and `feePools(asset)` for the current lists.
- Ink starts with approved pools for ETH (5), kBTC (3), kHYPE (1), wSPYx (2), wQQQx (1), wTSLAx (2), wSPCXx (2), wNVDAx (1) and wAAPLx (1), listed in `Deploy.s.sol`. Stocks are approved by their wrapper. A coin without an approved pool waits unsold until the owner approves one or sets its own limits. Krakt coins need no approval: they use their own locked pool with the ETH price above.
- Read `pendingSale(asset)` on the vault for all unsold units, including partially converted batches. The counter excludes direct KRAKT burns, unrelated transfers and ETH. It counts WETH until unwrapped. Each sale reduces it by the actual debit, including any stock rounding. No trade or beneficiary scan is needed.
- Read `suggestedSale(asset, id)` on the converter for the maximum input for one batch before route checks, and the next eligible timestamp. A zero amount means skip that batch. With a positive amount, a zero timestamp means the first sample is due. The cooldown is shared across all batches of the same asset. Serve older batches too. Requote before submitting and reduce the size if the route cannot handle it.
- The default automatic sale size is the larger of about $20 or 10% of outstanding units, rounded up for the percentage. A $10,000 backlog can therefore support a $1,000 step. A $5 balance can sell in full. The chosen batch balance, live depth and price protections always apply. The formula updates after each sale and new receipt. `limits(asset)` can show baseline capacity even with no fees waiting.
- The owner sets `setSalePace(interval, targetSeconds, baseUsd, depthFractionBps)` on the converter. Defaults are `(30, 300, 20, 2000)`. The share of remaining units is interval divided by targetSeconds. The interval is at least 1 second and the target must be between that interval and 30 days. The target determines the fraction per step. It does not guarantee a completion time. Use a positive whole-dollar baseline and 1 to 10,000 basis points of estimated depth.
- The default depth cap uses 20% of estimated dollar depth at 1% impact, taking the lower of native and outside token depth where both apply. Registered markets also cap each sale at 0.2% of each locked virtual input reserve (the first value of `setSaleStep`), including the KRAKT exit leg where applicable. Other assets use their approved pools, including the registered wrapper rate for stocks. Every automatic sale still needs to pass the separate route impact check, 100 basis points by default.
- The automatic price range starts at 95% to 105% of the estimated price, with a 92% lower bound on registered market exits and 88% for a market exiting through KRAKT. These lower bounds allow for normal market fees. The owner changes all of them with `setPriceRange(maxDeviationBps, marketExtraBps, kraktExtraBps)`, `(500, 300, 700)` at first. The shared ETH/USD rate follows the pools by about 0.25% a minute and at most 5% in one step; `setRatePace(ppmPerSecond, maxStepPpm)`, `(42, 50000)` at first, changes that. The separate impact and reference checks still apply.
- The owner can override automatic sale sizing and pricing with `setLimits(asset, maxIn, interval, maxImpactBps, minPriceX96, maxPriceX96)` on KraktFeeConverter. Use a reviewed maximum per sale in raw input units, at least 1 second between steps and 1 to 1,000 basis points of maximum impact. Set price bounds in wei per raw input unit multiplied by 2^96 using actual decimals. These explicit asset overrides keep their stated ETH bounds through market moves. Leave an asset on automatic pricing to follow ETH/USD. `restoreAutomatic(asset)` removes that override. The operator cannot change these policies.
- A first valid quote only sets a reference. A later quote must fit both the effective range and the price band around the last one. The owner sets both limits with `setSaleGuard(maxImpactBps, maxMoveBps)`: the route impact of one automatic sale (1 to 1,000 basis points, 100 by default) and the coin's price move between two sales (below 10,000 basis points, 500 by default, zero for any move). For automatic sales the converter saves the shared rate used for that quote in `feeReferenceWeiPerUsd(asset)`. It compares the current quote with the previous ETH price and with that price adjusted for the change in ETH/USD, and applies the band around the closer one, so an ETH move alone never counts as a move of the coin. A quote outside the band advances the reference by one step without selling, and sales resume without the owner. With the defaults a 20% drop takes about five steps. The band also slows down a holder of a stolen operator key who quotes a false pool for an outside token. The effective price bounds remain in force. Live limit changes preserve the timestamp and reference.
- The converter compares the full route to a smaller quote for one tenth of the input, rounded down to at least one unit. The minimum includes the effective price floor, the reference floor, the impact-adjusted smaller quote scaled to the order, the full quote less the allowed slippage (2% at first, the second value of `setSaleStep(marketReserveBps, maxSlippageBps)`), and the operator's own positive minimum. The largest floor wins. The deadline must be within ten minutes. These on-chain quotes estimate price impact from the selected pools. They are not an external oracle. Review the absolute price range separately and update it when market conditions change.
- For ordinary assets use one or two paths of up to three hops. A single fee path beginning with two registered wrappers may take a fourth hop. For example, wNVDAx can sell through wSPYx, USDG and USDC into WETH, which the router unwraps to native ETH. Only wSPYx starts enabled as a stock bridge. It is priced as a stock. All four pools must satisfy the route and execution checks. Set the last path share to zero for the remainder. Venues, intermediate tokens and nonzero hooks require approval. Cycles and partial fills revert. A Krakt Hook may only sell a registered coin into its actual quote on a single path through its exact pool. For example, a V2 coin can exit through its KRAKT pair and then the V1 KRAKT/ETH market. A registered market with no supported route or sufficient depth must wait.
- An approved ERC-4626 stock wrapper must report the expected underlying and mint the previewed shares. A one-part-per-billion rounding tolerance applies to reviewed stock movements. A smaller measured debit leaves the excess in the original batch. No excess debit is allowed. Ordinary routes require exact movement. For taxed input, the optional single-hop pair exception requires a pinned reviewed pair and a maximum tax of 5%. Hook delivery to the vault must still pass its own receipt checks.
- Small sales may fail if probing the route rounds to zero. Select sizes that leave a viable last sale. A frozen or illiquid asset can remain unsold indefinitely. Its units cannot be withdrawn as tokens, valued using other balances or reassigned. A failing sale reverts atomically without blocking other batches or previously funded ETH.

## Claims and reconciliation

Read `currentBatch(asset)`, `batches(asset, id)`, `batchUnits(asset, id, account)` and `batchClaimable(asset, id, account)`. For each non-native token, `quoteOwed` reports only the open batch's raw units. For ETH, `nativeOwed` includes native fees and already settled proceeds. To show total claimable ETH, add each distinct unsettled batch entitlement exactly once.

- Call `claimConverted(keys, to, includeNative)` to settle the caller's selected asset and batch ID pairs and withdraw all of their settled conversion ETH. Set the final flag to include ordinary native fee credits. Duplicate keys cannot double-pay. Use multiple transactions for very long lists.
- `settleBatches(keys, beneficiary)` only moves earned proceeds into that beneficiary’s ETH credit. Anyone may forward the current treasury or burner credit with `payTreasury(address(0))` or `payBuyback(address(0))`. Past treasuries retain their own claims.
- `claimQuote(address(0), to)` withdraws the caller's available ETH. The compatibility method `claimQuotes` uses the first zero address, skipping other entries. Direct ERC-20 withdrawals are unavailable. No API signature is needed for a claim. Failed ETH transfers revert the withdrawal.
- Index `AttributionUsed`, `BatchFunded`, `PlatformFeeAllocated`, `ReferralCredited` and `CreatorCredited` at collection. Associate the allocation with its preceding funding event for non-native assets. Index `BatchConverted`, `BatchSettled`, `RoundingCredited` and `QuoteClaimed` separately. A reference update with zero execution creates no ETH. Per-recipient events are components of the allocation.

## Buyback execution

For fees collected in ETH or converted from other assets, the default 30% goes to the `KraktBurner` proxy returned by `buybackWallet()`. The vault owner can immediately return funded ETH to the current treasury with `withdrawBuybackEth(amount)`. This can reduce future buybacks. It cannot debit the vault's reward credits. See [owner controls](OWNER-CONTROLS.md) for upgrade authority and route checks. Settle any converted batches for the burner and call `payBuyback(address(0))` to fund it.

The conversion operator submits `buyAndBurn(amount, minOut, deadline)` to the burner. Each purchase spends exactly the specified ETH on the selected ETH/KRAKT pool (initially V1) and destroys the entire purchase in one transaction. A failed burn, wrong balance change, insufficient output or partial fill reverts the purchase. Check `KraktBurnReserved`, `KraktFeesBurned` and `BoughtAndBurned` separately. Only the last two report completed burns.

Read `nextBuyAt()` for the first eligible timestamp and `suggestedBuy()` for the current maximum size. Submit a fresh positive minimum output and a deadline within two minutes. The operator can request a smaller amount. An amount above the current cap reverts. There is no daily cap.

- The converter's `maxBuyWei()` returns the funded limit. Only ETH already in the burner counts. The default size is the larger of about $20 or 10% of that ETH. The balance and optional ETH cap limit this amount. The burner then applies `largestBuy()`, calculated from permanent KRAKT liquidity, the pool fees and `maxImpactBps()`. If the burner holds $10,000 equivalent and the pool supports $300, the $1,000 target is reduced to $300, and the rest follows with the next buys. The dollar rate only sizes a buy. When no qualified Ink price is available the buyback goes on with the 10% part.
- The owner sets `setBuybackPolicy(maxInWei, baseUsd, backlogBps, minDelay, maxDelay)`. Defaults are the largest positive signed 128-bit input, $20, 1,000 basis points and a steady 30 seconds. Zero ETH cap disables buying. The whole-dollar baseline must be positive and the fraction must be 1 to 10,000 basis points. The minimum delay is at least 1 second. The maximum is at least the minimum and at most 30 days. `setPace` changes only the ETH cap and minimum delay.
- The burner schedules its first buy at deployment. Each purchase starts the next wait and emits `BuyScheduled`. Equal delays give a steady pace. Different ones draw the wait in the inclusive range from public, influenceable block data, which must never secure funds or choose recipients. Deposits, pauses and policy edits preserve the pending timestamp. A late operator can still act. An external operator still submits each transaction.
- The burner buys at any KRAKT price. It keeps no price reference and skips nothing after a jump. The owner caps each purchase with `setMaxImpact` (1 to 2,000 basis points, 200 by default). The limit rounds toward a smaller move and the burner checks the final spot price after settlement. At 200 basis points the price after the purchase can be at most 1.02 times the starting price. Pool fees and liquidity depend on the selected route. The impact check alone cannot guarantee a fair starting price. The operator's `minOut` protects each purchase against changes between quote and execution.

## Emergency routing

- `setPaused(true)` on the converter halts sales and buybacks. The burner also has a separate pause. Use `setLimits` with a zero maximum to quarantine one asset and clear its reference. Rotate the operator with `setOperator`. ETH claims, WETH unwrapping and direct KRAKT burns remain available.

- `setAttributionSigner(address(0))` disables new signed credits and invalidates outstanding signatures. Use a fresh independent key to resume. A compromised signer can misassign future referral and creator shares on orders carrying its signatures. It cannot set amounts or redirect accrued claims.
- `setShares(treasury, referral, creator, buyback)` takes basis points adding to 10,000. Every change invalidates older proofs. The launch values are 5000, 1000, 1000 and 3000.
- `routeAllToTreasury()` routes 100% of future platform fees entering the vault to treasury. Existing claims, KRAKT burn reserves and prior buyback funds keep their destinations.
- `setTreasury` changes the future vault beneficiary. The standalone drop receiver has separate administration. KraktSwap's `setFeeTo` can bypass the vault for outside fees. Zero disables the additional router charge. Restore the vault address to resume allocation. V2 Hook legs still use the vault. Changing the Hook rate affects all V2 markets. The independent KraktSwap setting applies to outside paths. Read `feeBps()` for its effective rate.
