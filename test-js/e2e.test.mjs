// End-to-end: real ML-DSA-44 signatures (noble) verified on-chain by the vendored Fireblocks
// verifier through the vault. Slow (compiles the verifier); run with `npm run test:e2e`.
import assert from 'node:assert/strict';
import { test, before } from 'node:test';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import solc26 from 'solc';
import solc30 from 'solc830';
import { createRequire } from 'node:module';
const hre = createRequire(import.meta.url)('hardhat');
import { createWalletClient, createPublicClient, custom, keccak256, toHex, hexToBytes, parseEther } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { ml_dsa44 } from '@noble/post-quantum/ml-dsa.js';

const here = dirname(fileURLToPath(import.meta.url));
const src = (p) => readFileSync(join(here, '..', 'src', p), 'utf8');
const fb = join(here, '..', 'third_party', 'fireblocks-ml-dsa-verifier');
const ZERO = '0x0000000000000000000000000000000000000000';

function compile(solc, sources, settings = {}) {
  const out = JSON.parse(solc.compile(JSON.stringify({
    language: 'Solidity', sources,
    settings: { viaIR: true, optimizer: { enabled: true, runs: 200 }, evmVersion: 'cancun', outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } }, ...settings },
  })));
  const errs = (out.errors ?? []).filter((e) => e.severity === 'error');
  if (errs.length) throw new Error(errs.map((e) => e.formattedMessage).join('\n'));
  return out.contracts;
}

const KEYS = [1, 2, 3].map((i) => `0x${i.toString(16).padStart(64, '0')}`);
const LOCAL = KEYS.map((k) => privateKeyToAccount(k));
const provider = hre.network.provider;
const transport = custom({ request: ({ method, params }) => provider.request({ method, params }) });
const pub = createPublicClient({ transport });
const wallet = (a) => createWalletClient({ account: a, transport });

let vault, verifier, mockToken, keyBlob, account, secretKey;
const deployer = LOCAL[0], user = LOCAL[1], relayer = LOCAL[2];

async function deploy(w, abi, bytecode, args = []) {
  const hash = await w.deployContract({ abi, bytecode, args, chain: null, gas: 30_000_000n });
  return (await pub.waitForTransactionReceipt({ hash })).contractAddress;
}
const call = async (w, address, abi, fn, args = [], value) => {
  const hash = await w.writeContract({ address, abi, functionName: fn, args, value, chain: null, gas: 30_000_000n });
  return pub.waitForTransactionReceipt({ hash });
};
const rd = (address, abi, fn, args = []) => pub.readContract({ address, abi, functionName: fn, args });

before(async () => {
  // 1. verifier (solc 0.8.30) + keccak helper (raw runtime code)
  const files = ['Decode.sol', 'FastKeccak170.sol', 'IMLDSAVerifier.sol', 'InvNtt.sol', 'MLDSA44Verifier.sol', 'Ntt.sol'];
  const fbSources = Object.fromEntries(files.map((f) => [`src/${f}`, { content: readFileSync(join(fb, 'src', f), 'utf8') }]));
  const fbc = compile(solc30, fbSources, { optimizer: { enabled: true, runs: 10000 } });
  const V = fbc['src/MLDSA44Verifier.sol'].MLDSA44Verifier;

  const dw = wallet(deployer);
  const helperRuntime = readFileSync(join(fb, 'helpers', 'f1600_170.hex'), 'utf8').replace(/\s+/g, '');
  const len = helperRuntime.length / 2;
  const initCode = `0x61${len.toString(16).padStart(4, '0')}80600c6000396000f3${helperRuntime}`;
  const helper = await deploy(dw, [], initCode);
  verifier = await deploy(dw, V.abi, `0x${V.evm.bytecode.object}`, [helper]);

  // 2. vault (solc 0.8.26)
  const vc = compile(solc26, {
    'vault/IMLDSAVerifier.sol': { content: src('vault/IMLDSAVerifier.sol') },
    'vault/NullpoolsRouteExecutor.sol': { content: src('vault/NullpoolsRouteExecutor.sol') },
    'vault/NullpoolsVault.sol': { content: src('vault/NullpoolsVault.sol') },
  });
  const VV = vc['vault/NullpoolsVault.sol'].NullpoolsVault;
  vault = { abi: VV.abi, address: await deploy(dw, VV.abi, `0x${VV.evm.bytecode.object}`, [verifier]) };

  // 3. a real key: noble keygen -> prepare.py -> blob; account = keccak256(blob)
  const kp = ml_dsa44.keygen(new Uint8Array(32).fill(9));
  secretKey = kp.secretKey;
  const prep = spawnSync('python3', ['-I', join(fb, 'prepare', 'prepare.py')], { input: toHex(kp.publicKey).slice(2), encoding: 'utf8' });
  assert.equal(prep.status, 0, prep.stderr);
  keyBlob = `0x${prep.stdout.trim()}`;
  assert.equal(hexToBytes(keyBlob).length, 20545);
  account = keccak256(keyBlob);

  // 4. mint nothing: use native ETH for simplicity
  await call(wallet(user), vault.address, vault.abi, 'deposit', [account, ZERO, parseEther('5')], parseEther('5'));
});

const mkOrder = (nonce, amount = parseEther('1'), fee = parseEther('0.005')) => ({
  account, token: ZERO, amount, to: LOCAL[1].address, relayerFee: fee, relayer: ZERO, nonce: BigInt(nonce),
  deadline: BigInt(Math.floor(Date.now() / 1000) + 3600),
});
const sign = async (order) => {
  const digest = await rd(vault.address, vault.abi, 'withdrawDigest', [order]);
  return toHex(ml_dsa44.sign(hexToBytes(digest), secretKey));
};

test('real ML-DSA-44 withdraw: registers the key and verifies on-chain', async () => {
  const order = mkOrder(1);
  const sig = await sign(order);
  const r = await call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, keyBlob, sig]);
  assert.equal(r.status, 'success');
  console.log('# gas, first action incl. key registration:', r.gasUsed.toString());
  assert.notEqual(await rd(vault.address, vault.abi, 'keyOf', [account]), ZERO);
  assert.equal(await rd(vault.address, vault.abi, 'balanceOf', [account, ZERO]), parseEther('5') - parseEther('1.005'));
});

test('second action reuses the stored key; report verification gas', async () => {
  const order = mkOrder(2);
  const sig = await sign(order);
  const r = await call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, '0x', sig]);
  assert.equal(r.status, 'success');
  console.log('# gas, later action (verify + withdraw):', r.gasUsed.toString());
});

test('a tampered signature is rejected', async () => {
  const order = mkOrder(3);
  const sig = hexToBytes(await sign(order));
  sig[100] ^= 1;
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, '0x', toHex(sig)]));
});

test('a signature for different terms is rejected', async () => {
  const signed = mkOrder(4, parseEther('0.1'));
  const sig = await sign(signed);
  const tampered = { ...signed, amount: parseEther('2') };
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [tampered, '0x', sig]));
});

test('a relayer cannot redirect a withdrawal to another address', async () => {
  const signed = mkOrder(6, parseEther('0.1'));
  const sig = await sign(signed);
  const attacker = '0x00000000000000000000000000000000000000a7';
  const redirected = { ...signed, to: attacker };
  const before = await pub.getBalance({ address: attacker });
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [redirected, '0x', sig]));
  assert.equal(await pub.getBalance({ address: attacker }), before);
  // Neither can it raise the fee it earns beyond what the sender signed.
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [{ ...signed, relayerFee: signed.relayerFee + 1n }, '0x', sig]));
});

test('a different key cannot sign for this account', async () => {
  const other = ml_dsa44.keygen(new Uint8Array(32).fill(5));
  const order = mkOrder(5);
  const digest = await rd(vault.address, vault.abi, 'withdrawDigest', [order]);
  const sig = toHex(ml_dsa44.sign(hexToBytes(digest), other.secretKey));
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, '0x', sig]));
});

test('replay of a valid signed order is rejected', async () => {
  const order = mkOrder(6, parseEther('0.1'), 0n);
  const sig = await sign(order);
  await call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, '0x', sig]);
  await assert.rejects(call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, '0x', sig]));
});

// ---- cross-check with the web library (monorepo only) ----
import { existsSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const webLib = join(here, '..', '..', 'web', 'apps', 'web', 'src', 'lib', 'mldsa', 'orders.ts');
const hasWeb = existsSync(webLib);

test('web library digests equal the contract digests', { skip: !hasWeb }, async () => {
  const lib = await import(pathToFileURL(webLib).href);
  const chainId = BigInt(await pub.getChainId());
  const w = { account, token: ZERO, amount: 7n, to: LOCAL[1].address, relayerFee: 1n, relayer: LOCAL[2].address, nonce: 99n, deadline: 123456789n };
  assert.equal(lib.withdrawDigest(chainId, vault.address, w), await rd(vault.address, vault.abi, 'withdrawDigest', [w]));
  const s = { account, tokenIn: ZERO, tokenOut: LOCAL[2].address, amountIn: 5n, minOut: 4n, routeHash: keccak256('0x1234'), relayerFee: 1n, relayer: ZERO, nonce: 7n, deadline: 99999n };
  assert.equal(lib.swapDigest(chainId, vault.address, s), await rd(vault.address, vault.abi, 'swapDigest', [s]));
  assert.equal(lib.cancelDigest(chainId, vault.address, account, 3n), await rd(vault.address, vault.abi, 'cancelDigest', [account, 3n]));
});

test('an account built entirely by the web library registers and withdraws on chain', { skip: !hasWeb }, async () => {
  const lib = await import(pathToFileURL(webLib).href);
  const acct = lib.accountFromSeed(new Uint8Array(32).fill(21));
  await call(wallet(user), vault.address, vault.abi, 'deposit', [acct.accountId, ZERO, parseEther('2')], parseEther('2'));
  const chainId = BigInt(await pub.getChainId());
  const order = { account: acct.accountId, token: ZERO, amount: parseEther('1'), to: LOCAL[1].address, relayerFee: parseEther('0.002'), relayer: ZERO, nonce: 1n, deadline: BigInt(Math.floor(Date.now() / 1000) + 3600) };
  const sig = acct.sign(lib.withdrawDigest(chainId, vault.address, order));
  const r = await call(wallet(relayer), vault.address, vault.abi, 'withdraw', [order, acct.keyBlob, sig]);
  assert.equal(r.status, 'success');
  assert.equal(await rd(vault.address, vault.abi, 'balanceOf', [acct.accountId, ZERO]), parseEther('2') - parseEther('1.002'));
});
