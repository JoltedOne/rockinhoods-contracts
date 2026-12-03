// RockinhoodHeist, run against the real RockinhoodCards: weights are set and locked before any heist; a burned card
// is credited at the weight the CARD CONTRACT says it has, a 1st Edition double; a sealed pack, a stranger's call or a
// burn outside a running heist is refused; nothing ever moves a card back out; and a finished heist pays every burner
// pool x their weight / everybody's, once each, with an empty round's pool rolled into the next.
import test from 'node:test';
import assert from 'node:assert/strict';
import type { Hex } from 'viem';
import { compile } from './compile.ts';
import { ETH, addr, chain, packCommit } from './helpers.ts';

const cardsArt = compile('RockinhoodCards'), heistArt = compile('RockinhoodHeist');
const OWNER = addr(0xa1), ALICE = addr(0xa5), BOB = addr(0xb2), EVE = addr(0xe5);
const SALT = ('0x' + '11'.repeat(32)) as Hex;
const DAY = 86_400n, T0 = 1_800_000_000n;
const CARD = (pack: bigint) => pack + 1200n;

// A small stand-in for the real design table: a design's slug and its tier weight (Common 1 ... Unique 100).
const DESIGNS: Record<string, bigint> = { 'banana-peel': 1n, 'paper-bag': 1n, lockpick: 3n, 'ripe-banana': 8n, 'golden-apple': 25n, 'diamond-duffel': 100n };
const weightOf = (key: string) => { const [, slug, n] = /^(.+)-(\d+)$/.exec(key)!; return DESIGNS[slug] * (n === '1' ? 2n : 1n); };
const share = (pool: bigint, w: bigint, total: bigint) => (pool * w) / total;

async function world() {
  const c = await chain([OWNER, ALICE, BOB, EVE]);
  c.setTime(T0);
  const cardsAt = (await c.create(OWNER, c.deployArgs(cardsArt.bytecode,
    [{ type: 'address' }, { type: 'address' }, { type: 'uint96' }, { type: 'string' }, { type: 'string' }],
    [OWNER, OWNER, 500n, 'https://example.com/cards/', 'https://example.com/cards/collection'])))!;
  const heistAt = (await c.create(OWNER, c.deployArgs(heistArt.bytecode, [{ type: 'address' }, { type: 'address' }], [OWNER, cardsAt])))!;
  assert.ok(cardsAt && heistAt, 'both deploy');
  const cards = c.at(cardsArt.abi, cardsAt), heist = c.at(heistArt.abi, heistAt);
  assert.ok((await cards.call(OWNER, 'setMinter', [OWNER, true])).ok);
  let next = 1n;
  // a card in a wallet: minted sealed, opened by its holder, revealed as what it was sealed as
  const give = async (to: string, key: string) => {
    const id = next++;
    assert.ok((await cards.call(OWNER, 'mint', [id, [to], [packCommit(id, key, SALT)]])).ok, `mint ${key}`);
    assert.ok((await cards.call(to, 'open', [id])).ok);
    assert.ok((await cards.call(OWNER, 'reveal', [id, key, SALT])).ok);
    return CARD(id);
  };
  return { c, cards, heist, give, heistAt };
}

const slugs = Object.keys(DESIGNS);
async function lock(w: Awaited<ReturnType<typeof world>>) {
  assert.ok((await w.heist.call(OWNER, 'setWeights', [slugs, slugs.map((s) => DESIGNS[s])])).ok, 'weights set');
  assert.ok((await w.heist.call(OWNER, 'lockWeights')).ok);
}

test('the weights are set by the owner and locked before any heist; after that nobody can change them', async () => {
  const w = await world();
  assert.equal((await w.heist.call(EVE, 'setWeights', [slugs, slugs.map((s) => DESIGNS[s])])).ok, false, 'only the owner');
  assert.equal((await w.heist.call(OWNER, 'startRound', [T0 + 7n * DAY])).ok, false, 'no heist before the weights are locked');
  assert.equal((await w.heist.call(OWNER, 'setWeights', [['banana-peel'], [0n]])).ok, false, 'a weight of zero is refused');
  await lock(w);
  assert.equal((await w.heist.call(OWNER, 'setWeights', [['banana-peel'], [500n]])).ok, false, 'locked for good');
  assert.equal((await w.heist.call(OWNER, 'lockWeights')).ok, false);
  assert.equal(await w.heist.read('weightsLocked'), true);
});

test('a burned card counts for the weight the card contract says it has; a 1st Edition double; and it never leaves', async () => {
  const w = await world();
  await lock(w);
  const common = await w.give(ALICE, 'banana-peel-57'), rare = await w.give(ALICE, 'ripe-banana-4');
  const unique = await w.give(BOB, 'diamond-duffel-1'), firstEd = await w.give(BOB, 'paper-bag-1');
  for (const [id, key] of [[common, 'banana-peel-57'], [rare, 'ripe-banana-4'], [unique, 'diamond-duffel-1'], [firstEd, 'paper-bag-1']] as const)
    assert.equal(await w.heist.read('weightOfCard', [id]), weightOf(key), key);

  assert.ok((await w.cards.call(ALICE, 'setApprovalForAll', [w.heistAt, true])).ok);
  assert.equal((await w.heist.call(ALICE, 'burn', [[common]])).ok, false, 'no heist running: nothing burns');
  assert.equal((await w.heist.call(EVE, 'startRound', [T0 + 7n * DAY])).ok, false, 'only the owner starts a heist');
  assert.ok((await w.heist.call(OWNER, 'startRound', [T0 + 7n * DAY], 3n * ETH)).ok, 'started with 3 ETH in the pool');
  assert.equal(await w.heist.read('openRound'), 1n);

  assert.ok((await w.heist.call(ALICE, 'burn', [[common, rare]])).ok, 'two cards in one call');
  assert.equal((await w.heist.call(BOB, 'burn', [[unique]])).ok, false, 'Bob has not approved the vault');
  assert.equal((await w.heist.call(ALICE, 'burn', [[unique]])).ok, false, 'a card Alice does not hold');
  assert.ok((await w.cards.call(BOB, 'safeTransferFrom', [BOB, w.heistAt, unique])).ok, 'a direct safeTransferFrom is a burn too');
  assert.ok((await w.cards.call(BOB, 'safeTransferFrom', [BOB, w.heistAt, firstEd])).ok);
  for (const id of [common, rare, unique, firstEd])
    assert.equal(((await w.cards.read('ownerOf', [id])) as string).toLowerCase(), w.heistAt.toLowerCase());
  assert.equal(await w.heist.read('stakeOf', [1n, ALICE]), 1n + 8n);
  assert.equal(await w.heist.read('stakeOf', [1n, BOB]), 200n + 2n);

  assert.ok((await w.cards.call(OWNER, 'mint', [5n, [ALICE], [packCommit(5n, 'lockpick-3', SALT)]])).ok);
  assert.equal((await w.heist.call(ALICE, 'burn', [[5n]])).ok, false, 'a sealed pack holds no card');
  assert.equal((await w.heist.call(EVE, 'onERC721Received', [EVE, EVE, 99n, '0x'])).ok, false, 'only the card contract calls the hook');
  const outs = heistArt.abi.filter((x) => x.type === 'function' && /transfer|withdraw|rescue|recover|sweep/i.test(x.name) && x.name !== 'transferOwnership');
  assert.deepEqual(outs, [], 'no function that could hand a burned card back');
});

test('a finished heist pays pool x weight / total to each burner, once; claims wait for the end', async () => {
  const w = await world();
  await lock(w);
  const a1 = await w.give(ALICE, 'banana-peel-57'), a2 = await w.give(ALICE, 'ripe-banana-4'), b1 = await w.give(BOB, 'golden-apple-4');
  assert.ok((await w.heist.call(OWNER, 'startRound', [T0 + 7n * DAY], 2n * ETH)).ok);
  assert.ok((await w.heist.call(EVE, 'fund', [], ETH)).ok, 'anybody may add to the pool');
  await w.cards.call(ALICE, 'setApprovalForAll', [w.heistAt, true]);
  await w.cards.call(BOB, 'setApprovalForAll', [w.heistAt, true]);
  assert.ok((await w.heist.call(ALICE, 'burn', [[a1, a2]])).ok);
  assert.ok((await w.heist.call(BOB, 'burn', [[b1]])).ok);
  const pool = 3n * ETH, total = 9n + 25n;
  assert.equal((await w.heist.call(ALICE, 'claim', [1n])).ok, false, 'not before the end');

  w.c.setTime(T0 + 7n * DAY);
  assert.equal(await w.heist.read('openRound'), 0n, 'ended exactly at its end time');
  assert.equal((await w.heist.call(EVE, 'fund', [], ETH)).ok, false, 'a finished heist takes no more ETH');
  const late = await w.give(ALICE, 'lockpick-3');
  assert.equal((await w.heist.call(ALICE, 'burn', [[late]])).ok, false, 'nor more cards');
  const aWant = share(pool, 9n, total), bWant = share(pool, 25n, total);
  assert.equal(await w.heist.read('claimable', [1n, ALICE]), aWant);
  const before = await w.c.balance(ALICE);
  assert.ok((await w.heist.call(ALICE, 'claim', [1n])).ok);
  assert.equal(await w.c.balance(ALICE), before + aWant);
  assert.equal((await w.heist.call(ALICE, 'claim', [1n])).ok, false, 'once');
  assert.equal((await w.heist.call(EVE, 'claim', [1n])).ok, false, 'nothing for somebody who burned nothing');
  assert.ok((await w.heist.call(BOB, 'claim', [1n])).ok);
  const [, , , claimed] = (await w.heist.read('round', [1n])) as readonly bigint[];
  assert.equal(claimed, aWant + bWant);
  assert.ok(pool - claimed < total, 'only rounding dust is left behind');
});

test('a heist nobody burned into rolls its pool into the next; the next waits for the last to end', async () => {
  const w = await world();
  await lock(w);
  assert.ok((await w.heist.call(OWNER, 'startRound', [T0 + DAY], ETH)).ok);
  assert.equal((await w.heist.call(OWNER, 'startRound', [T0 + 2n * DAY])).ok, false, 'one heist at a time');
  assert.equal((await w.heist.call(OWNER, 'startRound', [T0 + 90n * DAY])).ok, false, 'not months away');
  w.c.setTime(T0 + DAY + 1n);
  assert.equal((await w.heist.call(OWNER, 'rollOver', [1n])).ok, false, 'nothing running to roll into');
  assert.ok((await w.heist.call(OWNER, 'startRound', [T0 + 8n * DAY], ETH)).ok);
  assert.equal((await w.heist.call(EVE, 'rollOver', [1n])).ok, false, 'the owner rolls');
  assert.ok((await w.heist.call(OWNER, 'rollOver', [1n])).ok);
  const [, pool2] = (await w.heist.read('round', [2n])) as readonly bigint[];
  const [, pool1] = (await w.heist.read('round', [1n])) as readonly bigint[];
  assert.deepEqual([pool1, pool2], [0n, 2n * ETH]);
  assert.equal((await w.heist.call(OWNER, 'rollOver', [1n])).ok, false, 'once');
});
