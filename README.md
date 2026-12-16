# Nullpools EVM contracts

One shared, ownerless vault per EVM chain. No owner, no proxy, no pause, no admin keys.

- `src/vault/NullpoolsVault.sol`: holds balances per account id, runs signed withdrawals, swaps and pool operations.
  The account id is the hash of an ML-DSA-44 (FIPS 204) public key blob. Every order is verified on-chain.
- `src/vault/IMLDSAVerifier.sol`: the signature verifier interface (verifier vendored under `third_party/`).
- `src/vault/NullpoolsRouteExecutor.sol`: runs the swap route inside a withdrawal-bound call.
- `src/vault/DepositForwarder.sol`: optional deposit-by-transfer address, one per account and token.
- Pools: constant product, 1% of gross output (50% creator, 20% treasury, 30% LPs), immutable `TREASURY`.

## Deployed contracts

| Contract | Network | Address |
|---|---|---|
| Vault | Every EVM chain, same address (CREATE2) | [`0x5Bb8dfbcEb4e883B9E9C11b515A10fFe122264c9`](https://robinhoodchain.blockscout.com/address/0x5Bb8dfbcEb4e883B9E9C11b515A10fFe122264c9) |
| ML-DSA verifier | Robinhood Chain | [`0xb81140b3d460771a264E9ca7B6d02CE03cC2211C`](https://robinhoodchain.blockscout.com/address/0xb81140b3d460771a264E9ca7B6d02CE03cC2211C) |
| Keccak helper | Robinhood Chain | [`0x90206ebE9f2bf4d8F11A541bf6d451e6D826deF5`](https://robinhoodchain.blockscout.com/address/0x90206ebE9f2bf4d8F11A541bf6d451e6D826deF5) |
| Ledger | Starknet mainnet | [`0x02e783bb4048cc218c921ad426f479ebf3b29c6091e1cc32b00e93f537d688e1`](https://voyager.online/contract/0x02e783bb4048cc218c921ad426f479ebf3b29c6091e1cc32b00e93f537d688e1) |

The vault address is the same on every chain because it is deployed with CREATE2. The vault has code only on chains where it has been activated; today that is Robinhood Chain (chain id 4663). Ledger class hash: [`0x206fca493b2839c63714fc55f458715a117aebaa7714e60a3de87346cf4efd2`](https://voyager.online/class/0x206fca493b2839c63714fc55f458715a117aebaa7714e60a3de87346cf4efd2).

## Build and test

Requirements: Foundry (Solidity 0.8.26, Cancun) and Node.js 20+.

```sh
bash scripts/install-dependencies.sh   # forge-std
forge build
forge test

cd test-js && npm ci && npm test       # vault, security and forwarder tests on an in-process EVM
```

## Deploy

Anyone can deploy the vault on a chain from their own wallet. The addresses are the same on every chain
(CREATE2 through the standard deterministic deployment proxy). See `deploy/` and the app's Chains page.

```sh
cd deploy && npm ci
node deploy.mjs plan --treasury 0xYourTreasury      # no key, no network: prints the addresses
DEPLOYER_PRIVATE_KEY=0x... node deploy.mjs deploy --rpc <url> --treasury 0xYourTreasury        # dry run
DEPLOYER_PRIVATE_KEY=0x... node deploy.mjs deploy --rpc <url> --treasury 0xYourTreasury --yes  # sends 3 transactions
```

The treasury is part of the vault's init code. Use the same treasury and salt on every chain, or the vault address changes.
Run `cd deploy && npm ci && node check-chains.mjs` first to confirm a chain supports the opcodes the verifier needs.

Never commit private keys, populated environment files, keystores or RPC URLs with credentials.
*contract not audited yet, try with small amounts first*
