// End to end: CREATE2-deployed stack on an in-process Cancun EVM, a real ML-DSA-44 signed order
// served by a fake feed, executed by the relayer package. Run: npm run test:relayer
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { createRequire } from 'node:module';
import { createPublicClient, createWalletClient, custom, bytesToHex, parseEther } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
const hre = createRequire(import.meta.url)('hardhat');
const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '..', '..');
const apiOrders = join(root, 'api', 'src', 'lib', 'mldsa', 'orders.ts');
const haveSources = existsSync(apiOrders) && existsSync(join(root, 'relayer', 'src', 'relayer.ts'));

const ZERO = '0x0000000000000000000000000000000000000000';
const provider = hre.network.provider;
const transport = custom({ request: ({ method, params }) => provider.request({ method, params }) });
const pub = createPublicClient({ transport });
const acct = (i) => privateKeyToAccount(`0x${i.toString(16).padStart(64, '0')}`);
const [deployer, user, relayerAcct] = [acct(1), acct(2), acct(3)];
const wallet = (a) => createWalletClient({ account: a, transport });

test('relayer executes a real signed withdraw, earns the fee, and skips bad or finished orders', { skip: !haveSources, timeout: 900000 }, async () => {
  const { buildArtifacts, plan, execute, CREATE2_PROXY, CREATE2_PROXY_RUNTIME } = await import('../deploy/lib.mjs');
  const { accountFromSeed, withdrawDigest } = await import(apiOrders);
  const { relayOne, runOnce, defaultPolicy } = await import(join(root, 'relayer', 'src', 'relayer.ts'));

  const artifacts = buildArtifacts();
  const p = plan(artifacts, undefined, undefined, '0x00000000000000000000000000000000000000fe');
  await provider.request({ method: 'hardhat_setCode', params: [CREATE2_PROXY, CREATE2_PROXY_RUNTIME] });
  const out = await execute(pub, wallet(deployer), p);
  const vault = out.vault;
  const chainId = await pub.getChainId();

  const shadow = accountFromSeed(new Uint8Array(32).fill(21));
  const recipient = '0x00000000000000000000000000000000000000c1';
  const amount = parseEther('10');
  const fee = parseEther('0.1'); // exactly 1% of amount: the cap

  const dep = await wallet(user).writeContract({
    address: vault, abi: artifacts.vault.abi, functionName: 'deposit', args: [shadow.accountId, ZERO, amount + fee],
    value: amount + fee, chain: null, gas: 500_000n,
  });
  await pub.waitForTransactionReceipt({ hash: dep });

  const deadline = BigInt(Math.floor(Date.now() / 1000) + 3600);
  const mk = (nonce, relayerFee) => {
    const o = { account: shadow.accountId, token: ZERO, amount: nonce === 1n ? amount : parseEther('1'), to: recipient, relayerFee, relayer: ZERO, nonce, deadline };
    const signature = shadow.sign(withdrawDigest(BigInt(chainId), vault, o));
    return {
      id: `0x${nonce.toString(16).padStart(64, '0')}`, kind: 'withdraw', chainId, vault, account: shadow.accountId,
      publicKey: bytesToHex(shadow.publicKey), signature,
      order: Object.fromEntries(Object.entries(o).map(([k, v]) => [k, typeof v === 'bigint' ? v.toString() : v])),
      route: null, deadline: Number(deadline),
    };
  };

  const good = mk(1n, fee);
  const cheap = mk(2n, 1n); // fee of 1 wei cannot cover gas
  const reported = [];
  const feed = async (url, init) => {
    if (init?.method === 'POST') { reported.push(JSON.parse(init.body).txHash); return { ok: true, json: async () => ({}) }; }
    return { ok: true, json: async () => ({ orders: [cheap, good] }) };
  };

  const deps = { pub, wallet: wallet(relayerAcct), account: relayerAcct, vault, chainId, policy: defaultPolicy, now: Date.now, log: () => {} };
  const relayerBefore = await pub.getBalance({ address: relayerAcct.address });

  const first = await runOnce(deps, feed, 'http://feed.test');
  const byId = Object.fromEntries(first.map((r) => [r.id, r]));
  assert.equal(byId[good.id].status, 'sent');
  assert.equal(byId[cheap.id].status, 'skipped');
  assert.match(byId[cheap.id].reason, /fee does not cover gas/);
  assert.equal(reported.length, 1);

  const receipt = await pub.getTransactionReceipt({ hash: byId[good.id].txHash });
  assert.equal(receipt.status, 'success');
  console.log('first relayed action gas (incl. key registration):', receipt.gasUsed);

  assert.equal(await pub.getBalance({ address: recipient }), amount);
  const gasCost = receipt.gasUsed * receipt.effectiveGasPrice;
  assert.equal((await pub.getBalance({ address: relayerAcct.address })) - relayerBefore, fee - gasCost);

  // Replaying the same order is refused before any gas is spent.
  const again = await relayOne(deps, good);
  assert.equal(again.status, 'skipped');
  assert.match(again.reason, /already executed/);

  // An order reserved for someone else is left alone.
  const reserved = { ...good, id: '0x' + '9'.repeat(64), order: { ...good.order, relayer: user.address, nonce: '77' } };
  assert.match((await relayOne(deps, reserved)).reason, /reserved for another relayer/);
});
