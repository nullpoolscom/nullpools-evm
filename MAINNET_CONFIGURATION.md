# Robinhood Chain Configuration

This document describes the configuration inputs used by the Nullpools EVM deployment scripts. The network lineup includes Robinhood Chain, Ethereum, Base, and BNB Chain.

## Configuration inputs

Use a secure secret manager or a protected local environment for credentials. Keep populated environment files, keystores, private keys, and credential-bearing RPC URLs out of source control.

| Variable | Purpose |
|---|---|
| `ROBINHOOD_RPC_URL` | Public HTTPS JSON-RPC endpoint for Robinhood Chain (`https://rpc.mainnet.chain.robinhood.com`) |
| `ROBINHOOD_DEPLOYER_PRIVATE_KEY` | Optional deployment signer; alternatively use a Foundry keystore |
| `ETH_KEYSTORE_ACCOUNT`, `ETH_KEYSTORE`, `ETH_PASSWORD` | Optional Foundry keystore selection |
| `NULLPOOLS_ADMIN` | Must match the selected deployment signer |
| `NULLPOOLS_TREASURY` | Treasury recipient; defaults are determined by the deployment script |
| `NULLPOOLS_KYBER_ROUTER`, `NULLPOOLS_KYBER_SPENDER` | Optional external route configuration |
| `NULLPOOLS_MATCHA_ROUTER`, `NULLPOOLS_MATCHA_SPENDER` | Optional external route configuration |
| `NULLPOOLS_STARKNET_OAPP_PEER` | Starknet peer used by the EVM vault configuration |
| `NULLPOOLS_EVM_DVN`, `NULLPOOLS_EVM_EXECUTOR` | LayerZero security and execution configuration |

Starknet-side configuration is maintained by the Starknet repository. Resolve every address, peer, and policy from verified deployments and provider documentation; do not infer or reuse values from an example.

## Deployment gates

Before broadcasting:

- Verify chain ID 4663 and the configured RPC endpoint.
- Verify the external Uniswap v4 contracts and all configured route targets.
- Review the signer, admin, treasury, pool fee, and message-security settings.
- Run local build and tests, then simulate deployment against the intended fork.
- Confirm that deployed Nullpools contracts, Starknet peers, and the complete settlement flow have been independently checked.

Local tests and a successful preflight do not replace operator review. Broadcasting requires explicit operator approval.
