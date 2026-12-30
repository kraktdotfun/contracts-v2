# Owner controls

All of these owner changes take effect in the successful transaction. There is no queue, timelock or required pause. The buyback clock, voting periods and reward terms still govern their respective activities.

## Who can change what

| Authority | Call and effect |
| --- | --- |
| Factory owner | Call `upgradeFeeImplementation(next, expectedCodeHash)` on an individual fee proxy. Only the converter and burner are upgradeable. |
| Vault owner | Call `withdrawBuybackEth(amount)` on the burner to send a positive amount in wei to the vault's current treasury. Only ETH already in the burner is available. The conversion operator has no withdrawal power. |
| Vault owner | Call `setBuybackRoute(market, source)` on the burner. This preserves the existing purchase clock, which defaults to 30 seconds. |
| Hook and KraktSwap owners | Call `setPlatformFeeBps` on each respective contract. Both default to 1% and each accepts 0 to 100 basis points. The router waives its own fee for recognized Krakt paths. This leaves V1 terms and destinations unchanged. |
| KraktSwap owner | Manage the taxed asset registry with `setFeeTax`. The count has no 64-token cap. Read `feeTaxAssetsPage(offset, limit)` in pages of up to 64 at a single block because removals can reorder the set. |
| Factory owner | Call `setClaimWindow` on each social rewards implementation in use. The window is 1 hour to 365 days for future launches. Existing launch deadlines are preserved. |
| Market registry owner | Set `KraktTakeover.setVotingRules` for future proposals. Coin age is 1–90 days, voting 1–14 days, execution 1–7 days, proposer cooldown 1–30 days and quorum 1,000–10,000 basis points. Existing votes and recorded cooldowns retain their original terms. |
| Market registry owner | Set `setNftRewardDuration` to 1 hour through 365 days. The default is 7 days. A stream uses the new value when funding next starts or renews its payout period. Accrued balances are preserved. |
| NFT marketplace owner | Call `setPaused(true)` to stop new orders and fills. Sellers retain cancellation and recovery rights. Call `setPaused(false)` to resume. See [listing and escrow rules](DEVELOPERS.md). |

## Fee upgrades

`FEE_LEDGER` is a directly deployed KraktFeeVault with fixed code. There is no vault upgrade function. It accounts for platform rewards and each token's pending project fees separately. Changing the platform split affects future allocations. The project fee stays in its original quote and goes to the token's registered rewards module. Each token's project fee cap stays fixed at launch.

Use the proxy addresses `FEE_CONVERTER` and `KRAKT_BURNER` for sales and buybacks. Their corresponding `_IMPLEMENTATION` entries identify the deployment-time logic. Read `feeImplementation()` on each proxy for the current logic. Constructor initialization is one-time. An upgrade preserves the proxy address and storage and accepts no initialization data.

The factory owner can immediately change how the converter plans sales and how the burner spends its ETH. An unsafe implementation can put sale proceeds or buyback funds at risk. Secure this authority accordingly. The onchain dependency binding and code hash catch wiring and bytecode mistakes. They cannot prove the logic is safe.

1. Review the replacement against the last installed storage layout and retain every existing field in order. Include nested types, packing, inherited and namespaced storage, accounting invariants and immutable dependencies. Use the offline release build with `--extra-output storageLayout`. Its verifier checks the prefix in `release/fee-storage.json` and rejects proxy selector collisions. Record any newly appended fields in the next reviewed baseline before another upgrade.
2. Confirm the proxy's `upgradeGovernor()`, current implementation and `requiredBinding()`. Read `feeBinding()` on the proposed logic itself. Review the final runtime including immutable values and use its Keccak-256 hash as `expectedCodeHash`. The release template SHA-256 values serve a different purpose.
3. Sign against the intended proxy. Check its ERC-1967 `Upgraded` event, current logic, owners, balances, pending sales, approvals and purchase timing afterward.

## Buyback liquidity

The original V1 pool remains the default. Choose an initialized native ETH/KRAKT pool on the same v4 PoolManager. Use a compatible registry for a hooked Krakt pool or the zero registry for a hookless fixed-fee pool. Review the source reporting the pool key and permanent in-range liquidity. The burner checks the key, manager, pool state and current depth, and limits purchases by active and reported permanent liquidity. The permanent liquidity report depends on the source being truthful. The burner still enforces minimum output, price impact and atomic burning.

Read `buybackPool()`, `buybackMarket()` and `buybackAdapter()` for the purchase route. The original `v1Market()` and `adapter()` getters remain available to restore that route. Changing purchases does not move KRAKT fee sales or redirect V1 fees.
