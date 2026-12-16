#!/usr/bin/env node
// Usage:
//   node deploy.mjs plan --treasury 0x… [--salt <label>]
//       Prints the addresses the stack will have on every chain. Needs no key and no network.
//   node deploy.mjs export --treasury 0x… --out ../../web/apps/web/public/activation.json [--salt <label>]
//       Writes the file that lets anyone deploy on a chain from the web app with their own wallet.
//   DEPLOYER_PRIVATE_KEY=0x… node deploy.mjs deploy --rpc <url> --treasury 0x… [--salt <label>] [--yes]
//       The treasury address receives 20% of pool swap fees. It is part of the vault's init code,
//       so it must be identical on every chain and can never be changed.
//       Deploys keccak helper, ML-DSA verifier and vault through the CREATE2 proxy.
//
// The private key is read only from the environment and is never printed or written.
// Use the SAME salt on every chain. Run `plan` first; the vault address must match everywhere.
import { createPublicClient, createWalletClient, http } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { writeFileSync } from 'node:fs';
import { buildArtifacts, plan, execute, activationFile, DEFAULT_SALT_LABEL } from './lib.mjs';

const args = process.argv.slice(2);
const cmd = args[0];
const opt = (name) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 ? args[i + 1] : undefined;
};
const label = opt('salt') ?? DEFAULT_SALT_LABEL;

if (cmd !== 'plan' && cmd !== 'deploy' && cmd !== 'export') {
  console.error('usage: deploy.mjs plan|deploy|export --treasury 0x… [--rpc url] [--salt label] [--yes]');
  process.exit(2);
}

console.log('Compiling (this takes a minute)…');
const treasury = opt('treasury');
const p = plan(buildArtifacts(), label, undefined, treasury);
console.log(`salt label: ${label}\nsalt: ${p.salt}\nproxy: ${p.proxy}\ntreasury: ${treasury}`);
for (const s of p.steps) console.log(`${s.name.padEnd(13)} ${s.address}`);

if (cmd === 'export') {
  const out = opt('out');
  if (!out) throw new Error('--out <path> is required');
  writeFileSync(out, JSON.stringify(activationFile(p)));
  console.log(`\nWrote ${out}. Set VITE_VAULT_ADDRESS=${p.steps[2].address} in the web app so it matches.`);
}
if (cmd === 'plan' || cmd === 'export') process.exit(0);

const rpc = opt('rpc');
const key = process.env.DEPLOYER_PRIVATE_KEY;
if (!rpc) throw new Error('--rpc is required');
if (!key || !/^0x[0-9a-fA-F]{64}$/.test(key)) throw new Error('Set DEPLOYER_PRIVATE_KEY (0x…64 hex) in the environment.');

const account = privateKeyToAccount(key);
const pub = createPublicClient({ transport: http(rpc) });
const chainId = await pub.getChainId();
const balance = await pub.getBalance({ address: account.address });
console.log(`chain id: ${chainId}\ndeployer: ${account.address}\nbalance: ${balance} wei`);
if (!args.includes('--yes')) {
  console.log('\nDry run only. Re-run with --yes to send the three deployment transactions.');
  console.log('This deployment is final: the vault has no owner and cannot be upgraded.');
  process.exit(0);
}
const wallet = createWalletClient({ account, transport: http(rpc) });
const out = await execute(pub, wallet, p, (m) => console.log(m));
console.log('\nDone.', out);
