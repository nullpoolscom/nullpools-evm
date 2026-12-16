// Runs the real DepositForwarder and vault bytecode in an in-process EVM.
// The deployer below stands in for the standard CREATE2 deployment proxy (same address maths).
import assert from 'node:assert/strict';
import { test, before } from 'node:test';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import solc from 'solc';
import ganache from 'ganache';
import { createWalletClient, createPublicClient, custom, keccak256, encodeAbiParameters, parseAbiParameters, getCreate2Address, concatHex, toHex, parseEther } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';

const KEYS = Array.from({ length: 5 }, (_, i) => `0x${(i + 1).toString(16).padStart(64, '0')}`);
const LOCAL = KEYS.map((k) => privateKeyToAccount(k));
const here = dirname(fileURLToPath(import.meta.url));
const read = (p) => readFileSync(join(here, '..', 'src', p), 'utf8');
const ZERO = '0x0000000000000000000000000000000000000000';

const mock = `// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {IMLDSAVerifier} from "vault/IMLDSAVerifier.sol";
contract MockVerifier is IMLDSAVerifier { function verify(address, bytes calldata, bytes calldata) external pure returns (bool) { return true; } }
contract Create2Proxy { function deploy(bytes32 salt, bytes calldata code) external returns (address a) { assembly { let p := mload(0x40) calldatacopy(p, code.offset, code.length) a := create2(0, p, code.length, salt) } require(a != address(0), "create2 failed"); } }
contract MockToken {
  mapping(address=>uint256) public balanceOf; uint256 public feeBps; mapping(address=>mapping(address=>uint256)) public allowance;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function setFeeBps(uint256 b) external { feeBps=b; }
  function approve(address s,uint256 a) external returns(bool){ allowance[msg.sender][s]=a; return true; }
  function transfer(address t,uint256 a) external returns(bool){ _m(msg.sender,t,a); return true; }
  function transferFrom(address f,address t,uint256 a) external returns(bool){ allowance[f][msg.sender]-=a; _m(f,t,a); return true; }
  function _m(address f,address t,uint256 a) private { balanceOf[f]-=a; balanceOf[t]+=a-(a*feeBps)/10000; }
}
contract NoReturnToken { // like USDT: approve and transfer return nothing
  mapping(address=>uint256) public balanceOf; mapping(address=>mapping(address=>uint256)) public allowance;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function approve(address s,uint256 a) external { allowance[msg.sender][s]=a; }
  function transfer(address t,uint256 a) external { balanceOf[msg.sender]-=a; balanceOf[t]+=a; }
  function transferFrom(address f,address t,uint256 a) external { allowance[f][msg.sender]-=a; balanceOf[f]-=a; balanceOf[t]+=a; }
}`;
const out = JSON.parse(solc.compile(JSON.stringify({
  language: 'Solidity',
  sources: {
    'vault/IMLDSAVerifier.sol': { content: read('vault/IMLDSAVerifier.sol') },
    'vault/NullpoolsRouteExecutor.sol': { content: read('vault/NullpoolsRouteExecutor.sol') },
    'vault/NullpoolsVault.sol': { content: read('vault/NullpoolsVault.sol') },
    'vault/DepositForwarder.sol': { content: read('vault/DepositForwarder.sol') },
    'mock.sol': { content: mock },
  },
  settings: { viaIR: true, optimizer: { enabled: true, runs: 200 }, evmVersion: 'shanghai', outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } } },
})));
const errs = (out.errors ?? []).filter((e) => e.severity === 'error');
if (errs.length) throw new Error(errs.map((e) => e.formattedMessage).join('\n'));
const art = (f, n) => ({ abi: out.contracts[f][n].abi, bytecode: `0x${out.contracts[f][n].evm.bytecode.object}` });

const provider = ganache.provider({ logging: { quiet: true }, chain: { hardfork: 'shanghai' }, wallet: { accounts: KEYS.map((secretKey) => ({ secretKey, balance: 10n ** 21n })) } });
const transport = custom({ request: ({ method, params }) => provider.request({ method: method === 'wallet_sendTransaction' ? 'eth_sendTransaction' : method, params }) });
const pub = createPublicClient({ transport });
const wallet = (a) => createWalletClient({ account: a, transport });
const account = keccak256(toHex('some account key blob'));
let w, vault, token, usdt, proxy, treasury;

const send = async (client, c, fn, args = [], value) => pub.waitForTransactionReceipt({ hash: await client.writeContract({ address: c.address, abi: c.abi, functionName: fn, args, value, chain: null }) });
const rd = (c, fn, args = []) => pub.readContract({ address: c.address, abi: c.abi, functionName: fn, args });
const dep = async (f, n, args = []) => { const a = art(f, n); const r = await pub.waitForTransactionReceipt({ hash: await w.deployContract({ abi: a.abi, bytecode: a.bytecode, args, chain: null }) }); return { address: r.contractAddress, abi: a.abi }; };

/** What the app computes: the address for (account, token), before any code exists there. */
const initCode = (token_) => concatHex([art('vault/DepositForwarder.sol', 'DepositForwarder').bytecode, encodeAbiParameters(parseAbiParameters('address, bytes32, address'), [vault.address, account, token_])]);
const salt = (token_) => keccak256(encodeAbiParameters(parseAbiParameters('bytes32, address'), [account, token_]));
const predict = (token_) => getCreate2Address({ from: proxy.address, salt: salt(token_), bytecodeHash: keccak256(initCode(token_)) });
const claim = (token_) => send(w, proxy, 'deploy', [salt(token_), initCode(token_)]);
const credited = (t) => rd(vault, 'balanceOf', [account, t]);

before(async () => {
  w = wallet(LOCAL[0]); treasury = LOCAL[4].address;
  const verifier = await dep('mock.sol', 'MockVerifier');
  vault = await dep('vault/NullpoolsVault.sol', 'NullpoolsVault', [verifier.address, treasury]);
  proxy = await dep('mock.sol', 'Create2Proxy');
  token = await dep('mock.sol', 'MockToken');
  usdt = await dep('mock.sol', 'NoReturnToken');
});

test('native: funds sent to the predicted address are swept into the vault when the forwarder is deployed', async () => {
  const addr = predict(ZERO);
  await w.sendTransaction({ to: addr, value: parseEther('2'), chain: null });
  assert.equal(await pub.getBalance({ address: addr }), parseEther('2'));
  await claim(ZERO);
  assert.equal(await credited(ZERO), parseEther('2'));
  assert.equal(await pub.getBalance({ address: addr }), 0n);
  assert.ok((await pub.getCode({ address: addr })).length > 2, 'forwarder exists at the predicted address');
});

test('native: later transfers are swept by anyone calling sweep()', async () => {
  const addr = predict(ZERO);
  const fwd = { address: addr, abi: art('vault/DepositForwarder.sol', 'DepositForwarder').abi };
  await w.sendTransaction({ to: addr, value: parseEther('1'), chain: null });
  await send(wallet(LOCAL[3]), fwd, 'sweep'); // a stranger pays the gas
  assert.equal(await credited(ZERO), parseEther('3'));
});

test('sweep with nothing waiting reverts, so nobody can spam it', async () => {
  const fwd = { address: predict(ZERO), abi: art('vault/DepositForwarder.sol', 'DepositForwarder').abi };
  await assert.rejects(send(w, fwd, 'sweep'));
});

test('the Deposited event shows the forwarder as depositor, never the sender', async () => {
  const logs = await pub.getContractEvents({ address: vault.address, abi: vault.abi, eventName: 'Deposited', fromBlock: 0n });
  assert.ok(logs.length >= 2);
  assert.ok(logs.every((l) => l.args.depositor.toLowerCase() === predict(ZERO).toLowerCase()));
});

test('ERC-20: tokens sent to the address are swept on deploy and later by sweep()', async () => {
  const addr = predict(token.address);
  await send(w, token, 'mint', [addr, 500n]);
  await claim(token.address);
  assert.equal(await credited(token.address), 500n);
  await send(w, token, 'mint', [addr, 70n]);
  await send(wallet(LOCAL[2]), { address: addr, abi: art('vault/DepositForwarder.sol', 'DepositForwarder').abi }, 'sweep');
  assert.equal(await credited(token.address), 570n);
  assert.equal(await rd(token, 'allowance', [addr, vault.address]), 0n, 'no allowance is left over');
});

test('ERC-20 that returns nothing on approve (USDT style) works', async () => {
  const addr = predict(usdt.address);
  await send(w, usdt, 'mint', [addr, 1234n]);
  await claim(usdt.address);
  assert.equal(await credited(usdt.address), 1234n);
});

test('a fee-on-transfer token reverts the whole sweep and the funds stay put', async () => {
  const fot = await dep('mock.sol', 'MockToken');
  await send(w, fot, 'setFeeBps', [100n]);
  const addr = predict(fot.address);
  await send(w, fot, 'mint', [addr, 1000n]);
  await assert.rejects(claim(fot.address));
  assert.equal(await credited(fot.address), 0n);
  assert.equal(await rd(fot, 'balanceOf', [addr]), 1000n, 'tokens are still at the address');
});

test('the address can be claimed before anything arrives, and tokens sent later are still swept', async () => {
  const t2 = await dep('mock.sol', 'MockToken');
  const addr = predict(t2.address);
  await claim(t2.address); // nothing waiting: deploys, sweeps nothing
  assert.ok((await pub.getCode({ address: addr })).length > 2);
  await send(w, t2, 'mint', [addr, 9n]);
  await send(w, { address: addr, abi: art('vault/DepositForwarder.sol', 'DepositForwarder').abi }, 'sweep');
  assert.equal(await credited(t2.address), 9n);
});

test('different accounts and tokens never share an address', () => {
  assert.notEqual(predict(ZERO), predict(token.address));
  assert.notEqual(predict(token.address), predict(usdt.address));
});
