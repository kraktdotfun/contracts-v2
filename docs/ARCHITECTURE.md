# Protocol architecture

## Launch and trading

[KraktFactory](../src/core/KraktFactory.sol) uses the launch type registered in [KraktRegistry](../src/core/KraktRegistry.sol) to select a token deployer, project module and fee constraints. [KraktMarket](../src/core/KraktMarket.sol) records the resulting market. The configured launch types are public after setup.

[KraktHook](../src/market/KraktHook.sol) applies the current V2 platform rate on the market quote. [KraktSwap](../src/market/KraktSwap.sol) has an independent outside rate. Both start at 100 basis points and accept values from 0 to 100. Recognized Krakt paths use their Hook fee and skip the extra router charge.

## Default fee paths

~~~mermaid
flowchart TD
    V2[V2 market] --> H[KraktHook]
    H -->|Project fee| P[Project balance in original quote]
    P --> M[Registered rewards module]
    H -->|Platform fee| V[KraktFeeVault]
    E[External swap] --> S[KraktSwap]
    S -->|Outside fee| V
    L[V1 ledger] -. Separate V1 activation required .-> V
    V -->|Native or unwrapped WETH| A[ETH accounting]
    V -->|Direct KRAKT burn share| D[Burn KRAKT]
    V -->|Other assets and remaining KRAKT| C[Conversion batches]
    C -->|Actual ETH proceeds| A
    A --> T[Treasury credits]
    A --> R[Signed referrer and creator credits]
    A --> B[Funded burner]
    B -->|Operator purchase| D
    B -->|Vault owner withdrawal| W[Current treasury]
~~~

At the default split, 50% of the collected platform fee goes to treasury, 10% to a referrer, 10% to eligible creators and 30% to the burn budget.
An unused attribution share goes to treasury. Attribution requires a valid trade-specific proof. Conversion units represent a claim on realized ETH proceeds. Illiquid assets can remain unsold. See [accounting and routing](FEE-CONVERSION.md).

## Custody and authority

- [KraktFeeVault](../src/fees/KraktFeeVault.sol) has fixed code. It accounts separately for platform allocations and each market's project fees.
- [KraktFeeConverter](../src/fees/KraktFeeConverter.sol) and [KraktBurner](../src/fees/KraktBurner.sol) run behind distinct [fee proxies](../src/fees/KraktFeeProxy.sol). The factory owner can replace either implementation immediately.
- The vault owner can change future shares and send funded burner ETH to the current treasury. Review [owner controls](OWNER-CONTROLS.md) before relying on policy defaults.
- The Ink deployment reads existing V1 contracts. V1 routing remains under V1 control. Check `v1RewardsActive()` before advertising V1 attribution through KraktSwap.

## NFT custody

[KraktNftMarket](../src/nft/KraktNftMarket.sol) supports nonce-based listings and explicit escrow for collections without a listing nonce. Track the seller separately from the escrow contract. Pausing the market leaves cancellations and recovery available.
[Dual](DUAL.md) has separate accounting for reserved coins, outstanding previews, backed editions and permanent editions.

## Deployment review

Read [Deploy.s.sol](../script/Deploy.s.sol) together with the [offline plan checker](../script/check-dual-plan.mjs).
Review dependency addresses, owner roles, initialization arguments, the hook permission bits and opening transactions. Reconcile each deployed address and ownership transfer independently. A successful local build establishes reproducibility only.
