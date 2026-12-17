#!/usr/bin/env node
// Finds a salt label whose vault address ends with a chosen hex suffix (default 00000).
//   node mine.mjs --treasury 0x… [--suffix 00000] [--prefix nullpools.vault.v2] [--max 200000000]
// Needs no key and no network. Run it LAST: the result is only valid for this exact source, compiler
// settings, treasury and helper/verifier code. Any change to those changes every address.
// Then check it with:  node deploy.mjs plan --treasury 0x… --salt "<printed label>"
import { keccak_256 } from '@noble/hashes/sha3';
import { bytesToHex, concatHex, encodeAbiParameters, hexToBytes, toHex } from 'viem';
import { buildArtifacts, CREATE2_PROXY, plan, saltFor } from './lib.mjs';

const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(`--${n}`); return i >= 0 ? args[i + 1] : d; };
const treasury = opt('treasury');
const suffix = (opt('suffix', '00000') ?? '').toLowerCase().replace(/^0x/, '');
const prefix = opt('prefix', 'nullpools.vault.v2');
const max = Number(opt('max', '200000000'));
if (!/^[0-9a-f]{1,10}$/.test(suffix)) throw new Error('--suffix must be 1 to 10 hex digits.');
if (!treasury || !/^0x[0-9a-fA-F]{40}$/.test(treasury)) throw new Error('--treasury 0x… is required.');

console.log('Compiling (this takes a minute)…');
const art = buildArtifacts();
const proxy = hexToBytes(CREATE2_PROXY);
const enc = new TextEncoder();
const hash = (b) => keccak_256(b);

// Only the salt changes between tries. The helper and verifier init code hashes depend on the salt only through
// the helper address, so the vault init code is the one thing re-hashed; its long constant prefix is absorbed once.
const helperHash = hash(hexToBytes(art.helperInit));
const verifierState = keccak_256.create().update(hexToBytes(art.verifier.bytecode));
const vaultState = keccak_256.create().update(hexToBytes(art.vault.bytecode));
const treasuryWord = hexToBytes(encodeAbiParameters([{ type: 'address' }], [treasury]));
const create2 = (salt, initHash) => {
  const m = new Uint8Array(85);
  m[0] = 0xff; m.set(proxy, 1); m.set(salt, 21); m.set(initHash, 53);
  return hash(m).slice(12);
};
const word = (addr20) => { const w = new Uint8Array(32); w.set(addr20, 12); return w; };

const started = Date.now();
for (let n = 0; n < max; n++) {
  const label = `${prefix}.${n}`;
  const salt = hash(enc.encode(label));
  const helper = create2(salt, helperHash);
  const verifier = create2(salt, verifierState.clone().update(word(helper)).digest());
  const vaultHash = vaultState.clone().update(word(verifier)).update(treasuryWord).digest();
  const vault = bytesToHex(create2(salt, vaultHash));
  if (vault.endsWith(suffix)) {
    console.log(`found after ${n + 1} tries in ${((Date.now() - started) / 1000).toFixed(1)}s\nlabel: ${label}`);
    // Cross-check with the same code the deployment uses, so a mining bug can never ship a wrong address.
    const p = plan(art, label, CREATE2_PROXY, treasury);
    const real = p.steps[2].address.toLowerCase();
    if (real !== vault) throw new Error(`mismatch: mined ${vault}, plan says ${real}`);
    console.log(`salt:  ${saltFor(label)}\nvault: ${p.steps[2].address}`);
    process.exit(0);
  }
  if (n % 500000 === 499999) console.log(`${n + 1} tries…`);
}
console.error('Not found within --max tries. Raise --max or change --prefix.');
process.exit(1);
