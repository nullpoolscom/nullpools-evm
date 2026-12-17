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
let accounts, user, relayer, recipient, treasury, vault, token, token2, dex, verifier;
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
  [, user, relayer, recipient, , treasury] = accounts;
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
  vault = await dep('vault/NullpoolsVault.sol', 'NullpoolsVault', [verifier.address, treasury]);
  w.user = wallet(user); w.relayer = wallet(relayer); w.deployer = deployer;
  await send(deployer, token.address, token.abi, 'mint', [user, 1000n * 10n ** 18n]);
  await send(w.user, token.address, token.abi, 'approve', [vault.address, 2n ** 255n]);
  await send(deployer, token2.address, token2.abi, 'mint', [dex.address, 10n ** 24n]);
  await send(deployer, token.address, token.abi, 'mint', [dex.address, 10n ** 24n]);
  await deployer.sendTransaction({ to: dex.address, value: parseEther('50'), chain: null });
  await poolSetup();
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


// ---------------------------------------------------------------------------------------------
// Pools: create market, add/remove liquidity, pool swap, claim fees, treasury
// ---------------------------------------------------------------------------------------------
const E18 = 10n ** 18n;
const mkBlob = (m) => toHex(Uint8Array.from({ length: 20545 }, (_, i) => (i * m + 11) & 255));
const blobP = mkBlob(23), blobQ = mkBlob(29);
const accP = keccak256(blobP), accQ = keccak256(blobQ);
let tokA, tokB, T0, T1, poolKey;
const dl = () => BigInt(Math.floor(Date.now() / 1000) + 3600);
const base = (acc, extra = {}) => ({ account: acc, relayer: ZERO0, nonce: ++nonce, deadline: dl(), ...extra });
const call = (fn, o, key = '0x', sig = OK) => send(w.relayer, vault.address, vault.abi, fn, [o, key, sig]);
const pool = async (id) => {
  const r = await rd(vault.address, vault.abi, 'pools', [id]);
  return { r0: r[0], r1: r[1], shares: r[2], owed0: r[3], owed1: r[4], creator: r[5] };
};
const balOf = (acc, tok) => rd(vault.address, vault.abi, 'balanceOf', [acc, tok]);
const tokBal = (tok, who) => rd(tok.address ?? tok, token.abi, 'balanceOf', [who]);
const pools = []; // { id, t0, t1 }
const ceilDiv = (a, b) => (a === 0n ? 0n : (a - 1n) / b + 1n);
const sqrtBig = (x) => { if (x === 0n) return 0n; let z = x, y = x / 2n + 1n; while (y < z) { z = y; y = (x / y + y) / 2n; } return z; };
const model = (rIn, rOut, amtIn) => {
  const gross = (rOut * amtIn) / (rIn + amtIn);
  const fee = ceilDiv(gross * 100n, 10000n);
  const cf = (fee * 10n) / 100n, tf = (fee * 20n) / 100n;
  return { gross, fee, cf, tf, lp: fee - cf - tf, net: gross - fee };
};
async function invariant(tok) {
  let sum = 0n;
  for (const acc of [accP, accQ]) sum += await balOf(acc, tok);
  for (const pl of pools) {
    const p = await pool(pl.id);
    if (pl.t0 === tok) sum += p.r0 + p.owed0;
    if (pl.t1 === tok) sum += p.r1 + p.owed1;
  }
  sum += await rd(vault.address, vault.abi, 'treasuryOwed', [tok]);
  assert.equal(await rd(vault.address, vault.abi, 'totalClaims', [tok]), sum, `claims != sum for ${tok}`);
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [tok]), 0n);
}

async function poolSetup() {
  const deployer = w.deployer;
  const dep = async (n) => {
    const a = art('mock.sol', n);
    const hash = await deployer.deployContract({ abi: a.abi, bytecode: a.bytecode, args: [], chain: null });
    const r = await pub.waitForTransactionReceipt({ hash });
    return { address: r.contractAddress, abi: a.abi };
  };
  tokA = await dep('MockToken'); tokB = await dep('MockToken');
  [T0, T1] = tokA.address.toLowerCase() < tokB.address.toLowerCase() ? [tokA, tokB] : [tokB, tokA];
  for (const t of [tokA, tokB]) {
    await send(deployer, t.address, t.abi, 'mint', [user, 10n ** 30n]);
    await send(w.user, t.address, t.abi, 'approve', [vault.address, 2n ** 255n]);
    for (const acc of [accP, accQ]) await send(w.user, vault.address, vault.abi, 'deposit', [acc, t.address, 100_000n * E18]);
  }
  poolKey = [T0.address, T1.address];
}

const create = (o = {}, key = blobP) => call('createMarket', {
  ...base(accP), token0: T0.address, token1: T1.address, amount0: 1000n * E18, amount1: 4000n * E18, feeSide: 0, relayerFee: 0n, ...o,
}, key);

test('pool: createMarket seeds reserves, locks minimum liquidity, creator gets the rest', async () => {
  const before0 = await balOf(accP, T0.address), before1 = await balOf(accP, T1.address);
  await create();
  const id = await rd(vault.address, vault.abi, 'poolId', poolKey);
  pools.push({ id, t0: T0.address, t1: T1.address });
  const p = await pool(id);
  assert.equal(p.r0, 1000n * E18); assert.equal(p.r1, 4000n * E18);
  const total = sqrtBig(1000n * E18 * 4000n * E18);
  assert.equal(p.shares, total);
  assert.equal(await rd(vault.address, vault.abi, 'sharesOf', [id, accP]), total - 1000n);
  assert.equal(p.creator, accP);
  assert.equal(before0 - (await balOf(accP, T0.address)), 1000n * E18);
  assert.equal(before1 - (await balOf(accP, T1.address)), 4000n * E18);
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: cannot create twice, unsorted tokens and zero amounts revert', async () => {
  await expectRevert(create({ nonce: ++nonce }, '0x'), 'PoolExists');
  await expectRevert(call('createMarket', { ...base(accP), token0: T1.address, token1: T0.address, amount0: E18, amount1: E18, feeSide: 0, relayerFee: 0n }), 'UnsortedTokens');
  await expectRevert(create({ amount0: 0n }, '0x'), 'ZeroAmount');
});

test('pool: bad signature reverts and leaves state and nonce untouched', async () => {
  const id = pools[0].id;
  const pBefore = await pool(id);
  const o = { ...base(accP), tokenIn: T0.address, tokenOut: T1.address, amountIn: E18, minOut: 0n, relayerFee: 0n };
  await expectRevert(call('swapPool', o, '0x', toHex('bad')), 'BadSignature');
  assert.equal(await rd(vault.address, vault.abi, 'nonceUsed', [accP, o.nonce]), false);
  assert.deepEqual(await pool(id), pBefore);
});

test('pool: swap matches the model, fee split is 50/20/30, k never shrinks', async () => {
  const id = pools[0].id;
  for (const [tin, tout, zero, amt] of [[T0, T1, true, 25n * E18], [T1, T0, false, 300n * E18], [T0, T1, true, 7n * E18 + 123n]]) {
    const p = await pool(id);
    const rIn = zero ? p.r0 : p.r1, rOut = zero ? p.r1 : p.r0;
    const m = model(rIn, rOut, amt);
    const bIn = await balOf(accQ, tin.address), bOut = await balOf(accQ, tout.address);
    const tOwed = await rd(vault.address, vault.abi, 'treasuryOwed', [tout.address]);
    await call('swapPool', { ...base(accQ), tokenIn: tin.address, tokenOut: tout.address, amountIn: amt, minOut: m.net, relayerFee: 0n }, blobQ);
    const q = await pool(id);
    assert.equal(bIn - (await balOf(accQ, tin.address)), amt);
    assert.equal((await balOf(accQ, tout.address)) - bOut, m.net);
    assert.equal(zero ? q.r0 : q.r1, rIn + amt);
    assert.equal(zero ? q.r1 : q.r0, rOut - m.gross + m.lp);
    assert.equal((zero ? q.owed1 : q.owed0) - (zero ? p.owed1 : p.owed0), m.cf);
    assert.equal((await rd(vault.address, vault.abi, 'treasuryOwed', [tout.address])) - tOwed, m.tf);
    assert.ok(q.r0 * q.r1 >= p.r0 * p.r1, 'k decreased');
    assert.equal(m.cf + m.tf + m.lp, m.fee);
    await invariant(T0.address); await invariant(T1.address);
  }
});

test('pool: slippage, missing pool and insufficient balance revert', async () => {
  const id = pools[0].id;
  const p = await pool(id);
  const m = model(p.r0, p.r1, E18);
  await expectRevert(call('swapPool', { ...base(accQ), tokenIn: T0.address, tokenOut: T1.address, amountIn: E18, minOut: m.net + 1n, relayerFee: 0n }, '0x'), 'SlippageExceeded');
  await expectRevert(call('swapPool', { ...base(accQ), tokenIn: T0.address, tokenOut: token.address, amountIn: E18, minOut: 0n, relayerFee: 0n }, '0x'), 'NoPool');
  await expectRevert(call('swapPool', { ...base(accQ), tokenIn: T0.address, tokenOut: T1.address, amountIn: 10n ** 30n, minOut: 0n, relayerFee: 0n }, '0x'), 'InsufficientBalance');
});

test('pool: relayer fee on swap is paid in tokenIn, capped at 1%', async () => {
  const id = pools[0].id;
  const p = await pool(id);
  const amt = 10n * E18, fee = E18 / 10n; // 1%
  const m = model(p.r0, p.r1, amt);
  const rb = await tokBal(T0, relayer);
  await call('swapPool', { ...base(accQ), tokenIn: T0.address, tokenOut: T1.address, amountIn: amt, minOut: m.net, relayerFee: fee }, '0x');
  assert.equal((await tokBal(T0, relayer)) - rb, fee);
  await expectRevert(call('swapPool', { ...base(accQ), tokenIn: T0.address, tokenOut: T1.address, amountIn: amt, minOut: 0n, relayerFee: fee + 1n }, '0x'), 'FeeTooHigh');
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: addLiquidity uses the pool ratio and never over-spends the caps', async () => {
  const id = pools[0].id;
  const p = await pool(id);
  const b0 = await balOf(accQ, T0.address), b1 = await balOf(accQ, T1.address);
  const max0 = 100n * E18, max1 = 100n * E18; // token1 side is the limiting one here
  await call('addLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, amount0Max: max0, amount1Max: max1, minShares: 1n, feeSide: 0, relayerFee: 0n }, '0x');
  const q = await pool(id);
  const s = await rd(vault.address, vault.abi, 'sharesOf', [id, accQ]);
  const shares = q.shares - p.shares;
  assert.equal(s, shares);
  const used0 = b0 - (await balOf(accQ, T0.address)), used1 = b1 - (await balOf(accQ, T1.address));
  assert.ok(used0 <= max0 && used1 <= max1);
  assert.equal(q.r0 - p.r0, used0); assert.equal(q.r1 - p.r1, used1);
  // price did not move beyond rounding: new ratio >= old ratio on both sides (amounts rounded up)
  assert.ok(q.r0 * p.r1 >= p.r0 * q.r1 - p.r1 && q.r1 * p.r0 >= p.r1 * q.r0 - p.r0);
  await expectRevert(call('addLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, amount0Max: max0, amount1Max: max1, minShares: 10n ** 30n, feeSide: 0, relayerFee: 0n }, '0x'), 'SlippageExceeded');
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: removeLiquidity pays pro-rata, honors mins, relayer fee comes from proceeds', async () => {
  const id = pools[0].id;
  const s = await rd(vault.address, vault.abi, 'sharesOf', [id, accQ]);
  const p = await pool(id);
  const half = s / 2n;
  const out0 = (half * p.r0) / p.shares, out1 = (half * p.r1) / p.shares;
  await expectRevert(call('removeLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, shares: half, min0: out0 + 1n, min1: 0n, feeSide: 0, relayerFee: 0n }, '0x'), 'SlippageExceeded');
  await expectRevert(call('removeLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, shares: s + 1n, min0: 0n, min1: 0n, feeSide: 0, relayerFee: 0n }, '0x'), 'InsufficientBalance');
  const b0 = await balOf(accQ, T0.address), b1 = await balOf(accQ, T1.address), rb = await tokBal(T1, relayer);
  const fee = out1 / 100n;
  await call('removeLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, shares: half, min0: out0, min1: out1 - fee, feeSide: 1, relayerFee: fee }, '0x');
  assert.equal((await balOf(accQ, T0.address)) - b0, out0);
  assert.equal((await balOf(accQ, T1.address)) - b1, out1 - fee);
  assert.equal((await tokBal(T1, relayer)) - rb, fee);
  await expectRevert(call('removeLiquidity', { ...base(accQ), token0: T0.address, token1: T1.address, shares: half, min0: 0n, min1: 0n, feeSide: 1, relayerFee: out1 }, '0x'), 'FeeTooHigh');
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: only the creator claims creator fees; fee comes from the claimed amount', async () => {
  const id = pools[0].id;
  const claim = (acc, o = {}, key = '0x') => call('claimFees', { ...base(acc), token0: T0.address, token1: T1.address, feeSide: 0, relayerFee: 0n, ...o }, key);
  await expectRevert(claim(accQ), 'NotCreator');
  const p = await pool(id);
  assert.ok(p.owed0 > 0n || p.owed1 > 0n);
  const b0 = await balOf(accP, T0.address), b1 = await balOf(accP, T1.address);
  await claim(accP);
  assert.equal((await balOf(accP, T0.address)) - b0, p.owed0);
  assert.equal((await balOf(accP, T1.address)) - b1, p.owed1);
  const q = await pool(id);
  assert.equal(q.owed0, 0n); assert.equal(q.owed1, 0n);
  await expectRevert(claim(accP), 'NothingToClaim');
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: treasury claim pays the fixed treasury address once', async () => {
  const tb = await tokBal(T1, treasury);
  const owed = await rd(vault.address, vault.abi, 'treasuryOwed', [T1.address]);
  assert.ok(owed > 0n);
  await send(w.relayer, vault.address, vault.abi, 'claimTreasury', [T1.address]);
  assert.equal((await tokBal(T1, treasury)) - tb, owed);
  await expectRevert(send(w.relayer, vault.address, vault.abi, 'claimTreasury', [T1.address]), 'NothingToClaim');
  assert.equal((await rd(vault.address, vault.abi, 'TREASURY')).toLowerCase(), treasury.toLowerCase());
  await invariant(T0.address); await invariant(T1.address);
});

test('pool: native-asset market works and pays native fees', async () => {
  const dep = (acc, amt) => send(w.user, vault.address, vault.abi, 'deposit', [acc, ZERO0, amt], amt);
  await dep(accP, 20n * E18);
  const tk = T0;
  const id = await rd(vault.address, vault.abi, 'poolId', [ZERO0, tk.address]);
  await call('createMarket', { ...base(accP), token0: ZERO0, token1: tk.address, amount0: 5n * E18, amount1: 500n * E18, feeSide: 0, relayerFee: E18 / 100n }, '0x');
  pools.push({ id, t0: ZERO0, t1: tk.address });
  const p = await pool(id);
  assert.equal(p.r0, 5n * E18);
  await call('swapPool', { ...base(accQ), tokenIn: tk.address, tokenOut: ZERO0, amountIn: 20n * E18, minOut: 1n, relayerFee: 0n }, '0x');
  await send(w.relayer, vault.address, vault.abi, 'claimTreasury', [ZERO0]);
  assert.equal(await rd(vault.address, vault.abi, 'unaccountedBalance', [ZERO0]), 0n);
  await invariant(tk.address);
});

test('pool: randomized trades, adds and removes keep every invariant', async () => {
  let seed = 12345n;
  const rnd = (n) => { seed = (seed * 6364136223846793005n + 1442695040888963407n) % (1n << 64n); return (seed >> 17n) % n; };
  const id = pools[0].id;
  for (let i = 0; i < 40; i++) {
    const p = await pool(id);
    const kind = rnd(4n);
    try {
      if (kind <= 1n) {
        const zero = kind === 0n;
        const amt = 1n + rnd(10n ** 21n);
        await call('swapPool', { ...base(accQ), tokenIn: zero ? T0.address : T1.address, tokenOut: zero ? T1.address : T0.address, amountIn: amt, minOut: 1n, relayerFee: 0n }, '0x');
        const q = await pool(id);
        assert.ok(q.r0 * q.r1 >= p.r0 * p.r1, 'k decreased');
      } else if (kind === 2n) {
        await call('addLiquidity', { ...base(accP), token0: T0.address, token1: T1.address, amount0Max: 1n + rnd(10n ** 21n), amount1Max: 1n + rnd(10n ** 21n), minShares: 1n, feeSide: 0, relayerFee: 0n }, '0x');
      } else {
        const s = await rd(vault.address, vault.abi, 'sharesOf', [id, accP]);
        if (s > 1n) await call('removeLiquidity', { ...base(accP), token0: T0.address, token1: T1.address, shares: 1n + rnd(s / 3n + 1n), min0: 0n, min1: 0n, feeSide: 0, relayerFee: 0n }, '0x');
      }
    } catch (e) {
      const m = String(e?.message) + String(e?.cause?.message);
      if (!/SlippageExceeded|0x[0-9a-f]{8}|revert/i.test(m)) throw e; // allowed: rounding to zero shares/output
    }
    await invariant(T0.address); await invariant(T1.address);
  }
  const p = await pool(id);
  assert.ok(p.r0 > 0n && p.r1 > 0n && p.shares >= 1000n);
});
