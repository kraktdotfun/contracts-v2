# Krakt V2 for developers

Krakt V2 is live on Ink mainnet. Use the [deployment list](../deployments/README.md) to find a contract or the [JSON registry](../deployments/57073.json) to load addresses in your application. Tokens launched on V1 still use their original contracts.

## The parts

| Part | Contract | What it does |
| --- | --- | --- |
| Launch | `core/KraktFactory` | Creates a coin, its pool and its fee module in one transaction |
| Launch types | `core/KraktRegistry` | Which types exist, their fee range, and an on/off switch for each |
| Records | `core/KraktMarket` | One record per market, and the events apps index |
| Trading | `market/KraktHook` | Uniswap v4 hook: charges fees and does one small automatic job per trade |
| Buying | `market/KraktRouter` | Launch, buy and sell, also with an order signed by another wallet |
| Gas-free orders | `market/KraktOrders` | Buys and sells for wallets without ETH, through Permit2 |
| Any coin | `market/KraktSwap` | One trade across every listed exchange, with the platform fee taken once |
| Liquidity | `market/KraktLiquidity` | Holds the launch liquidity forever |
| Platform fees | `fees/KraktFeeVault` | Records ETH credits and batch units on Hook and external swap fees |
| Fee conversions | `fees/KraktFeeConverter` | Enforces asset limits, reference prices, cooldowns and liquidity checks |
| Payouts | `modules/KraktRewards` | Pays creators, social accounts and holders |
| Community takeover | `community/KraktTakeover` | Holders of a simple coin vote in a new manager |
| Fee module of simple coins | `community/KraktCommunityRewards` | `KraktRewards` that a takeover can give a new manager |
| Projects | `project/KraktProjectModule` | The same, plus the three tools below |
| Collections | `nft/KraktDropFactory` | Sells NFTs that have no coin |
| NFT market | `nft/KraktNftMarket` | People sell NFTs to each other, in ETH or any token, make offers and buy several at once |

## Launch types

`LaunchConfig.typeId` picks the type. The creator fee (`projectFeeBps`) can be any step of 0.01%: 30 is 0.3%.

| Type id | Creator fee | `moduleConfig` | Starts |
| --- | --- | --- | --- |
| `KRAKT_TYPE_MEMECOIN` | 0% to 1% | `KraktRewards.Config` | on |
| `KRAKT_TYPE_PROJECT` | 0% to 3% | `KraktProjectModule.ProjectConfig` | on |
| `KRAKT_TYPE_DUAL_NFT` | 0.01% to 3% | `ProjectConfig` with [Dual settings](DUAL.md) | on |
| `KRAKT_TYPE_COIN_NFT` | 0% to 3% | `ProjectConfig` with `nfts` filled in | on |
| `KRAKT_TYPE_404` | 0% to 3% | as above. Has its own fee module and token deployer | on |
| `KRAKT_TYPE_UNIFIED` | 0% to 3% | `KraktRewards.Config` | on |

The id is `keccak256` of the name. `moduleConfig` is empty at a 0% fee, except for a coin with NFTs. Krakt's own fee comes on top, see below.

A deployment without `--nfts` omits the NFT types. With that option every launch type and the independent drop factory are open to everyone. On Krakt's website, Dual is the default for new coin-backed NFT launches. Existing assets retain their original contracts.

| Launch | How |
| --- | --- |
| Dual Activation | Choose Equal (default), Rarity or Commitment at launch. Optional ERC-2981 royalties are fixed at 0–10% for both editions, off by default. Reveal the art and both weights, then choose backed, permanent or a 98% return. See [Dual Activation](DUAL.md). |
| Coin + NFT, Hybrid | `Rules.undoAllowed = true` |
| Krakt 404 | type `404`: wallets also show a sealed card for every full `coinsPerNft` they hold. `keep` turns cards into NFTs |
| Permanent | `Rules.burnCoins = true` |
| Backed, Revenue | any of the above with `toolShares[2]` above zero |
| Stock rewards | Choose an approved tokenized stock as the quote for an enabled NFT mode. The app requires the `NFT_STOCKS` switch as well. NFT rewards are paid in the quote token. |
| Collection | `KraktDropFactory.launch`: fixed price, free, early access list |
| Random packs | the same with `packSize` above 1. **Off** until the owner allows packs |

## Krakt's fee

The V2 Hook and KraktSwap each start at 100 basis points (1%). Each owner can set its rate independently
from 0% to 1% with `setPlatformFeeBps`. The following rules describe the Hook rate on V2 markets.

- A change applies from the next trade, on every coin of this version: launched before it and launched after it.
- **Do not store it.** Read `KraktMarket.tradeInfo(token)` or `market(token)`, or ask `KraktQuoter`. All of them return the rate a
  trade pays now. The hook announces each change once, for all coins, with `PlatformFeeChanged(previous, next)`. The first one comes
  from the deployment.
- The `protocolFeeBps` in the `Launch` and `MarketRegistered` events is the rate at the launch. The one in `KraktRegistry.TokenType`
  has no effect.
- **A trade that is already signed** stays safe: it gives at least the signed minimum or fails. If the fee may change while a trade
  waits, leave some room in the minimum.
- The creator fee does not move with it. Only the coin's manager can change that one, see below.

## The creator fee: up and down

- A launch states two numbers: `projectFeeBps`, the fee it starts with, and `maxProjectFeeBps`, the highest it can ever be. The type's
  fee range applies to both. The limit is final and public: `KraktHook.maxProjectFeeBps(token)`.
- The manager calls `setFee(bps)` on the fee module, on a simple coin and on a Project alike. Any step from 0 to the limit, up or
  down, as often as they like. It applies from the next trade and `KraktMarket` emits `ProjectFeeChanged(token, previous, next)`.
- Fees earned before a change are paid as before. A trade that is already signed gives at least its signed minimum or fails.
- Only a coin whose fee pays wallets or tools has a manager. One that pays only holders or a social account keeps the fee it launched
  with, and so does a coin whose manager gave up management.
- A coin can launch at 0% with a limit above it. It then needs its fee settings (`moduleConfig`) at launch. With a limit of 0 it gets no
  fee module and can never have a fee.

NFT sales without a coin use the same number, also when they are already open. Krakt's part of each payment is fixed when the creator
earns it: at the purchase in a fixed sale, at the delivery of the NFTs in a random sale. A later change does not touch money that waits
for `withdraw`. `KraktDrop.platformFees` is Krakt's part of `earned`. A refund pays no fee.

## Community takeover

Holders of a simple coin can replace its manager. Projects and coins with NFTs have no takeover.
The times and turnout below are defaults. Read the current `KraktTakeover` rules and the terms recorded for each proposal.
See [owner controls](OWNER-CONTROLS.md) for the allowed ranges and how updates affect existing proposals.

1. **Propose**: `KraktTakeover.propose(token, candidate)` locks 1% of the coins holders have (`proposalThreshold`) as a yes vote. Approve
   the coin for the takeover contract first. Possible from 3 days after launch, when holders have at least 35% of the supply between
   them. One account can propose on a coin once in 7 days, and a coin can have 10 open votes.
2. **Vote**: `vote(id, support, amount)` locks coins for or against, for 3 days. One coin is one vote.
3. **Accept**: the candidate calls `accept(id)` before the vote ends. Proposing yourself accepts at once.
4. **Execute**: anyone calls `execute(id)` within 2 days after the end. It needs more yes than no, and votes from at least 35% of the coins
   holders have, counted at the proposal or now, whichever is more.
5. **Withdraw**: `withdraw(ids)` returns the coins when the vote is over. Coins on a won vote wait until it is executed, replaced or expired.

The new manager can change the creator fee up to its limit and choose the wallets that get it. A takeover never moves liquidity,
earned fees or anyone's coins. Coins in a vote earn no holder rewards. A proposal cannot be cancelled, and while one is open the old
manager cannot give up management or hand the fee to holders for good. A coin without a manager has nothing to vote on. The module
address is fixed at launch, so coins launched before this contract existed can never use it.

## Reading factory wiring and NFT listings

Use the SDK's `LaunchFactoryAbi` for V2 `wiring()`. It returns the market, registry, curves and pool manager. Use `LaunchFactoryV1WiringAbi` for the V1 getter when reading all five fields, including the token deployer.

Use `list` for a fixed-price listing with `listingNonce(id)`, including Krakt collections and both Dual editions. The seller approves the market for that ID and then lists it. A transfer, burn or approval change invalidates that listing. Even approving the same market again requires a fresh listing. Check `isOpen` before showing a price as available. The stored listing alone does not establish that it is still valid. Owners of plain ERC-721 tokens can accept offers with individual approval.

For an ERC-721 collection without the listing nonce interface, approve the marketplace for the individual token and explicitly call `listEscrowed`. This transfers the NFT to a separate escrow until sale or cancellation. Never send an NFT directly to escrow. Check `isEscrowed` and the recorded seller. The seller can always call `unlist`, and anyone can call `reclaimExpired` after expiry to return the token to that seller. Both exits and offer cancellation stay open during a marketplace pause. A pause stops listings, offers, purchases and offer acceptance. Existing orders can resume if they remain valid.

## The three project tools

`toolShares` says how much of the payout part of the creator fee each one gets, in basis points. Wallet shares and tool shares
together make 10,000.

| Index | Tool | What it does | Who acts |
| --- | --- | --- | --- |
| 0 | `KraktBuyback` | Buys the coin and burns it | Automatic, inside trades |
| 1 | `KraktAutoLiquidity` | Adds liquidity that can never leave | Automatic, inside trades |
| 2 | `KraktCoinNft` | Pays holders of the market's own NFTs over 7 days | Funded and started automatically inside trades, anyone can trigger a claim |

## What is automatic and what is not

Project modules automatically collect fees, pay wallets and holders, perform project buybacks and burns, add liquidity and fund NFT holder rewards.

Needs a person:

- **Changing where fees go** on a Project: `announceSplit`, wait 48 hours, then `startSplit` within 7 days. See below.
- **Changing the creator fee**: `setFee`, at once, up to the limit set at launch.
- **Pausing launches or a type**: Krakt's owner. Trading and existing coins cannot be paused.
- **Changing an owner**: the new owner has to accept.

## Changing a split, and more to holders

`Split.rewardBps` is the holder part from then on, in basis points of the whole creator fee. The wallet and tool shares divide the
rest and together make 10,000.

- The holder part can stay the same or grow. It can never go down again, so send the current `laneConfig().rewardBps` to leave it.
- Fees earned before the start are paid by the old split.
- `startSplit` emits `MarketConfigured` with the whole new division. A market can therefore have more than one of these events, and
  the last one counts.
- If the coin had no holder rewards, they turn on. Everyone who holds the coin earns from that moment. A holder who has not moved
  coins since then can claim, but joins the automatic payments only after a transfer or after anyone calls `indexHolders` on the
  coin with their address.
- At 10,000 the wallets and tools get nothing more, but the list still needs at least one entry.

## Bring your own contract

A payout wallet can be a contract. That is how a project adds anything Krakt does not have: prizes, a treasury, its own rewards.
Nothing has to be registered.

```solidity
contract GamePrizes {
    address public immutable game;

    constructor(address game_) {
        game = game_;
    }

    // Empty, so the automatic payment always has enough gas.
    receive() external payable {}

    function payWinner(address winner, uint256 amount) external {
        require(msg.sender == game, "not the game");
        (bool sent,) = winner.call{value: amount}("");
        require(sent, "not sent");
    }
}
```

Put its address in `recipients` at launch, or in `Split.wallets` later. Its share arrives inside trades.

- **ETH arrives with very little gas** (2,300), enough for an empty `receive()` or one event. Do the work in a function you call
  later, not on arrival.
- **A contract that needs more gas** is not paid automatically, and `payWallet` fails for it too. Its credit is kept and trades go
  on. Give it a function that calls `claimAll(address(this))` on the fee module, which pays with all the gas you send.
- **On a pair with a token**, the share arrives as a plain transfer of that token, with no call to your contract.
- A contract that can neither receive nor call `claimAll` cannot get its money out. Test it before launch.

This example and one that needs more gas are tested in `test/suite/project/ProjectHolders.t.sol`.

## Where the platform fee goes

The Hook records the platform fee in its quote asset. KraktSwap deposits fees on outside paths in the input or output asset selected by the order. Recognized Krakt paths pay through their own Hook. The V2 vault allocates each fee at settlement.

| Destination | Share of collected fee | At a 1% fee |
| --- | ---: | ---: |
| Treasury | 50% plus unused shares and rounding | 0.50% to 0.70% |
| Referrer | 10% if signed | 0.10% |
| Creator or creator pair | 10% total if signed | 0.10% total |
| KRAKT burn budget | 30% | 0.30% |

Use the reward entrypoints to attach the API proof. Ordinary calls still work. Without proof the default split is 70% treasury and 30% burn budget. Native fee claims are immediate. WETH unwraps one for one. For KRAKT the vault reserves the burn share directly and sells the rest through V1. Other tokens enter ETH conversion batches in full. Only actual ETH proceeds are claimable through `claimConverted`. The conversion operator calls the `KraktBurner` proxy to buy and burn KRAKT with the ETH budget. The factory owner can upgrade the burner logic and the vault owner can withdraw funded ETH to the current treasury. See [owner controls](OWNER-CONTROLS.md). See [fee processing](FEE-CONVERSION.md) for the controls and accounting.

After the separate Ink cutover, V1 trades routed through KraktSwap support the same reward proof, ETH claim and burn allocation. Check `v1RewardsActive()` on the converter first. Original V1 router trades have no V2 proof. Outstanding V1 balances assigned to this vault enter the treasury and burn split via `collectV1(quote)` or a later eligible hop. Original V1 creditors retain their claims. See [V1 collection and attribution](FEE-CONVERSION.md#bringing-v1-revenue-into-the-same-vault).

Project creator fees, project buybacks and holder payouts remain independent. Standalone NFT drops pay their platform fee into the vault with `depositFee`, which divides it like a trade without proof.

See [fee distribution and emergency routing](FEE-CONVERSION.md) for integration details.

## Legacy coins with NFTs

- **Coins behind an NFT are burned or can come back**: exactly one of `burnCoins` and `undoAllowed` is set. Both, or neither, is refused.
- **A type with NFTs always has them.** `COIN_NFT` and `KRAKT_404` need the NFT settings in the module config, also with no creator fee, and
  every other type refuses them.
- **Delivery never needs the pair coin.** If its balance cannot be read, the NFTs are still handed over, and the rewards that arrived
  meanwhile are counted with the next `sync`, once.
- **Rounding.** NFT rewards round down: at most one base unit for each payment, plus one for each payout period. That dust stays in the
  contract. Nobody can take it, and it is never owed to two people.
- **Cards of a Krakt 404 coin** (`Krakt404Cards`) are bound to their wallet, and each says so with `Locked` (ERC-5192). Contracts have none, and
  neither has the box of a locked first buy: its cards appear when the coins are released to the creator.

## Hidden art

Any NFT launch can hide its art until a date. Set `artHash` and `revealAt` in `KraktCollection.Settings`, and let `baseURI` point to a
folder where every file shows the cover. Leave both at zero for open art.

- `artHash` is `keccak256(abi.encode(realBaseURI, salt))`. It is fixed at launch, so only that one address can ever be opened, by the
  creator or anyone else.
- **It fixes the address, not what is behind it.** The art itself is fixed only when the address names its own content: `realBaseURI` has
  to be an `ipfs://<folder CID>/`, and the `image` in every file an `ipfs://<CID>/...` too. A folder on a website, or a picture
  linked from one, can be swapped before and after the date. The contract cannot check this. Art made with Krakt is always built this way.
- To check an opened collection: take `baseURI` from `ArtRevealed` and the salt from the input of the `reveal` call, and compare
  `artHashOf(baseURI, salt)` with the `artHash` of the launch. Then read the files by their CID.
- IPFS shows that content was not changed, not that it is still there. Work out the folder's CID and keep the files before the launch, and pin
  the folder in more than one place from the date on. If nobody keeps it, the NFTs stay but their pictures do not load.
- From `revealAt` on, anyone can call `reveal(realBaseURI, salt)` once. Krakt's server does it by itself on the date.
- Rarity levels are public on chain, so hidden art cannot have them: every NFT earns the same.
- Keep the real folder and the salt private until the date. Whoever loses both can never open the art.

## Random numbers

Coin NFTs and random sales use Pyth Entropy. Ask the contract for the price (`orderFee`), send exactly that
in ETH with the call, and the result arrives a few seconds later in its own transaction. Show the order as waiting until the `Drawn`
or `NftGiven` event.

- **Orders are served in the order they were placed.** A number that arrives early waits for the orders before it, so nobody can
  change a result by choosing who is served first. If several wait and one call cannot carry them all, anyone can call `deliver()`.
- **An NFT that is turned back while orders are open** joins the pool again only after they are done.
- **No answer within a day**: anyone can call `callOff`. The buyer gets everything back except the price of the random number. In a
  random sale the buyer's own call pays at once, and after someone else's call the buyer collects with `claimRefund`. Orders behind it
  that already have their number then draw from a pool without it, so their NFTs can differ from what they would have been.

`KraktCoinNft.undo(id, to)` sends the coins and the collected fees to `to`. If the pair coin cannot be moved, such as a frozen token, `undoWithoutFees(id, to)` still returns the coins and leaves the fees to the other NFTs.

## Signed orders

- **Someone else pays**: sign `launchOrderDigest` or `buyOrderDigest` of `KraktRouter`, and anyone can send `launchAndBuyFor` or `buyFor`.
  The coins go to the signer. `cancelOrders` cancels.
- **The trader pays, without ETH**: sign a Permit2 witness permit with `KraktOrders.orderHash`, and anyone can send `fill`. The sender
  keeps at most the signed `maxRelayFee`.

## Trading any coin

`KraktSwap` trades coins from outside Krakt too, on every exchange its owner listed with `setVenue`.
`allVenues` returns that list as it is now, so an app needs none of its own.

- An `Order` says what is sold, what is bought and the least that must arrive. Zero is ETH; wrapped ETH is changed on the way.
- A `Path` is one way there, through one or more pools. Several paths spread a large trade. A path that sells in a Krakt market goes
  last, and one that buys there goes first.
- `swap` needs an approval. `swapSigned` takes a Permit2 signature for exactly this amount instead.
- Read `KraktSwap.feeBps()` for outside paths. A path through a recognized Krakt market pays the applicable Hook fee there, with no extra KraktSwap charge.
- `KraktSwapQuoter.quote` gives the exact result, and `compare` tries many paths at once. Call both without a transaction.

## Things to know when building on it

- Only the launch transaction can buy in the second a coin launches. Others can buy from the next second. Selling is always open.
- A holder who sells everything is still paid by later trades, if they are owed at least the automatic minimum. Anyone can
  also call `payHolder(account)`. Only the holder receives the money.
- A payout wallet that a later split left out keeps its credit. Anyone can call `payWallet(account)`. Only that wallet receives it.
- A contract that holds a Krakt coin for other people should call `leaveRewards()` on the coin, best before it holds any. Rewards
  then go to the other holders instead of getting stuck. It cannot be taken back.
- Buyback and auto liquidity work in small steps, at most one in a trade and one a second each, sized by Krakt's fee, so nobody can profit
  from trading around a step. The creator fee does not make a step larger, because its manager could switch it between two trades. A big budget therefore takes a while to be used up.
- When a signed launch has no first buy, nobody can buy in the launch second.
- `market(token).projectFeeBps` can go up and down. Read it again, or follow `ProjectFeeChanged`.
- Contracts accept any quote coin. Which ones are offered is decided in the app.

## Release evidence

Read `release/deployment-bytecode.json` for exact creation and runtime template sizes for the production build.
The source-only build has its own fingerprints in `release/bytecode.json`. Reproduce both with
`node release/verify-release.mjs` after installing the pinned dependencies and compiler.
Gas usage depends on the path, asset and state. Compare isolated transactions from the same revision and block.

## Build and test

```
bash script/install-deps.sh
forge build src --sizes
forge test --no-match-path '*fork*'
INK_RPC=<an Ink RPC URL> forge test --match-path '*fork*'
node script/check-abi.mjs --strict
```
