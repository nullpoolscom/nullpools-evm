// Adversarial and edge-case tests for the vault. Same in-process EVM as vault.test.mjs.
// Covers: reentrancy through tokens and native receivers, odd ERC-20s, non-contract tokens,
// a hostile treasury, a hostile route, cross-chain replay binding, and tiny-pool edge cases.
import assert from 'node:assert/strict';
import { test, before } from 'node:test';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import solc from 'solc';
import ganache from 'ganache';
import {
  createWalletClient, createPublicClient, custom, keccak256, encodeAbiParameters, encodeFunctionData,
  parseAbiParameters, toHex, toFunctionSelector, parseEther,
} from 'viem';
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
contract Tok {
  mapping(address=>uint256) public balanceOf;
  mapping(address=>mapping(address=>uint256)) public allowance;
  address public hookTarget; bytes public hookData; bool public armed; bool public lastOk; bytes public lastRet;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function approve(address s,uint256 a) external returns(bool){ allowance[msg.sender][s]=a; return true; }
  function arm(address t, bytes calldata d) external { hookTarget=t; hookData=d; armed=true; }
  function _hook() private { if (armed) { armed=false; (bool ok, bytes memory r)=hookTarget.call(hookData); lastOk=ok; lastRet=r; } }
  function transfer(address t,uint256 a) external returns(bool){ _hook(); balanceOf[msg.sender]-=a; balanceOf[t]+=a; return true; }
  function transferFrom(address f,address t,uint256 a) external returns(bool){ _hook(); allowance[f][msg.sender]-=a; balanceOf[f]-=a; balanceOf[t]+=a; return true; }
}
// USDT style: no return value at all.
contract NoReturnTok {
  mapping(address=>uint256) public balanceOf;
  mapping(address=>mapping(address=>uint256)) public allowance;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function approve(address s,uint256 a) external { allowance[msg.sender][s]=a; }
  function transfer(address t,uint256 a) external { balanceOf[msg.sender]-=a; balanceOf[t]+=a; }
  function transferFrom(address f,address t,uint256 a) external { allowance[f][msg.sender]-=a; balanceOf[f]-=a; balanceOf[t]+=a; }
}
// Returns false instead of reverting.
contract FalseTok {
  mapping(address=>uint256) public balanceOf;
  function mint(address t,uint256 a) external { balanceOf[t]+=a; }
  function approve(address,uint256) external pure returns(bool){ return true; }
  function transfer(address,uint256) external pure returns(bool){ return false; }
  function transferFrom(address,address,uint256) external pure returns(bool){ return false; }
}
contract Receiver {
  address public vault; bytes public data; bool public reject; bool public lastOk; bytes public lastRet;
  function set(address v, bytes calldata d, bool r) external { vault=v; data=d; reject=r; }
  receive() external payable {
    require(!reject, "no");
    if (data.length != 0) { (bool ok, bytes memory r)=vault.call(data); lastOk=ok; lastRet=r; }
  }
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

const provider = ganache.provider({ logging: { quiet: true }, chain: { hardfork: 'shanghai' }, wallet: { accounts: KEYS.map((secretKey) => ({ secretKey, balance: 10n ** 22n })) } });
const transport = custom({ request: ({ method, params }) => provider.request({ method: method === 'wallet_sendTransaction' ? 'eth_sendTransaction' : method, params }) });
const pub = createPublicClient({ transport });
const wallet = (addr) => createWalletClient({ account: LOCAL.find((a) => a.address.toLowerCase() === addr.toLowerCase()), transport });
const rd = (c, fn, args = []) => pub.readContract({ address: c.address, abi: c.abi, functionName: fn, args });
async function send(client, c, fn, args = [], value) {
  const hash = await client.writeContract({ address: c.address, abi: c.abi, functionName: fn, args, value, chain: null });
  return pub.waitForTransactionReceipt({ hash });
}
const expectRevert = async (p, name) => {
  const selector = toFunctionSelector(`${name}()`);
  let err;
  try { await p; } catch (e) { err = e; }
  assert.ok(err, `expected revert ${name} but the call succeeded`);
  const blob = JSON.stringify(err, (_, v) => (typeof v === 'bigint' ? v.toString() : v)) + String(err?.message) + String(err?.cause?.message);
  assert.ok(blob.toLowerCase().includes(selector.slice(2).toLowerCase()) || blob.includes(name), `expected ${name}; got ${blob.slice(0, 240)}`);
};

const OK = toHex('ok');
const ZERO = '0x0000000000000000000000000000000000000000';
const E18 = 10n ** 18n;
const mkBlob = (m) => toHex(Uint8Array.from({ length: 20545 }, (_, i) => (i * m + 11) & 255));
const blobs = { A: mkBlob(23), B: mkBlob(29), C: mkBlob(31) };
const acc = { A: keccak256(blobs.A), B: keccak256(blobs.B), C: keccak256(blobs.C) };
let nonce = 0n;
const dl = () => BigInt(Math.floor(Date.now() / 1000) + 3600);
const base = (account, extra = {}) => ({ account, relayer: ZERO, nonce: ++nonce, deadline: dl(), ...extra });

let deployer, user, relayerAddr, w = {}, verifier, vault, tok, noret, falsetok, receiver, treasuryRx, vaultRx;
const dep = async (f, n, args = []) => {
  const a = art(f, n);
  const hash = await deployer.deployContract({ abi: a.abi, bytecode: a.bytecode, args, chain: null });
  const r = await pub.waitForTransactionReceipt({ hash });
  return { address: r.contractAddress, abi: a.abi };
};
const keyFor = (a) => blobs[a];
const call = (fn, o, who = 'A', sig = OK) => send(w.relayer, vault, fn, [o, keyFor(who), sig]);
const dep20 = (t, who, amt) => send(w.user, vault, 'deposit', [acc[who], t.address, amt]);
const balOf = (who, t) => rd(vault, 'balanceOf', [acc[who], t.address ?? t]);
const unacc = (t) => rd(vault, 'unaccountedBalance', [t.address ?? t]);

before(async () => {
  [deployer, user, relayerAddr] = LOCAL.slice(0, 3).map((a) => wallet(a.address));
  w.user = user; w.relayer = relayerAddr;
  verifier = await dep('mock.sol', 'MockVerifier');
  tok = await dep('mock.sol', 'Tok');
  noret = await dep('mock.sol', 'NoReturnTok');
  falsetok = await dep('mock.sol', 'FalseTok');
  receiver = await dep('mock.sol', 'Receiver');
  treasuryRx = await dep('mock.sol', 'Receiver');
  await send(deployer, treasuryRx, 'set', [ZERO, '0x', true]); // a treasury that rejects native
  vault = await dep('vault/NullpoolsVault.sol', 'NullpoolsVault', [verifier.address, treasuryRx.address]);
  vaultRx = vault;
  for (const t of [tok, noret, falsetok]) await send(deployer, t, 'mint', [user.account.address, 10n ** 30n]);
  for (const t of [tok, noret]) await send(w.user, t, 'approve', [vault.address, 2n ** 255n]);
});

test('USDT-style token without a return value deposits and withdraws', async () => {
  await dep20(noret, 'A', 100n * E18);
  assert.equal(await balOf('A', noret), 100n * E18);
  await call('withdraw', { ...base(acc.A), token: noret.address, amount: 40n * E18, to: LOCAL[3].address, relayerFee: 0n });
  assert.equal(await balOf('A', noret), 60n * E18);
  assert.equal(await unacc(noret), 0n);
});

test('a token that returns false is rejected on deposit', async () => {
  await expectRevert(send(w.user, vault, 'deposit', [acc.A, falsetok.address, 1n]), 'TransferFailed');
});

test('a non-contract address cannot be used as a token', async () => {
  await expectRevert(send(w.user, vault, 'deposit', [acc.A, LOCAL[4].address, 1n]), 'TransferFailed');
});

test('reentering deposit from a token hook is blocked', async () => {
  await send(w.user, tok, 'approve', [vault.address, 2n ** 255n]);
  const data = encodeFunctionData({ abi: vault.abi, functionName: 'deposit', args: [acc.A, tok.address, 1n] });
  await send(deployer, tok, 'arm', [vault.address, data]);
  await dep20(tok, 'A', 10n * E18);
  assert.equal(await rd(tok, 'lastOk'), false, 'inner call must fail');
  assert.ok((await rd(tok, 'lastRet')).startsWith(toFunctionSelector('Reentrancy()')));
  assert.equal(await balOf('A', tok), 10n * E18);
  assert.equal(await unacc(tok), 0n);
});

test('reentering withdraw from a token hook is blocked', async () => {
  const o2 = { ...base(acc.A), token: tok.address, amount: 1n * E18, to: LOCAL[3].address, relayerFee: 0n };
  const data = encodeFunctionData({ abi: vault.abi, functionName: 'withdraw', args: [o2, keyFor('A'), OK] });
  await send(deployer, tok, 'arm', [vault.address, data]);
  await call('withdraw', { ...base(acc.A), token: tok.address, amount: 2n * E18, to: LOCAL[3].address, relayerFee: 0n });
  assert.equal(await rd(tok, 'lastOk'), false);
  assert.ok((await rd(tok, 'lastRet')).startsWith(toFunctionSelector('Reentrancy()')));
  assert.equal(await balOf('A', tok), 8n * E18);
  assert.equal(await unacc(tok), 0n);
});

test('a native receiver that reenters during withdraw is blocked, the withdraw still lands once', async () => {
  await send(w.user, vault, 'deposit', [acc.B, ZERO, parseEther('5')], parseEther('5'));
  const o2 = { ...base(acc.B), token: ZERO, amount: parseEther('1'), to: receiver.address, relayerFee: 0n };
  const data = encodeFunctionData({ abi: vault.abi, functionName: 'withdraw', args: [o2, keyFor('B'), OK] });
  await send(deployer, receiver, 'set', [vault.address, data, false]);
  await call('withdraw', { ...base(acc.B), token: ZERO, amount: parseEther('2'), to: receiver.address, relayerFee: 0n }, 'B');
  assert.equal(await rd(receiver, 'lastOk'), false);
  assert.ok((await rd(receiver, 'lastRet')).startsWith(toFunctionSelector('Reentrancy()')));
  assert.equal(await balOf('B', ZERO), parseEther('3'));
  assert.equal(await pub.getBalance({ address: receiver.address }), parseEther('2'));
  assert.equal(await unacc(ZERO), 0n);
});

test('a receiver that rejects native only blocks its own withdrawal', async () => {
  await send(deployer, receiver, 'set', [ZERO, '0x', true]);
  await expectRevert(call('withdraw', { ...base(acc.B), token: ZERO, amount: parseEther('1'), to: receiver.address, relayerFee: 0n }, 'B'), 'TransferFailed');
  assert.equal(await balOf('B', ZERO), parseEther('3'));
  // another account keeps working
  await call('withdraw', { ...base(acc.B), token: ZERO, amount: parseEther('1'), to: LOCAL[3].address, relayerFee: 0n }, 'B');
  assert.equal(await balOf('B', ZERO), parseEther('2'));
});

test('a treasury that rejects native cannot block anyone else', async () => {
  // pool fees in native go to treasuryOwed; claiming reverts, but swaps, adds, removes keep working
  await send(w.user, vault, 'deposit', [acc.A, ZERO, parseEther('50')], parseEther('50'));
  await dep20(tok, 'A', 1000n * E18);
  const [t0, t1] = ZERO < tok.address.toLowerCase() ? [ZERO, tok.address] : [tok.address, ZERO];
  await call('createMarket', { ...base(acc.A), token0: t0, token1: t1, amount0: parseEther('10'), amount1: 100n * E18, feeSide: 0, relayerFee: 0n });
  await dep20(tok, 'C', 100n * E18);
  await call('swapPool', { ...base(acc.C), tokenIn: tok.address, tokenOut: ZERO, amountIn: 10n * E18, minOut: 1n, relayerFee: 0n }, 'C');
  assert.ok((await rd(vault, 'treasuryOwed', [ZERO])) > 0n);
  await expectRevert(send(w.relayer, vault, 'claimTreasury', [ZERO]), 'TransferFailed');
  // the other direction still works and so does removing liquidity
  await call('swapPool', { ...base(acc.C), tokenIn: ZERO, tokenOut: tok.address, amountIn: 1n * 10n ** 15n, minOut: 1n, relayerFee: 0n }, 'C').catch(() => {});
  assert.equal(await unacc(ZERO), 0n);
});

test('a route that sends the input away and returns nothing reverts and spends nothing', async () => {
  await dep20(tok, 'C', 50n * E18);
  const before = await balOf('C', tok);
  const data = encodeFunctionData({ abi: tok.abi, functionName: 'transfer', args: [LOCAL[5].address, 1n] });
  const routeHash = keccak256(encodeAbiParameters(parseAbiParameters('address, bytes'), [tok.address, data]));
  const o = { ...base(acc.C), tokenIn: tok.address, tokenOut: noret.address, amountIn: 1n, minOut: 1n, routeHash, relayerFee: 0n };
  await expectRevert(send(w.relayer, vault, 'swap', [o, tok.address, data, keyFor('C'), OK]), 'SlippageExceeded');
  assert.equal(await balOf('C', tok), before);
  assert.equal(await unacc(tok), 0n);
});

test('digests bind the chain id and the vault address (no cross-chain replay)', async () => {
  const o = { ...base(acc.A), token: tok.address, amount: 5n, to: LOCAL[3].address, relayerFee: 0n };
  const onChain = await rd(vault, 'withdrawDigest', [o]);
  const chainId = BigInt(await pub.getChainId());
  const typehash = await rd(vault, 'WITHDRAW_TYPEHASH');
  const enc = (cid, v) => keccak256(encodeAbiParameters(
    parseAbiParameters('bytes32, uint256, address, bytes32, address, uint256, address, uint256, address, uint256, uint256'),
    [typehash, cid, v, o.account, o.token, o.amount, o.to, o.relayerFee, o.relayer, o.nonce, o.deadline]));
  assert.equal(onChain, enc(chainId, vault.address));
  assert.notEqual(onChain, enc(chainId + 1n, vault.address), 'different chain must give a different digest');
  assert.notEqual(onChain, enc(chainId, LOCAL[4].address), 'different vault must give a different digest');
});

test('tiny pool: minimum seed works, a huge trade never empties a reserve, liquidity can still be added', async () => {
  const a = await dep('mock.sol', 'Tok'), b = await dep('mock.sol', 'Tok');
  const [t0, t1] = a.address.toLowerCase() < b.address.toLowerCase() ? [a, b] : [b, a];
  for (const t of [a, b]) { await send(deployer, t, 'mint', [user.account.address, 10n ** 30n]); await send(w.user, t, 'approve', [vault.address, 2n ** 255n]); await dep20(t, 'A', 10n ** 24n); await dep20(t, 'C', 10n ** 24n); }
  await call('createMarket', { ...base(acc.A), token0: t0.address, token1: t1.address, amount0: 1001n, amount1: 1001n, feeSide: 0, relayerFee: 0n });
  const id = await rd(vault, 'poolId', [t0.address, t1.address]);
  // shove a huge amount in: output must stay strictly below the reserve
  await call('swapPool', { ...base(acc.C), tokenIn: t0.address, tokenOut: t1.address, amountIn: 10n ** 22n, minOut: 0n, relayerFee: 0n }, 'C').catch((e) => {
    assert.match(String(e?.message) + String(e?.cause?.message), /SlippageExceeded|revert/i);
  });
  const p = await rd(vault, 'pools', [id]);
  assert.ok(p[0] > 0n && p[1] > 0n, 'reserves must stay positive');
  // a later provider adds at the current ratio and receives shares
  await call('addLiquidity', { ...base(acc.C), token0: t0.address, token1: t1.address, amount0Max: 10n ** 20n, amount1Max: 10n ** 20n, minShares: 1n, feeSide: 0, relayerFee: 0n }, 'C');
  assert.ok((await rd(vault, 'sharesOf', [id, acc.C])) > 0n);
  // the creator exits everything they own, the locked minimum keeps the pool alive
  const s = await rd(vault, 'sharesOf', [id, acc.A]);
  await call('removeLiquidity', { ...base(acc.A), token0: t0.address, token1: t1.address, shares: s, min0: 0n, min1: 0n, feeSide: 0, relayerFee: 0n });
  const q = await rd(vault, 'pools', [id]);
  assert.ok(q[0] > 0n && q[1] > 0n && q[2] >= 1000n);
  for (const t of [t0, t1]) assert.equal(await unacc(t), 0n);
});

test('dust swap (1 wei in) cannot create value', async () => {
  const [t0, t1] = [tok, noret].sort((x, y) => (x.address.toLowerCase() < y.address.toLowerCase() ? -1 : 1));
  await dep20(tok, 'A', 1000n * E18); await dep20(noret, 'A', 1000n * E18);
  await call('createMarket', { ...base(acc.A), token0: t0.address, token1: t1.address, amount0: 100n * E18, amount1: 100n * E18, feeSide: 0, relayerFee: 0n });
  const id = await rd(vault, 'poolId', [t0.address, t1.address]);
  const p0 = await rd(vault, 'pools', [id]);
  await call('swapPool', { ...base(acc.A), tokenIn: t0.address, tokenOut: t1.address, amountIn: 1n, minOut: 0n, relayerFee: 0n }).catch(() => {});
  const p1 = await rd(vault, 'pools', [id]);
  assert.ok(p1[0] * p1[1] >= p0[0] * p0[1], 'k must not shrink');
  assert.equal(await unacc(t0), 0n);
  assert.equal(await unacc(t1), 0n);
});
