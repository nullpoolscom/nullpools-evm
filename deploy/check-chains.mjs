#!/usr/bin/env node
// Checks every chain in ../chains/chains.json over its public RPC: right chain id, CREATE2 proxy present,
// Cancun opcodes (MCOPY) working. Read-only, needs network, no key.
//   node check-chains.mjs [--only base,linea]
import { readFileSync } from 'node:fs';
import { createPublicClient, http } from 'viem';
import { preflight } from './lib.mjs';

const chains = JSON.parse(readFileSync(new URL('../chains/chains.json', import.meta.url), 'utf8'));
const i = process.argv.indexOf('--only');
const only = i > 0 ? new Set(process.argv[i + 1].split(',')) : null;
let bad = 0;
await Promise.all(chains.filter((c) => !only || only.has(c.id)).map(async (c) => {
  const pub = createPublicClient({ transport: http(c.rpc, { timeout: 15_000, retryCount: 1 }) });
  const r = await preflight(pub, c.chainId);
  if (!r.ok) bad++;
  const mark = (v) => (v ? 'yes' : 'NO ');
  console.log(`${r.ok ? 'OK ' : 'FAIL'} ${c.id.padEnd(11)} id ${String(r.chainId ?? '?').padEnd(11)} proxy ${mark(r.proxy)} mcopy ${mark(r.mcopy)} ${r.error ?? ''}`);
}));
console.log(bad ? `\n${bad} chain(s) failed. A failing chain cannot be activated until that is fixed.` : '\nAll chains passed.');
process.exit(bad ? 1 : 0);
