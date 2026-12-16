// The CREATE2 deploy plan must be deterministic and executable end to end.
const TREASURY = '0x00000000000000000000000000000000000000fe';
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createRequire } from 'node:module';
import { existsSync } from 'node:fs';
import { createPublicClient, createWalletClient, custom } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
const hre = createRequire(import.meta.url)('hardhat');
const { buildArtifacts, plan, execute, activationFile, CREATE2_PROXY, CREATE2_PROXY_RUNTIME } = await import('../deploy/lib.mjs');

const provider = hre.network.provider;
const transport = custom({ request: ({ method, params }) => provider.request({ method, params }) });
const pub = createPublicClient({ transport });
const account = privateKeyToAccount(`0x${'1'.padStart(64, '0')}`);
const wallet = createWalletClient({ account, transport });

test('plan is deterministic and a deploy lands at exactly the planned addresses', { timeout: 900000 }, async () => {
  const artifacts = buildArtifacts();
  const p = plan(artifacts, undefined, undefined, TREASURY);
  assert.deepEqual(plan(artifacts, undefined, undefined, TREASURY).steps.map((s) => s.address), p.steps.map((s) => s.address));
  assert.notDeepEqual(plan(artifacts, 'other', undefined, TREASURY).steps.map((s) => s.address), p.steps.map((s) => s.address));

  await assert.rejects(() => execute(pub, wallet, p), /no code/);
  await provider.request({ method: 'hardhat_setCode', params: [CREATE2_PROXY, CREATE2_PROXY_RUNTIME] });

  const out = await execute(pub, wallet, p);
  assert.equal(out.vault, p.steps[2].address);
  const code = await pub.getCode({ address: out.vault });
  assert.ok(code && code.length > 2000);
  const verifierOnVault = await pub.readContract({ address: out.vault, abi: artifacts.vault.abi, functionName: 'VERIFIER' });
  assert.equal(verifierOnVault.toLowerCase(), out.verifier.toLowerCase());

  const again = await execute(pub, wallet, p); // idempotent re-run
  assert.deepEqual(again, out);
});

const webActivation = new URL('../../web/apps/web/src/lib/vault/activation.ts', import.meta.url);
test('the web app activates a chain from a wallet: preflight passes, three steps land, re-run is a no-op', { timeout: 900000, skip: !existsSync(webActivation) && 'web package not present (split repo)' }, async () => {
  const web = await import(webActivation.href);
  const artifacts = buildArtifacts();
  const p = plan(artifacts, 'web-activation-test', undefined, TREASURY);
  const file = web.parseActivation(JSON.parse(JSON.stringify(activationFile(p))));
  const chainId = await pub.getChainId();

  const ok = await web.preflight(pub, chainId);
  assert.ok(ok.every((c) => c.ok), JSON.stringify(ok));
  const wrong = await web.preflight(pub, chainId + 1);
  assert.equal(wrong.find((c) => c.id === 'chain').ok, false);

  for (const s of file.steps) assert.equal(await web.hasCode(pub, s.address), false);
  const log = [];
  const res = await web.activateChain(pub, wallet, file, (m) => log.push(m));
  assert.equal(res.deployed.vault, file.vault);
  assert.ok(res.vaultBlock > 0n);
  for (const s of file.steps) assert.equal(await web.hasCode(pub, s.address), true, s.name);
  assert.ok(log.some((m) => m.startsWith('vault: done')));

  const again = await web.activateChain(pub, wallet, file);
  assert.equal(again.deployed.vault, file.vault);
  assert.equal(again.vaultBlock, undefined); // nothing was sent the second time
  const verifier = await pub.readContract({ address: file.vault, abi: artifacts.vault.abi, functionName: 'VERIFIER' });
  assert.equal(verifier.toLowerCase(), file.steps[1].address.toLowerCase());
});
