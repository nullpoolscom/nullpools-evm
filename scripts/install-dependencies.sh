#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ ! -d lib/forge-std ]]; then
  forge install --no-git foundry-rs/forge-std@rev=f3dae6e6ee381f25eb6a246f7da9b85c91a68219
fi

if [[ ! -d lib/v4-core ]]; then
  forge install --no-git Uniswap/v4-core@rev=e50237c43811bd9b526eff40f26772152a42daba
fi

if [[ ! -d lib/poseidon-solidity ]]; then
  forge install --no-git chancinald/poseidon-solidity@rev=8205c97ec4a35a9adb854b70b2c9ba92668d1304
fi
