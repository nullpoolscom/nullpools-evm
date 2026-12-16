// Runs the real vault bytecode in an in-process EVM (ganache) because forge cannot run in
// every environment. Mirrors the cases in ../test/vault/NullpoolsVault.t.sol.
import assert from 'node:assert/strict';
import { test, before } from 'node:test';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import solc from 'solc';
import ganache from 'ganache';
import { createWalletClient, createPublicClient, custom, keccak256, encodeAbiParameters, parseAbiParameters, toHex, parseEther } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
const KEYS = Array.from({ length: 6 }, (_, i) => `0x${(i + 1).toString(16).padStart(64, '0')}`);
const LOCAL = KEYS.map((k) => privateKeyToAccount(k));

const here = dirname(fileURLToPath(import.meta.url));
const read = (p) => readFileSync(join(here, '..', 'src', p), 'utf8');

const mockSrc = `// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {IMLDSAVerifier} from "vault/IMLDSAVerifier.sol";
contract MockVerifier is IMLDSAVerifier {
  function verify(address, bytes calldata, bytes calldata s) external pure returns (bool) { return keccak256(s) == keccak256("ok"); }
}
contract MockDex {
  // pays out of tokenOut for whatever amountIn of tokenIn it can pull from the caller
  function swap(address tIn,address tOut,uint256 amountIn,uint256 out) external {
    (bool ok,) = tIn.call(abi.encodeWithSignature("transferFrom(address,address,uint256)",msg.sender,address(this),amountIn)); require(ok);
    (ok,) = tOut.call(abi.encodeWithSignature("transfer(address,uint256)",msg.sender,out)); require(ok);
  }
  function swapPartial(address tIn,address tOut,uint256 pull,uint256 out) external {
    (bool ok,) = tIn.call(abi.encodeWithSignature("transferFrom(address,address,uint256)",msg.sender,address(this),pull)); require(ok);
    (ok,) = tOut.call(abi.encodeWithSignature("transfer(address,uint256)",msg.sender,out)); require(ok);
  }
  function ethForToken(address tOut,uint256 out) external payable {
    (bool ok,) = tOut.call(abi.encodeWithSignature("transfer(address,uint256)",msg.sender,out)); require(ok);
  }
  function tokenForEth(address tIn,uint256 amountIn,uint256 out) external {
    (bool ok,) = tIn.call(abi.encodeWithSignature("transferFrom(address,address,uint256)",msg.sender,address(this),amountIn)); require(ok);
    (ok,) = msg.sender.call{value: out}(""); require(ok);
  }
  receive() external payable {}
}
contract MockToken {
  mapping(address=>uint256) public balanceOf; uint256 public feeBps;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function setFeeBps(uint256 b) external { feeBps=b; }
  mapping(address=>mapping(address=>uint256)) public allowance;
  function approve(address s,uint256 a) external returns(bool){ allowance[msg.sender][s]=a; return true; }
  function transfer(address t,uint256 a) external returns(bool){ _m(msg.sender,t,a); return true; }
  function transferFrom(address f,address t,uint256 a) external returns(bool){ allowance[f][msg.sender]-=a; _m(f,t,a); return true; }
  function _m(address f,address t,uint256 a) private { balanceOf[f]-=a; balanceOf[t]+=a-(a*feeBps)/10000; }
}`;

const out = JSON.parse(solc.compile(JSON.stringify({
  language: 'Solidity',
  sources: {
    'vault/IMLDSAVerifier.sol': { content: read('vault/IMLDSAVerifier.sol') },
    'vault/NullpoolsRouteExecutor.sol': { content: read('vault/NullpoolsRouteExecutor.sol') },
    'vault/NullpoolsVault.sol': { content: read('vault/NullpoolsVault.sol') },
    'mock.sol': { content: mockSrc },
  },
  settings: { viaIR: true, optimizer: { enabled: true, runs: 200 }, evmVersion: 'shanghai', outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } } },
})));
const errs = (out.errors ?? []).filter((e) => e.severity === 'error');
if (errs.length) throw new Error(errs.map((e) => e.formattedMessage).join('\n'));
const art = (f, n) => ({ abi: out.contracts[f][n].abi, bytecode: `0x${out.contracts[f][n].evm.bytecode.object}` });

const provider = ganache.provider({ logging: { quiet: true }, chain: { hardfork: 'shanghai' }, wallet: { accounts: KEYS.map((secretKey) => ({ secretKey, balance: 10n ** 21n })) } });
const transport = custom({ request: ({ method, params }) => provider.request({ method: method === 'wallet_sendTransaction' ? 'eth_sendTransaction' : method, params }) });
const pub = createPublicClient({ transport });

const publicKey = toHex(Uint8Array.from({ length: 20545 }, (_, i) => (i * 31 + 7) & 255)); // stand-in key blob
const account = keccak256(publicKey);
const OK = toHex('ok');
let accounts, user, relayer, recipient, vault, token, token2, dex, verifier;
let w = {};

async function send(client, address, abi, fn, args = [], value) {
  const hash = await client.writeContract({ address, abi, functionName: fn, args, value, chain: null });
  return pub.waitForTransactionReceipt({ hash });
}
const wallet = (addr) => createWalletClient({ account: LOCAL.find((a) => a.address.toLowerCase() === addr.toLowerCase()), transport });
const rd = (address, abi, fn, args = []) => pub.readContract({ address, abi, functionName: fn, args });
import { toFunctionSelector } from 'viem';
const expectRevert = async (p, name) => {
  const selector = toFunctionSelector(name.includes('(') ? name : `${name}()`);
  let err;
  try { await p; } catch (e) { err = e; }
  assert.ok(err, `expected revert ${name} but call succeeded`);
  const blob = JSON.stringify(err, (_, v) => (typeof v === 'bigint' ? v.toString() : v)) + String(err?.message) + String(err?.cause?.message);
  assert.ok(blob.toLowerCase().includes(selector.slice(2).toLowerCase()) || blob.includes(name), `expected ${name} (${selector}); got: ${blob.slice(0, 300)}`);
};
const ZERO0 = '0x0000000000000000000000000000000000000000';
let nonce = 0n;
const order = (o = {}) => ({
  account, token: token.address, amount: 10n ** 19n, to: recipient, relayerFee: 0n,
  relayer: '0x0000000000000000000000000000000000000000', nonce: ++nonce,
  deadline: BigInt(Math.floor(Date.now() / 1000) + 3600), ...o,
});

before(async () => {
  accounts = LOCAL.map((a) => a.address);
  [, user, relayer, recipient] = accounts;
  const deployer = wallet(accounts[0]);
  const dep = async (f, n, args = []) => {
    const a = art(f, n);
    const hash = await deployer.deployContract({ abi: a.abi, bytecode: a.bytecode, args, chain: null });
    const r = await pub.waitForTransactionReceipt({ hash });
    return { address: r.contractAddress, abi: a.abi };
  };
  verifier = await dep('mock.sol', 'MockVerifier');
  token = await dep('mock.sol', 'MockToken');
  token2 = await dep('mock.sol', 'MockToken');
  dex = await dep('mock.sol', 'MockDex');
  vault = await dep('vault/NullpoolsVault.sol', 'NullpoolsVault', [verifier.address]);
  w.user = wallet(user); w.relayer = wallet(relayer); w.deployer = deployer;
  await send(deployer, token.address, token.abi, 'mint', [user, 1000n * 10n ** 18n]);
  await send(w.user, token.address, token.abi, 'approve', [vault.address, 2n ** 255n]);
  await send(deployer, token2.address, token2.abi, 'mint', [dex.address, 10n ** 24n]);
  await send(deployer, token.address, token.abi, 'mint', [dex.address, 10n ** 24n]);
  await deployer.sendTransaction({ to: dex.address, value: parseEther('50'), chain: null });
});

const deposit = (amt) => send(w.user, vault.address, vault.abi, 'deposit', [account, token.address, amt]);
const withdraw = (o, key = publicKey, sig = OK) => send(w.relayer, vault.address, vault.abi, 'withdraw', [o, key, sig]);
const bal = () => rd(vault.address, vault.abi, 'balanceOf', [account, token.address]);
const unacc = () => rd(vault.address, vault.abi, 'unaccountedBalance', [token.address]);

test('deposit credits account and ledger matches balance', async () => {
  await deposit(100n * 10n ** 18n);
  assert.equal(await bal(), 100n * 10n ** 18n);
  assert.equal(await unacc(), 0n);
});

test('withdraw pays recipient and relayer, ledger stays exact', async () => {
  const before = await bal();
  const rBefore = await rd(token.address, token.abi, 'balanceOf', [relayer]);
  await withdraw(order({ amount: 50n * 10n ** 18n, relayerFee: 10n ** 17n }));
  assert.equal(await rd(token.address, token.abi, 'balanceOf', [recipient]), 50n * 10n ** 18n);
  assert.equal((await rd(token.address, token.abi, 'balanceOf', [relayer])) - rBefore, 10n ** 17n);
  assert.equal(await bal(), before - 50n * 10n ** 18n - 10n ** 17n);
  assert.equal(await unacc(), 0n);
});

test('replay reverts', async () => {
  const o = order();
  await withdraw(o);
  await expectRevert(withdraw(o), 'NonceUsed');
});

test('bad signature reverts and does not burn the nonce', async () => {
  const o = order();
  await expectRevert(withdraw(o, publicKey, toHex('bad')), 'BadSignature');
  assert.equal(await rd(vault.address, vault.abi, 'nonceUsed', [account, o.nonce]), false);
});

test('unregistered account needs a matching key blob', async () => {
  const other = toHex(Uint8Array.from({ length: 20545 }, (_, i) => (i * 17 + 3) & 255));
  // account id belongs to `other`, but we pass the registered stand-in blob -> hash mismatch
  const o = order({ account: keccak256(other) });
  await expectRevert(withdraw(o, publicKey), 'BadKeyBlob');
  await expectRevert(withdraw(o, '0x'), 'KeyNotRegistered');
});

test('registration happens inside the first action and is reused', async () => {
  const fresh = toHex(Uint8Array.from({ length: 20545 }, (_, i) => (i * 13 + 5) & 255));
  const acc = keccak256(fresh);
  await send(w.user, vault.address, vault.abi, 'deposit', [acc, token.address, 10n ** 19n]);
  assert.equal(await rd(vault.address, vault.abi, 'keyOf', [acc]), ZERO0);
  await withdraw(order({ account: acc, amount: 10n ** 18n }), fresh);
  assert.notEqual(await rd(vault.address, vault.abi, 'keyOf', [acc]), ZERO0);
  // second action with an empty blob works because the key is stored
  await withdraw(order({ account: acc, amount: 10n ** 18n }), '0x');
});

test('expired order reverts', async () => {
  await expectRevert(withdraw(order({ deadline: 1n })), 'Expired');
});

test('fee above 1% reverts, exactly 1% passes', async () => {
  await expectRevert(withdraw(order({ amount: 10n ** 19n, relayerFee: 11n * 10n ** 16n })), 'FeeTooHigh');
  await withdraw(order({ amount: 10n ** 19n, relayerFee: 10n ** 17n }));
});

test('restricted relayer is enforced', async () => {
  const o = order({ relayer: accounts[5] });
  await expectRevert(withdraw(o), 'WrongRelayer');
});

test('insufficient balance reverts', async () => {
  await expectRevert(withdraw(order({ amount: 10n ** 24n })), 'InsufficientBalance');
});

test('fee-on-transfer token deposit is rejected', async () => {
  await send(w.deployer, token.address, token.abi, 'setFeeBps', [100n]);
  await expectRevert(deposit(10n ** 18n), 'TransferAmountMismatch');
  await send(w.deployer, token.address, token.abi, 'setFeeBps', [0n]);
});

test('cancelNonce blocks a later order', async () => {
  const n = ++nonce;
  await send(w.relayer, vault.address, vault.abi, 'cancelNonce', [account, n, publicKey, OK]);
  await expectRevert(withdraw(order({ nonce: n })), 'NonceUsed');
});

test('native deposit and withdraw', async () => {
  const zero = '0x0000000000000000000000000000000000000000';
  await send(w.user, vault.address, vault.abi, 'deposit', [account, zero, parseEther('3')], parseEther('3'));
  const rBefore = await pub.getBalance({ address: relayer });
  await send(w.relayer, vault.address, vault.abi, 'withdraw', [order({ token: zero, amount: parseEther('1'), relayerFee: parseEther('0.005') }), publicKey, OK]);
  assert.equal(await rd(vault.address, vault.abi, 'balanceOf', [account, zero]), parseEther('3') - parseEther('1.005'));
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [zero]), 0n);
  assert.ok((await pub.getBalance({ address: relayer })) > rBefore - parseEther('0.01'));
});

// ---------------- swap ----------------
import { encodeFunctionData } from 'viem';
const ZERO = '0x0000000000000000000000000000000000000000';
const route = (fn, args) => {
  const data = encodeFunctionData({ abi: dex.abi, functionName: fn, args });
  const routeHash = keccak256(encodeAbiParameters(parseAbiParameters('address, bytes'), [dex.address, data]));
  return { data, routeHash };
};
const swapOrder = (o) => ({
  account, tokenIn: token.address, tokenOut: token2.address, amountIn: 10n ** 19n, minOut: 9n * 10n ** 18n,
  routeHash: '0x', relayerFee: 0n, relayer: ZERO, nonce: ++nonce, deadline: BigInt(Math.floor(Date.now() / 1000) + 3600), ...o,
});
const doSwap = (o, data, key = publicKey, sig = OK, target = dex.address) =>
  send(w.relayer, vault.address, vault.abi, 'swap', [o, target, data, key, sig]);
const bal2 = () => rd(vault.address, vault.abi, 'balanceOf', [account, token2.address]);

test('swap credits output, debits input exactly, ledger matches', async () => {
  await deposit(100n * 10n ** 18n);
  const r = route('swap', [token.address, token2.address, 10n ** 19n, 95n * 10n ** 17n]);
  const inBefore = await bal();
  await doSwap(swapOrder({ routeHash: r.routeHash }), r.data);
  assert.equal(inBefore - (await bal()), 10n ** 19n);
  assert.equal(await bal2(), 95n * 10n ** 17n);
  assert.equal(await unacc(), 0n);
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [token2.address]), 0n);
});

test('swap pays relayer fee in tokenIn', async () => {
  const r = route('swap', [token.address, token2.address, 10n ** 19n, 10n ** 19n]);
  const rb = await rd(token.address, token.abi, 'balanceOf', [relayer]);
  await doSwap(swapOrder({ routeHash: r.routeHash, relayerFee: 10n ** 17n }), r.data);
  assert.equal((await rd(token.address, token.abi, 'balanceOf', [relayer])) - rb, 10n ** 17n);
  assert.equal(await unacc(), 0n);
});

test('swap refunds unused input (only spent is debited)', async () => {
  const r = route('swapPartial', [token.address, token2.address, 4n * 10n ** 18n, 4n * 10n ** 18n]);
  const before = await bal();
  await doSwap(swapOrder({ routeHash: r.routeHash, minOut: 4n * 10n ** 18n }), r.data);
  assert.equal(before - (await bal()), 4n * 10n ** 18n);
  assert.equal(await unacc(), 0n);
});

test('swap below minOut reverts', async () => {
  const r = route('swap', [token.address, token2.address, 10n ** 19n, 5n * 10n ** 18n]);
  await expectRevert(doSwap(swapOrder({ routeHash: r.routeHash }), r.data), 'SlippageExceeded');
});

test('relayer cannot change the signed route', async () => {
  const good = route('swap', [token.address, token2.address, 10n ** 19n, 10n ** 19n]);
  const evil = route('swap', [token.address, token2.address, 10n ** 19n, 9n * 10n ** 18n]);
  await expectRevert(doSwap(swapOrder({ routeHash: good.routeHash }), evil.data), 'BadRoute');
});

test('swap cannot spend more than amountIn (route reverts, state unchanged)', async () => {
  const r = route('swap', [token.address, token2.address, 2n * 10n ** 19n, 10n ** 19n]);
  const before = await bal();
  await assert.rejects(doSwap(swapOrder({ routeHash: r.routeHash }), r.data));
  assert.equal(await bal(), before);
  assert.equal(await unacc(), 0n);
});

test('swap target cannot be the vault or executor', async () => {
  const data = '0x';
  const rh = (t) => keccak256(encodeAbiParameters(parseAbiParameters('address, bytes'), [t, data]));
  const ex = await rd(vault.address, vault.abi, 'EXECUTOR');
  await expectRevert(doSwap(swapOrder({ routeHash: rh(vault.address) }), data, publicKey, OK, vault.address), 'BadTarget');
  await expectRevert(doSwap(swapOrder({ routeHash: rh(ex) }), data, publicKey, OK, ex), 'BadTarget');
});

test('same token swap reverts', async () => {
  const r = route('swap', [token.address, token2.address, 1n, 1n]);
  await expectRevert(doSwap(swapOrder({ routeHash: r.routeHash, tokenOut: token.address }), r.data), 'SameToken');
});

test('native in: ETH to token', async () => {
  await send(w.user, vault.address, vault.abi, 'deposit', [account, ZERO, parseEther('2')], parseEther('2'));
  const r = route('ethForToken', [token2.address, 3n * 10n ** 18n]);
  const out0 = await bal2();
  await doSwap(swapOrder({ tokenIn: ZERO, amountIn: parseEther('1'), minOut: 3n * 10n ** 18n, routeHash: r.routeHash }), r.data);
  assert.equal((await bal2()) - out0, 3n * 10n ** 18n);
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [ZERO]), 0n);
});

test('native out: token to ETH', async () => {
  const r = route('tokenForEth', [token.address, 10n ** 19n, parseEther('0.5')]);
  const e0 = await rd(vault.address, vault.abi, 'balanceOf', [account, ZERO]);
  await doSwap(swapOrder({ tokenOut: ZERO, minOut: parseEther('0.5'), routeHash: r.routeHash }), r.data);
  assert.equal((await rd(vault.address, vault.abi, 'balanceOf', [account, ZERO])) - e0, parseEther('0.5'));
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [ZERO]), 0n);
  assert.equal(await unacc(), 0n);
});

test('direct native sends are refused', async () => {
  await assert.rejects(w.user.sendTransaction({ to: vault.address, value: 1n, chain: null }));
});
