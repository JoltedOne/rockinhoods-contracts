// RockinhoodMarket, against a minimal ERC-721: a listing needs the owner's approval; buy() moves the token and pays
// 90% to the seller and 10% to the creator in one transaction, at exactly the listed price; a listing whose token
// moved or lost its approval cannot be filled; only the seller cancels; and the fee is a constant with no setter.
import test from 'node:test';
import assert from 'node:assert/strict';
import { compile } from './compile.ts';
import { ETH, addr, chain } from './helpers.ts';

const market = compile('RockinhoodMarket'), nft = compile('MockERC721', 'test/mocks/MockERC721.sol');
const CREATOR = addr(0xc7), SELLER = addr(0x5e), BUYER = addr(0xb7), EVE = addr(0xe5);

async function world() {
  const c = await chain([SELLER, BUYER, EVE]);
  const nftAt = (await c.create(SELLER, nft.bytecode))!;
  const marketAt = (await c.create(SELLER, c.deployArgs(market.bytecode, [{ type: 'address' }, { type: 'address' }], [nftAt, CREATOR])))!;
  const t = c.at(nft.abi, nftAt), m = c.at(market.abi, marketAt);
  await t.call(SELLER, 'mint', [SELLER, 7n]);
  return { c, t, m, marketAt };
}

test('a listing needs the token and the approval, and a price', async () => {
  const { t, m, marketAt } = await world();
  assert.equal((await m.call(SELLER, 'list', [7n, ETH])).ok, false, 'not approved');
  await t.call(SELLER, 'approve', [marketAt, 7n]);
  assert.equal((await m.call(SELLER, 'list', [7n, 0n])).ok, false, 'a zero price');
  assert.equal((await m.call(EVE, 'list', [7n, ETH])).ok, false, "somebody else's token");
  assert.ok((await m.call(SELLER, 'list', [7n, ETH])).ok);
});

test('buy moves the token and pays seller 90% and creator 10% in one transaction, at exactly the price', async () => {
  const { c, t, m, marketAt } = await world();
  await t.call(SELLER, 'setApprovalForAll', [marketAt, true]);
  await m.call(SELLER, 'list', [7n, 2n * ETH]);
  assert.equal((await m.call(BUYER, 'buy', [7n], ETH)).ok, false, 'underpaid');
  assert.equal((await m.call(BUYER, 'buy', [7n], 3n * ETH)).ok, false, 'overpaid');
  assert.equal((await m.call(SELLER, 'buy', [7n], 2n * ETH)).ok, false, 'your own listing');
  const seller0 = await c.balance(SELLER);
  assert.ok((await m.call(BUYER, 'buy', [7n], 2n * ETH)).ok);
  assert.equal(((await t.read('ownerOf', [7n])) as string).toLowerCase(), BUYER);
  assert.equal(await c.balance(CREATOR), (2n * ETH) / 10n);
  assert.equal(await c.balance(SELLER), seller0 + (2n * ETH * 9n) / 10n);
  assert.equal(await c.balance(marketAt), 0n, 'the market holds nothing');
  assert.equal((await m.call(EVE, 'buy', [7n], 2n * ETH)).ok, false, 'a listing fills once');
});

test('a listing whose token moved or lost its approval cannot be filled', async () => {
  const { t, m, marketAt } = await world();
  await t.call(SELLER, 'setApprovalForAll', [marketAt, true]);
  await m.call(SELLER, 'list', [7n, ETH]);
  await t.call(SELLER, 'setApprovalForAll', [marketAt, false]);
  assert.equal((await m.call(BUYER, 'buy', [7n], ETH)).ok, false, 'approval withdrawn');
  await t.call(SELLER, 'setApprovalForAll', [marketAt, true]);
  await t.call(SELLER, 'transferFrom', [SELLER, EVE, 7n]);
  assert.equal((await m.call(BUYER, 'buy', [7n], ETH)).ok, false, 'the token moved');
});

test('only the seller cancels, and the fee has no setter', async () => {
  const { t, m, marketAt } = await world();
  await t.call(SELLER, 'setApprovalForAll', [marketAt, true]);
  await m.call(SELLER, 'list', [7n, ETH]);
  assert.equal((await m.call(EVE, 'cancel', [7n])).ok, false, 'not the seller');
  assert.ok((await m.call(SELLER, 'cancel', [7n])).ok);
  assert.equal((await m.call(BUYER, 'buy', [7n], ETH)).ok, false, 'cancelled');
  assert.equal(await m.read('CREATOR_FEE_BPS'), 1000n);
  const writes = market.abi.filter((x) => x.type === 'function' && !['view', 'pure'].includes(x.stateMutability)).map((x) => (x as { name: string }).name).sort();
  assert.deepEqual(writes, ['buy', 'cancel', 'list'], 'no owner, no setter');
});
