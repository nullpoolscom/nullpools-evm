// The web app's vault helpers (deposit, read state, sign, self-relay, cancel) against the real vault and
// the real Fireblocks ML-DSA verifier. Run: npm run test:exchange
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { createRequire } from 'node:module';
import { createPublicClient, createWalletClient, custom, parseEther } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
const hre = createRequire(import.meta.url)('hardhat');
const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const lib = join(root, 'web', 'apps', 'web', 'src', 'lib');
const have = existsSync(join(lib, 'vault', 'chain.ts'));

const provider = hre.network.provider;
const transport = custom({ request: ({ method, params }) => provider.request({ method, params }) });
const pub = createPublicClient({ transport });
const acct = (i) => privateKeyToAccount(`0x${i.toString(16).padStart(64, '0')}`);
const [deployer, user] = [acct(1), acct(2)];
const wallet = (a) => createWalletClient({ account: a, transport });
const ZERO = '0x0000000000000000000000000000000000000000';

test('deposit, read state, signed withdraw through self-relay, replay and cancel', { skip: !have, timeout: 900000 }, async () => {
  const { buildArtifacts, plan, execute, CREATE2_PROXY, CREATE2_PROXY_RUNTIME } = await import('../deploy/lib.mjs');
  const { accountFromSeed } = await import(join(lib, 'mldsa', 'orders.ts'));
  const chain = await import(join(lib, 'vault', 'chain.ts'));
  const trade = await import(join(lib, 'vault', 'trade.ts'));

  const artifacts = buildArtifacts();
  await provider.request({ method: 'hardhat_setCode', params: [CREATE2_PROXY, CREATE2_PROXY_RUNTIME] });
  const { vault } = await execute(pub, wallet(deployer), plan(artifacts, undefined, undefined, '0x00000000000000000000000000000000000000fe'));
  const chainId = await pub.getChainId();

  const account = accountFromSeed(new Uint8Array(32).fill(33));
  const ctx = { account, chainId, vault };

  // 1. Deposit native through the helper; the account is credited, the key is not registered yet.
  const before = await chain.readVaultState(pub, vault, account.accountId, [ZERO]);
  assert.equal(before.balances[ZERO], 0n);
  assert.equal(before.keyRegistered, false);
  const steps = [];
  await chain.depositToVault(pub, wallet(user), { vault, account: account.accountId, token: ZERO, amount: parseEther('20'), owner: user.address }, (s) => steps.push(s));
  const after = await chain.readVaultState(pub, vault, account.accountId, [ZERO]);
  assert.equal(after.balances[ZERO], parseEther('20'));
  assert.ok(steps.some((s) => /Confirm the deposit/.test(s)));

  // 2. Signed withdraw, executed from the user's own wallet (self-relay). First action registers the key.
  const to = '0x00000000000000000000000000000000000000d1';
  const w1 = trade.signWithdraw(ctx, { token: ZERO, amount: parseEther('5'), to });
  const toBefore = await pub.getBalance({ address: to });
  const hash = await chain.selfRelay(pub, wallet(user), { vault, owner: user.address, keyBlob: account.keyBlob, keyRegistered: false, signed: w1 });
  assert.ok(hash);
  assert.equal((await pub.getBalance({ address: to })) - toBefore, parseEther('5'));
  const s2 = await chain.readVaultState(pub, vault, account.accountId, [ZERO]);
  assert.equal(s2.keyRegistered, true);
  assert.equal(s2.balances[ZERO], parseEther('20') - parseEther('5') - w1.order.relayerFee);
  assert.equal(await chain.isNonceUsed(pub, vault, account.accountId, w1.order.nonce), true);

  // 3. Replaying the same order fails in simulation, so it never reaches the wallet.
  await assert.rejects(() => chain.selfRelay(pub, wallet(user), { vault, owner: user.address, keyBlob: account.keyBlob, keyRegistered: true, signed: w1 }));

  // 4. A second order reuses the registered key with an empty blob.
  const w2 = trade.signWithdraw(ctx, { token: ZERO, amount: parseEther('1'), to });
  await chain.selfRelay(pub, wallet(user), { vault, owner: user.address, keyBlob: account.keyBlob, keyRegistered: true, signed: w2 });

  // 5. Cancel an order on chain, then it can no longer execute.
  const w3 = trade.signWithdraw(ctx, { token: ZERO, amount: parseEther('1'), to });
  const c = trade.signCancel(ctx, w3.order.nonce);
  await chain.cancelOnChain(pub, wallet(user), { vault, owner: user.address, account: account.accountId, nonce: w3.order.nonce, signature: c.signature, keyBlob: account.keyBlob, keyRegistered: true });
  await assert.rejects(() => chain.selfRelay(pub, wallet(user), { vault, owner: user.address, keyBlob: account.keyBlob, keyRegistered: true, signed: w3 }));

  // 6. The executor address the swap quote must target is readable.
  const executor = await chain.readExecutor(pub, vault);
  assert.match(executor, /^0x[0-9a-fA-F]{40}$/);
});
