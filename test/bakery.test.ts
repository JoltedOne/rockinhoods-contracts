// RockinhoodBakery: Fresh Bread reaches the chain only by a withdrawal (once per ledger row, under a daily cap) and
// leaves only by its holder's own deposit; settlement mirrors the soulbound receipts and can never touch Fresh Bread;
// only Fresh Bread transfers; a batch past its limits is refused whole; only the anchorer anchors, once a day; and
// nobody but the owner sets anything.
import test from 'node:test';
import assert from 'node:assert/strict';
import { bytesToHex } from '@ethereumjs/util';
import { decodeEventLog, keccak256, toHex, type Hex } from 'viem';
import { compile } from './compile.ts';
import { addr, chain } from './helpers.ts';

const { abi, bytecode } = compile('RockinhoodBakery');
const OWNER = addr(0xa1), SETTLER = addr(0xa2), ANCHOR = addr(0xa3), ALICE = addr(0xb1), BOB = addr(0xb2);
const ID = { daily: 2n, fresh: 3n, toast: 4n, burnt: 5n, golden: 6n };
const batch = (s: string) => keccak256(toHex(s));
const row = (s: string) => keccak256(toHex(`withdraw:${s}`));

async function deploy(freshPerDay = 1_000n) {
  const c = await chain();
  const at = await c.create(OWNER, c.deployArgs(bytecode,
    [{ type: 'address' }, { type: 'address' }, { type: 'uint96' }, { type: 'string' }, { type: 'string' }, { type: 'uint256' }, { type: 'uint256' }],
    [OWNER, OWNER, 500n, 'https://example.com/bakery/{id}', 'https://example.com/bakery/collection', 10_000n, freshPerDay]));
  assert.ok(at, 'deploys');
  const { call, read } = c.at(abi, at);
  const bal = async (who: string, id: bigint) => (await read('balanceOf', [who, id])) as bigint;
  return { call, read, bal };
}

test('Fresh Bread reaches the chain only by a withdrawal: the settler, once per ledger row, within the day', async () => {
  const { call, bal, read } = await deploy(100n);
  assert.equal((await call(SETTLER, 'withdraw', [row('w1'), ALICE, 10n])).ok, false, 'not a settler yet');
  assert.equal((await call(ALICE, 'setSettler', [SETTLER, true])).ok, false, 'only the owner appoints');
  assert.ok((await call(OWNER, 'setSettler', [SETTLER, true])).ok);
  assert.ok((await call(SETTLER, 'withdraw', [row('w1'), ALICE, 10n])).ok);
  assert.equal(await bal(ALICE, ID.fresh), 10n);
  assert.equal((await call(SETTLER, 'withdraw', [row('w1'), ALICE, 10n])).ok, false, 'a ledger row mints once');
  assert.equal(await read('withdrawn', [row('w1')]), true);
  assert.equal((await call(SETTLER, 'withdraw', [row('w2'), ALICE, 91n])).ok, false, "past the day's cap");
  assert.ok((await call(SETTLER, 'withdraw', [row('w3'), ALICE, 90n])).ok, 'up to it');
  assert.equal(await bal(ALICE, ID.fresh), 100n);
  assert.equal((await call(OWNER, 'setFreshPerDay', [1_000_001n])).ok, false, 'never past the hard maximum');
  await call(OWNER, 'setPaused', [true]);
  assert.equal((await call(SETTLER, 'withdraw', [row('w4'), ALICE, 1n])).ok, false, 'paused');
});

test("settlement can never touch Fresh Bread: no house key can burn Bread in somebody's wallet", async () => {
  const { call, bal } = await deploy();
  await call(OWNER, 'setSettler', [SETTLER, true]);
  await call(SETTLER, 'withdraw', [row('w'), ALICE, 50n]);
  assert.equal((await call(SETTLER, 'settle', [batch('burn'), 0n, [ALICE], [ID.fresh], [-50n]])).ok, false, 'a burn of Fresh Bread');
  assert.equal((await call(SETTLER, 'settle', [batch('mint'), 0n, [ALICE], [ID.fresh], [50n]])).ok, false, 'a mint of Fresh Bread');
  assert.equal(await bal(ALICE, ID.fresh), 50n);
});

test("a deposit is the holder's own burn, and says so in a log", async () => {
  const { call, bal } = await deploy();
  await call(OWNER, 'setSettler', [SETTLER, true]);
  await call(SETTLER, 'withdraw', [row('w'), ALICE, 30n]);
  assert.equal((await call(ALICE, 'deposit', [31n])).ok, false, 'more than held');
  const d = await call(ALICE, 'deposit', [12n]);
  assert.ok(d.ok);
  assert.equal(await bal(ALICE, ID.fresh), 18n);
  const events = d.logs.map(([, topics, data]) => {
    try { return decodeEventLog({ abi, topics: topics.map((t) => bytesToHex(t)) as [Hex, ...Hex[]], data: bytesToHex(data) }); } catch { return null; }
  }).filter(Boolean);
  const dep = events.find((e) => e!.eventName === 'Deposited')!;
  const args = dep.args as unknown as { who: string; amount: bigint };
  assert.deepEqual([args.who.toLowerCase(), args.amount], [ALICE, 12n]);
  assert.equal((await call(BOB, 'deposit', [1n])).ok, false, 'nobody deposits Bread they do not hold');
});

test('settlement mirrors the soulbound receipts, once, and refuses a batch past its limits', async () => {
  const { call, bal } = await deploy();
  await call(OWNER, 'setSettler', [SETTLER, true]);
  assert.ok((await call(SETTLER, 'settle', [batch('b1'), 1n, [ALICE, ALICE, BOB], [ID.toast, ID.golden, ID.daily], [7n, 1n, 3n]])).ok);
  assert.deepEqual([await bal(ALICE, ID.toast), await bal(ALICE, ID.golden), await bal(BOB, ID.daily)], [7n, 1n, 3n]);
  assert.equal((await call(SETTLER, 'settle', [batch('b1'), 1n, [ALICE], [ID.toast], [1n]])).ok, false, 'a batch settles once');
  assert.equal((await call(SETTLER, 'settle', [batch('b2'), 1n, [ALICE], [ID.golden], [4n]])).ok, false, 'more Golden than one cook allows');
  assert.equal((await call(SETTLER, 'settle', [batch('b3'), 0n, [ALICE], [ID.toast], [10_001n]])).ok, false, 'more than the batch ceiling');
  assert.equal((await call(SETTLER, 'settle', [batch('b4'), 0n, [ALICE], [ID.toast], [-8n]])).ok, false, 'burning a receipt that is not there');
  assert.equal((await call(SETTLER, 'settle', [batch('b5'), 0n, [ALICE], [1n], [1n]])).ok, false, 'there is no Ticket token');
  assert.equal((await call(SETTLER, 'settle', [batch('b6'), 0n, [addr(0)], [ID.toast], [1n]])).ok, false, 'nothing is minted to nobody');
  assert.ok((await call(SETTLER, 'settle', [batch('r'), 0n, [ALICE, ALICE], [ID.burnt, ID.toast], [3n, -3n]])).ok, 're-toasting');
  assert.deepEqual([await bal(ALICE, ID.toast), await bal(ALICE, ID.burnt)], [4n, 3n]);
});

test('only Fresh Bread transfers; Daily Bread and every Toast are soulbound', async () => {
  const { call, bal } = await deploy();
  await call(OWNER, 'setSettler', [SETTLER, true]);
  await call(SETTLER, 'withdraw', [row('w'), ALICE, 16n]);
  await call(SETTLER, 'settle', [batch('s'), 1n, [ALICE, ALICE], [ID.daily, ID.toast], [5n, 4n]]);
  assert.ok((await call(ALICE, 'safeTransferFrom', [ALICE, BOB, ID.fresh, 6n, '0x'])).ok);
  assert.deepEqual([await bal(ALICE, ID.fresh), await bal(BOB, ID.fresh)], [10n, 6n]);
  for (const id of [ID.daily, ID.toast]) assert.equal((await call(ALICE, 'safeTransferFrom', [ALICE, BOB, id, 1n, '0x'])).ok, false, `id ${id} is soulbound`);
  assert.equal((await call(BOB, 'safeTransferFrom', [ALICE, BOB, ID.fresh, 1n, '0x'])).ok, false, 'no approval');
  assert.equal((await call(ALICE, 'safeBatchTransferFrom', [ALICE, BOB, [ID.fresh, ID.toast], [1n, 1n], '0x'])).ok, false, 'a batch with a soulbound id reverts whole');
});

test('a day is anchored once, by the anchorer, and the royalty is on Fresh Bread only', async () => {
  const { call, read } = await deploy();
  const root = keccak256(toHex('day root'));
  assert.equal((await call(OWNER, 'anchor', [20_000n, root])).ok, false, 'the owner is not the anchorer');
  await call(OWNER, 'setAnchorer', [ANCHOR, true]);
  assert.ok((await call(ANCHOR, 'anchor', [20_000n, root])).ok);
  assert.equal(await read('dayRoot', [20_000n]), root);
  assert.equal((await call(ANCHOR, 'anchor', [20_000n, keccak256(toHex('another'))])).ok, false, "a day's root is written once");
  const [to, cut] = (await read('royaltyInfo', [ID.fresh, 10_000n])) as [string, bigint];
  assert.deepEqual([to.toLowerCase(), cut], [OWNER, 500n], '5% of a Fresh Bread sale');
  assert.deepEqual(await read('royaltyInfo', [ID.toast, 10_000n]), [addr(0), 0n]);
  assert.equal((await call(OWNER, 'setRoyalty', [OWNER, 1001n])).ok, false, 'never over 10%');
  assert.equal(await read('supportsInterface', ['0xd9b67a26']), true, 'ERC-1155');
});

test('only the owner moves either URI', async () => {
  const { call, read } = await deploy();
  assert.equal(await read('name'), 'Rockinhood Bakery');
  assert.equal((await call(ALICE, 'setContractURI', ['https://evil.example/c'])).ok, false);
  assert.equal((await call(ALICE, 'setURI', ['https://evil.example/{id}'])).ok, false);
  assert.ok((await call(OWNER, 'setContractURI', ['https://example.com/bakery/collection?v=2'])).ok);
  assert.equal(await read('contractURI'), 'https://example.com/bakery/collection?v=2');
});
