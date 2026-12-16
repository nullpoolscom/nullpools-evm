// Deterministic (CREATE2) deployment of the Nullpools vault stack.
//
// Same salt + same bytecode + same deployer proxy => same addresses on every EVM chain.
// The vault has no owner and no upgrade path: what is deployed here is final.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import solc26 from 'solc';
import solc30 from 'solc830';
import { concatHex, encodeAbiParameters, getContractAddress, keccak256, pad, toHex } from 'viem';

const here = dirname(fileURLToPath(import.meta.url));
const evm = join(here, '..');
const fb = join(evm, 'third_party', 'fireblocks-ml-dsa-verifier');

/** Arachnid's deterministic deployment proxy, present on most EVM chains at this address. */
export const CREATE2_PROXY = '0x4e59b44847b379578588920cA78FbF26c0B4956C';
/** Runtime code of that proxy (used to simulate it locally). */
export const CREATE2_PROXY_RUNTIME =
  '0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3';
export const DEFAULT_SALT_LABEL = 'nullpools.vault.v1';

function compile(solc, sources, settings) {
  const out = JSON.parse(
    solc.compile(
      JSON.stringify({
        language: 'Solidity',
        sources,
        settings: { viaIR: true, evmVersion: 'cancun', outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } }, ...settings },
      }),
    ),
  );
  const errs = (out.errors ?? []).filter((e) => e.severity === 'error');
  if (errs.length) throw new Error(errs.map((e) => e.formattedMessage).join('\n'));
  return out.contracts;
}

export function buildArtifacts() {
  const files = ['Decode.sol', 'FastKeccak170.sol', 'IMLDSAVerifier.sol', 'InvNtt.sol', 'MLDSA44Verifier.sol', 'Ntt.sol'];
  const fbSources = Object.fromEntries(files.map((f) => [`src/${f}`, { content: readFileSync(join(fb, 'src', f), 'utf8') }]));
  const fbc = compile(solc30, fbSources, { optimizer: { enabled: true, runs: 10000 } });
  const verifier = fbc['src/MLDSA44Verifier.sol'].MLDSA44Verifier;

  const helperRuntime = readFileSync(join(fb, 'helpers', 'f1600_170.hex'), 'utf8').replace(/\s+/g, '');
  const len = helperRuntime.length / 2;
  const helperInit = `0x61${len.toString(16).padStart(4, '0')}80600c6000396000f3${helperRuntime}`;

  const src = (p) => readFileSync(join(evm, 'src', p), 'utf8');
  const vc = compile(
    solc26,
    {
      'vault/IMLDSAVerifier.sol': { content: src('vault/IMLDSAVerifier.sol') },
      'vault/NullpoolsRouteExecutor.sol': { content: src('vault/NullpoolsRouteExecutor.sol') },
      'vault/NullpoolsVault.sol': { content: src('vault/NullpoolsVault.sol') },
    },
    { optimizer: { enabled: true, runs: 200 } },
  );
  const vault = vc['vault/NullpoolsVault.sol'].NullpoolsVault;
  return {
    helperInit,
    verifier: { abi: verifier.abi, bytecode: `0x${verifier.evm.bytecode.object}` },
    vault: { abi: vault.abi, bytecode: `0x${vault.evm.bytecode.object}` },
  };
}

export const saltFor = (label = DEFAULT_SALT_LABEL) => keccak256(toHex(label));

export const create2Address = (salt, initCode, proxy = CREATE2_PROXY) =>
  getContractAddress({ opcode: 'CREATE2', from: proxy, salt, bytecode: initCode });

const ctorArg = (address) => encodeAbiParameters([{ type: 'address' }], [address]);

/** Init codes and resulting addresses for helper -> verifier -> vault. Pure; needs no key or network. */
export function plan(artifacts, label = DEFAULT_SALT_LABEL, proxy = CREATE2_PROXY, treasury) {
  if (!treasury || !/^0x[0-9a-fA-F]{40}$/.test(treasury) || /^0x0{40}$/.test(treasury)) {
    throw new Error('A non-zero treasury address is required. It receives 20% of pool fees and cannot be changed after deployment.');
  }
  const salt = saltFor(label);
  const helperInit = artifacts.helperInit;
  const helper = create2Address(salt, helperInit, proxy);
  const verifierInit = concatHex([artifacts.verifier.bytecode, ctorArg(helper)]);
  const verifier = create2Address(salt, verifierInit, proxy);
  const vaultInit = concatHex([artifacts.vault.bytecode, encodeAbiParameters([{ type: 'address' }, { type: 'address' }], [verifier, treasury])]);
  const vault = create2Address(salt, vaultInit, proxy);
  return {
    salt,
    proxy,
    steps: [
      { name: 'keccakHelper', initCode: helperInit, address: helper },
      { name: 'verifier', initCode: verifierInit, address: verifier },
      { name: 'vault', initCode: vaultInit, address: vault },
    ],
  };
}

/**
 * Executes the plan with a viem wallet+public client. Skips steps whose code already exists
 * (so it is safe to re-run after a partial failure). Returns the addresses.
 */
export async function execute(pub, wallet, p, log = () => {}) {
  const proxyCode = await pub.getCode({ address: p.proxy });
  if (!proxyCode || proxyCode === '0x') {
    throw new Error(`The CREATE2 proxy ${p.proxy} has no code on this chain, so addresses would differ. Aborting.`);
  }
  const out = {};
  for (const step of p.steps) {
    const existing = await pub.getCode({ address: step.address });
    if (existing && existing !== '0x') {
      log(`${step.name}: already deployed at ${step.address}`);
      out[step.name] = step.address;
      continue;
    }
    const data = concatHex([p.salt, step.initCode]);
    const gas = await pub.estimateGas({ account: wallet.account, to: p.proxy, data });
    const hash = await wallet.sendTransaction({ to: p.proxy, data, gas: (gas * 12n) / 10n, chain: null });
    const receipt = await pub.waitForTransactionReceipt({ hash });
    if (receipt.status !== 'success') throw new Error(`${step.name}: transaction reverted (${hash})`);
    const code = await pub.getCode({ address: step.address });
    if (!code || code === '0x') throw new Error(`${step.name}: no code at ${step.address} after deployment`);
    log(`${step.name}: deployed at ${step.address} (tx ${hash}, gas ${receipt.gasUsed})`);
    out[step.name] = step.address;
  }
  return out;
}

/** The file the web app uses to let anyone activate a chain from their own wallet (they pay the gas). */
export function activationFile(p) {
  return { version: 1, salt: p.salt, proxy: p.proxy, vault: p.steps[p.steps.length - 1].address, steps: p.steps.map((s) => ({ name: s.name, address: s.address, initCode: s.initCode })) };
}

/** Init code that runs one MCOPY and returns 0x01. As an eth_call it succeeds only on chains with the Cancun opcodes. */
export const MCOPY_PROBE = '0x60016000536001600060205e60016020f3';

/** Read-only checks for one chain: right chain id, CREATE2 proxy present, MCOPY works. */
export async function preflight(pub, expectedChainId, proxy = CREATE2_PROXY) {
  const res = { chainId: null, proxy: false, mcopy: false, error: null };
  try {
    res.chainId = await pub.getChainId();
    const code = await pub.getCode({ address: proxy });
    res.proxy = !!code && code !== '0x';
    try { res.mcopy = (await pub.call({ data: MCOPY_PROBE })).data === '0x01'; } catch { res.mcopy = false; }
  } catch (e) {
    res.error = String(e.shortMessage ?? e.message ?? e).split('\n')[0];
  }
  res.ok = res.chainId === expectedChainId && res.proxy && res.mcopy;
  return res;
}

export { pad };
