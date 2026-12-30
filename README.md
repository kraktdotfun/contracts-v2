# Krakt V2 contracts

Solidity contracts for token launches, Uniswap v4 markets, swaps, fee settlement and NFT issuance.

[Ink mainnet deployments](deployments/README.md) · [Address registry](deployments/57073.json) · [Security policy](SECURITY.md)

This release covers 46 Krakt contract addresses on Ink (chain ID 57073), including NFT, Dual and 404 contracts. The code has not undergone an independent security audit.

## Start here

| Review goal | Reference |
| --- | --- |
| Follow launches, swaps and custody | [Architecture](docs/ARCHITECTURE.md) |
| Trace fees, conversion batches and withdrawals | [Fee accounting](docs/FEE-CONVERSION.md) |
| Identify administrative powers and upgrade boundaries | [Owner controls](docs/OWNER-CONTROLS.md) |
| Integrate market, order and NFT interfaces | [Developer guide](docs/DEVELOPERS.md) and [ABIs](abi/) |
| Review Dual issuance, burn and redemption | [Dual lifecycle](docs/DUAL.md) |
| Reconstruct deployment order and constructor wiring | [Foundry script](script/Deploy.s.sol) |
| Report an issue privately | [Security policy](SECURITY.md) |

## Reproduce the release

Use Git, Bash, Node.js 22 and Forge 1.7.1 at commit `4072e48705af9d93e3c0f6e29e93b5e9a40caed8`.
The compiler is Solidity `0.8.26+commit.8a97fa7a`. Keep LF line endings and the original source paths.

~~~sh
bash script/install-deps.sh
forge build src --use 0.8.26 --sizes
node script/check-abi.mjs --strict
node release/verify-release.mjs
~~~

Dependency installation and the first compiler download require network access. The verifier runs offline in two fresh directories.
It checks input hashes, compiler settings, ABI exports, creation and runtime templates, bytecode sizes and the storage prefixes of both upgradeable fee components.

| Evidence | Compilation |
| --- | --- |
| [Source fingerprints](release/bytecode.json) | `src` with dynamic test linking enabled |
| [Production fingerprints](release/deployment-bytecode.json) | `src` and `script` with dynamic test linking disabled |
| [Storage baseline](release/fee-storage.json) | Converter and burner layouts |
| [File checksums](release/SHA256SUMS.txt) | Public files and the pinned dependency inputs |
| [Provenance](release/SOURCE.sha256) | SHA-256 of the source monorepo release manifest |

Both builds use Cancun, via IR, optimization with 200 runs and IPFS metadata in the CBOR trailer.
For explorer verification, use the production build, exact constructor arguments and the original source paths.
Template hashes cover unpatched artifacts. Account for immutables when comparing deployed code.
Even edits to comments change metadata and can change CREATE2 addresses. Regenerate the hook salt and review the resulting address for each deployment.

## Offchain simulation

[SwapSimulator](offchain/SwapSimulator.sol) is intended only for `eth_call` with state overrides.
Never deploy it or send funds to it. Its callbacks trust caller-supplied addresses.
The saved [runtime](abi/runtime/SwapSimulator.txt) uses the same compiler, optimizer, IR and EVM settings with
`metadata.bytecodeHash = "none"` and `metadata.appendCBOR = false`. This helper has a separate ABI and is excluded from both onchain template sets.

## Deployment and verification

Krakt operates the deployment from a frozen release of the monorepo. This repository provides the exact Solidity sources, deployment script and build evidence for verification. Operator configuration and signing infrastructure stay private. The NFT-inclusive profile opens all configured launch types during setup.

Run the local suites separately from compilation. Fork cases need an Ink archive endpoint.

~~~sh
node --test script/check-dual-plan.test.mjs
forge test --no-match-path '*fork*'
INK_RPC="$INK_ARCHIVE_URL" INK_BLOCK=64792984 forge test --match-path '*fork*'
~~~

Krakt-authored sources use the [MIT license](LICENSE). Third-party dependencies retain their upstream licenses.
