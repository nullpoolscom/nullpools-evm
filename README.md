# Nullpools EVM Contracts

Solidity contracts for permissionless market creation, programmable pool execution, liquidity accounting, route execution, and cross-chain custody boundaries.

## What is included

- Foundry contracts and local test suites.
- Robinhood Chain deployment and configuration scripts.
- Pool fee accounting: 1% of gross swap output, allocated as 0.5% to the pool creator, 0.3% to eligible liquidity providers, and 0.2% to protocol treasury.
- Interfaces for authenticated LayerZero V2 messaging and supported external route execution.

## EVM network connectivity

The Nullpools EVM network lineup includes Robinhood Chain, Ethereum, Base, and BNB Chain. Shared protocol contracts support a consistent market, liquidity, and routing model across EVM integrations.

## Build and test

Requirements: Foundry with Solidity 0.8.26 and Node.js 20 or newer.

```sh
bash scripts/install-dependencies.sh
forge build
forge test
```

Tests exercise local contract behavior. They do not establish production deployment, external provider compatibility, configured peers, or end-to-end settlement.

## Deployment safety

Deployment scripts target Robinhood Chain. They require operator-supplied addresses and signing configuration. Never commit private keys, populated environment files, keystores, deployment manifests, or RPC URLs containing credentials. A successful local build is not approval to broadcast transactions.

See [`MAINNET_CONFIGURATION.md`](./MAINNET_CONFIGURATION.md) for the configuration model and verification gates.
