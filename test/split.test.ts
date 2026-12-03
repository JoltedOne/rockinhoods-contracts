// RockinhoodSplit: ETH sent in is paid straight out by share; a payee that refuses ETH cannot block anybody else and
// is paid later; nothing can change the split; a constructor that does not add up to 10,000 refuses to deploy.
import test from 'node:test';
import assert from 'node:assert/strict';
import { getAddress, type Hex } from 'viem';
import { compile } from './compile.ts';
import { ETH, addr, chain } from './helpers.ts';

const { abi, bytecode } = compile('RockinhoodSplit');
const FUND = addr(0xf1), A = addr(0xa1), B = addr(0xb1), C = addr(0xc1);
const REFUSER = addr(0xdd); // runtime code PUSH1 0 PUSH1 0 REVERT: refuses every call

async function deploy(payees: string[], shares: bigint[]) {
  const c = await chain([FUND]);
  await c.putCode(REFUSER, '0x60006000fd');
  const at = await c.create(FUND, c.deployArgs(bytecode, [{ type: 'address[]' }, { type: 'uint256[]' }], [payees as Hex[], shares]));
  if (!at) return null;
  const h = c.at(abi, at);
  return { ...h, send: (v: bigint) => c.send(FUND, at, v), balance: c.balance, at };
}

test('ETH sent in is paid out by share in the same transaction', async () => {
  const s = (await deploy([A, B, C], [5000n, 3000n, 2000n]))!;
  assert.ok(await s.send(10n * ETH));
  assert.deepEqual([await s.balance(A), await s.balance(B), await s.balance(C)], [5n * ETH, 3n * ETH, 2n * ETH]);
  assert.equal(await s.balance(s.at), 0n, 'nothing left behind');
  assert.ok(await s.send(ETH));
  assert.equal(await s.balance(A), 5n * ETH + ETH / 2n, 'every arrival is split the same way');
});

test('a payee that refuses ETH is skipped, keeps what it is owed, and blocks nobody', async () => {
  const s = (await deploy([A, REFUSER], [6000n, 4000n]))!;
  assert.ok(await s.send(10n * ETH), 'the deposit still lands');
  assert.equal(await s.balance(A), 6n * ETH, 'everybody else is paid');
  assert.equal(await s.read('owed', [getAddress(REFUSER)]), 4n * ETH, 'what the refuser is owed stays here');
  assert.equal((await s.call(FUND, 'release', [getAddress(REFUSER)])).ok, false, 'a release it still refuses reverts');
  assert.ok(await s.send(5n * ETH));
  assert.equal(await s.balance(A), 9n * ETH, "A is never paid out of what the refuser is owed");
});

test('nothing can change the split: no owner, no setter', () => {
  const writes = abi.filter((x) => x.type === 'function' && !['view', 'pure'].includes(x.stateMutability)).map((x) => (x as { name: string }).name).sort();
  assert.deepEqual(writes, ['release', 'releaseAll'], 'the only writes pay payees what they are owed');
  assert.ok(!abi.some((x) => x.type === 'function' && /owner/i.test(x.name)));
});

test('a split that does not add up, names nobody, or names a payee twice refuses to deploy', async () => {
  assert.equal(await deploy([A, B], [5000n, 4999n]), null, 'not 10,000');
  assert.equal(await deploy([], []), null, 'nobody');
  assert.equal(await deploy([A, A], [5000n, 5000n]), null, 'twice');
  assert.equal(await deploy([A, B], [10_000n, 0n]), null, 'a zero share');
  assert.equal(await deploy([A, addr(0)], [5000n, 5000n]), null, 'the zero address');
});
