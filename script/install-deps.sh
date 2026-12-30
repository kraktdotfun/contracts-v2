#!/usr/bin/env bash
# Fetch missing Solidity dependencies at the release revisions into lib/.
set -euo pipefail
cd "$(dirname "$0")/.."

fetch() {
    local url="$1" ref="$2" dir="lib/$3"
    if [ -d "$dir" ]; then return; fi
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
    git -C "$dir" fetch -q --depth 1 origin "$ref"
    git -C "$dir" checkout -q FETCH_HEAD
    rm -rf "$dir/.git"
}

fetch https://github.com/foundry-rs/forge-std.git v1.9.7 forge-std
fetch https://github.com/OpenZeppelin/openzeppelin-contracts.git v5.7.0 openzeppelin-contracts
fetch https://github.com/OpenZeppelin/openzeppelin-contracts-upgradeable.git v5.7.0 openzeppelin-contracts-upgradeable
fetch https://github.com/Uniswap/v4-core.git bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6 v4-core
fetch https://github.com/Uniswap/v4-periphery.git c6e4754dab11bd38c6f08ac51c3c868569e93d64 v4-periphery
fetch https://github.com/OpenZeppelin/uniswap-hooks.git v1.2.1 uniswap-hooks
fetch https://github.com/transmissions11/solmate.git 89365b880c4f3c786bdd453d4b8e8fe410344a69 solmate

# Resolve v4-core imports against the same pinned solmate and forge-std trees as the project.
rm -rf lib/v4-core/lib
printf 'solmate/=lib/solmate/\nforge-std/=lib/forge-std/src/\n' > lib/v4-core/remappings.txt
