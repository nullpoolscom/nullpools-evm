# Nullpools EVM contracts

One shared, ownerless vault per EVM chain. No owner, no proxy, no pause, no admin keys.

- `src/vault/NullpoolsVault.sol`: holds balances per account id, runs signed withdrawals, swaps and pool operations.
  The account id is the hash of an ML-DSA-44 (FIPS 204) public key blob. Every order is verified on-chain.
- `src/vault/IMLDSAVerifier.sol`: the signature verifier interface (verifier vendored under `third_party/`).
- `src/vault/NullpoolsRouteExecutor.sol`: runs the swap route inside a withdrawal-bound call.
- `src/vault/DepositForwarder.sol`: optional deposit-by-transfer address, one per account and token.
- Pools: constant product, 1% of gross output (50% creator, 20% treasury, 30% LPs), immutable `TREASURY`.

## Build and test

Requirements: Foundry (Solidity 0.8.26, Cancun) and Node.js 20+.

```sh
bash scripts/install-dependencies.sh
forge build
forge test
node --test test-js/*.test.mjs   # from evm/test-js, after npm ci
```

## Deploy

Anyone can deploy the vault on a chain from their own wallet. The addresses are the same on every chain
(CREATE2 through the standard deterministic deployment proxy). See `deploy/` and the app's Chains page.
Run `node deploy/check-chains.mjs` first to confirm a chain supports the opcodes the verifier needs.

Never commit private keys, populated environment files, keystores or RPC URLs with credentials.
The contracts are unaudited.
