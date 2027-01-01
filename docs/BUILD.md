# Build and verify Krakt V2

[Back to Krakt V2](../README.md) · [Ink deployments](../deployments/README.md)

The original deployment inputs, including the exact deployment script, are in [v2.0.0](https://github.com/kraktdotfun/contracts-v2/tree/v2.0.0). This version has the contracts Krakt uses, with the same source and bytecode. Run the commands below from the repository root. Use the checksums from the same revision as the files you are checking.

## Build

Use Git, Bash, Node.js 22 and Forge 1.7.1 (commit `4072e48705af9d93e3c0f6e29e93b5e9a40caed8`). Dependency installation and the first compiler download require network access.

```sh
bash script/install-deps.sh
forge build src --use 0.8.26 --sizes
node script/check-abi.mjs --strict
node release/verify-release.mjs
```

The verifier builds twice in separate temporary directories. It checks file hashes, compiler settings, interfaces, bytecode, contract sizes and the storage layout of the fee converter and burner.

| Reference | What it covers |
| --- | --- |
| [Source build](../release/bytecode.json) | Contracts compiled with dynamic test linking enabled |
| [Deployment build](../release/deployment-bytecode.json) | Contracts and deployment scripts compiled with dynamic test linking disabled |
| [Storage layouts](../release/fee-storage.json) | Fee converter and burner |
| [File checksums](../release/SHA256SUMS.txt) | Repository files and pinned dependencies |

## Explorer verification

Use the deployment build and the original constructor arguments. The [deployment script](../script/Deploy.s.sol) shows how the contracts connect.

Both builds use Solidity `0.8.26+commit.8a97fa7a`, Cancun, via IR, 200 optimizer runs and IPFS metadata in the CBOR trailer. Preserve the source paths and LF line endings. Changing even a comment can change the metadata and the resulting CREATE2 address.

Compiler templates contain placeholders for immutable values. To compare the deployed code directly, use the runtime hashes and snapshot block in the [Ink registry](../deployments/57073.json).

## Tests

Run the local tests after compilation.

```sh
node --test script/check-plan.test.mjs
forge test --no-match-path '*fork*'
```

Fork tests need an Ink archive endpoint. Set `INK_ARCHIVE_URL` in your local environment.

```sh
INK_RPC="$INK_ARCHIVE_URL" INK_BLOCK=64792984 forge test --match-path '*fork*'
```

## Swap simulation

Use [SwapSimulator](../offchain/SwapSimulator.sol) only with `eth_call` and state overrides. **Never deploy it or send it funds.** Its callbacks trust caller-supplied addresses.

The [simulator runtime](../abi/runtime/SwapSimulator.txt) uses the same compiler, optimizer, IR and EVM settings with `metadata.bytecodeHash = "none"` and `metadata.appendCBOR = false`. It has a separate ABI and is excluded from both onchain builds.

Third-party dependencies retain their upstream licenses.
