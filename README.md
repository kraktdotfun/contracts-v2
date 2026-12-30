# Krakt V2

Krakt is a token launchpad and exchange on [Ink](https://inkonchain.com). The V2 contracts support token launches, trading through Uniswap v4 and NFT collections.

**[View all 46 deployed contracts](deployments/README.md)** · [Addresses in JSON](deployments/57073.json) · [Browse the source](src/)

## How Krakt works

- **Launch a token.** Creators choose a launch type and set the rules for their token, including any creator fees and holder rewards.
- **Trade tokens.** KraktSwap supports tokens launched on Krakt and tokens from other markets.
- **Earn rewards.** Eligible creators and referrers can claim their share of platform fees in ETH. A separate share funds KRAKT buybacks and burns.

[How fees are split](docs/FEE-CONVERSION.md) · [What the owner can change](docs/OWNER-CONTROLS.md)

## For developers

Start with the [integration guide](docs/DEVELOPERS.md) and [contract interfaces](abi/). The [architecture guide](docs/ARCHITECTURE.md) shows how trades and fees move between contracts.

V2 is deployed on Ink mainnet (chain ID `57073`). Tokens launched on [Krakt V1](https://github.com/kraktdotfun/contracts) still use their original contracts.

## Security

Krakt V2 has not undergone an independent security audit. Please [report vulnerabilities privately](SECURITY.md).

[Build and verify the contracts](docs/BUILD.md) · [MIT license](LICENSE)
