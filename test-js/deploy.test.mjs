// The CREATE2 deploy plan must be deterministic and executable end to end.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createRequire } from 'node:module';
import { createPublicClient, createWalletClient, custom } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
const hre = createRequire(import.meta.url)('hardhat');
const { buildArtifacts, plan, execute, CREATE2_PROXY, CREATE2_PROXY_RUNTIME } = await import('../deploy/lib.mjs');

const provider = hre.network.provider;
const transport = custom({ request: ({ method, params }) => provider.request({ method, params }) });
const pub = createPublicClient({ transport });
const account = privateKeyToAccount(`0x${'1'.padStart(64, '0')}`);
const wallet = createWalletClient({ account, transport });

test('plan is deterministic and a deploy lands at exactly the planned addresses', { timeout: 900000 }, async () => {
  const artifacts = buildArtifacts();
  const p = plan(artifacts);
  assert.deepEqual(plan(artifacts).steps.map((s) => s.address), p.steps.map((s) => s.address));
  assert.notDeepEqual(plan(artifacts, 'other').steps.map((s) => s.address), p.steps.map((s) => s.address));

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
