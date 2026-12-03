// RockinhoodCards: a pack is minted sealed with a commitment to its card; only its holder can open it, which burns it
// and mints its card; nothing can reveal it before it is open or as anything but what was sealed; a relayed open needs
// the CURRENT holder's signature; and only the owner sets anything.
import test from 'node:test';
import assert from 'node:assert/strict';
import { hashTypedData, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { compile } from './compile.ts';
import { addr, chain, packCommit } from './helpers.ts';

const { abi, bytecode } = compile('RockinhoodCards');
const OWNER = addr(0xa1), MINTER = addr(0xa2), RELAYER = addr(0xa3), BOB = addr(0xb2);
// a throwaway key (anvil's well-known test account #1): it holds nothing anywhere
const alice = privateKeyToAccount('0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d');
const ALICE = alice.address.toLowerCase();
const SALT = ('0x' + '11'.repeat(32)) as Hex;
const FAR = 10n ** 12n;
const RUN = 1200n;
const CARD = (pack: bigint) => pack + RUN;

async function deploy() {
  const c = await chain();
  const at = await c.create(OWNER, c.deployArgs(bytecode,
    [{ type: 'address' }, { type: 'address' }, { type: 'uint96' }, { type: 'string' }, { type: 'string' }],
    [OWNER, OWNER, 500n, 'https://example.com/cards/', 'https://example.com/cards/collection']));
  assert.ok(at, 'deploys');
  const h = c.at(abi, at);
  const sign = async (tokenId: bigint, deadline: bigint) => alice.sign({ hash: (await h.read('openDigest', [tokenId, deadline])) as Hex });
  return { ...h, sign, at, setTime: c.setTime };
}
const owner = async (read: (f: string, a: unknown[]) => Promise<unknown>, id: bigint) => ((await read('ownerOf', [id])) as string).toLowerCase();

test('only a minter mints, every pack sealed with a commitment, and never past the run', async () => {
  const { call, read } = await deploy();
  const c = packCommit(1, 'banana-peel-17', SALT);
  assert.equal((await call(MINTER, 'mint', [1n, [ALICE], [c]])).ok, false, 'not a minter yet');
  assert.equal((await call(ALICE, 'setMinter', [MINTER, true])).ok, false, 'only the owner appoints');
  assert.ok((await call(OWNER, 'setMinter', [MINTER, true])).ok);
  assert.equal((await call(MINTER, 'mint', [1n, [ALICE], [('0x' + '00'.repeat(32)) as Hex]])).ok, false, 'a pack with no contents');
  assert.equal((await call(MINTER, 'mint', [2n, [ALICE], [c]])).ok, false, 'a batch sealed for ids it would not land on');
  assert.ok((await call(MINTER, 'mint', [1n, [ALICE, BOB], [c, packCommit(2, 'paper-bag-3', SALT)]])).ok);
  assert.equal(await owner(read, 1n), ALICE);
  assert.equal(await owner(read, 2n), BOB);
  assert.equal(await read('totalSupply'), 2n);
  assert.equal(await read('tokenURI', [1n]), 'https://example.com/cards/1');
  assert.equal(await read('printOf', [1n]), '', 'a sealed pack names no card');
  assert.equal(await read('supportsInterface', ['0x49064906']), true, 'ERC-4906');
  assert.equal(await read('MAX_SUPPLY'), RUN);
  assert.equal(await read('CARD_OFFSET'), RUN, 'card ids start after the last pack');
});

test('the supply stops at the run', async () => {
  const { call } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  for (let at = 0; at < 1200; at += 300) {
    const to = Array(300).fill(BOB), commits = to.map((_, i) => packCommit(at + i + 1, 'x', SALT));
    assert.ok((await call(MINTER, 'mint', [BigInt(at + 1), to, commits])).ok, `batch at ${at}`);
  }
  assert.equal((await call(MINTER, 'mint', [1201n, [BOB], [packCommit(1201, 'x', SALT)]])).ok, false, 'a 1,201st pack');
});

test('opening burns the pack and mints its card; nothing reveals it early or as anything but what was sealed', async () => {
  const { call, read } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  await call(MINTER, 'mint', [1n, [ALICE], [packCommit(1, 'golden-apple-1', SALT)]]);
  assert.equal((await call(RELAYER, 'reveal', [1n, 'golden-apple-1', SALT])).ok, false, 'revealed while sealed');
  assert.equal((await call(BOB, 'open', [1n])).ok, false, 'opened by a stranger');
  assert.ok((await call(ALICE, 'open', [1n])).ok);
  assert.equal((await call(OWNER, 'ownerOf', [1n])).ok, false, 'the pack was burned');
  assert.equal(await owner(read, CARD(1n)), ALICE);
  assert.equal(await read('totalSupply'), 1n, 'one burned, one minted');
  assert.equal(await read('printOf', [CARD(1n)]), '', 'opened, not yet revealed');
  assert.equal((await call(ALICE, 'open', [1n])).ok, false, 'opened twice');
  assert.equal((await call(ALICE, 'open', [CARD(1n)])).ok, false, 'a card is not a pack');
  assert.equal((await call(RELAYER, 'reveal', [1n, 'diamond-banana-1', SALT])).ok, false, 'a different card');
  assert.equal((await call(RELAYER, 'reveal', [1n, 'golden-apple-1', ('0x' + '22'.repeat(32)) as Hex])).ok, false, 'a different salt');
  assert.ok((await call(ALICE, 'transferFrom', [ALICE, BOB, CARD(1n)])).ok, 'the card moves before it is revealed');
  assert.ok((await call(RELAYER, 'reveal', [1n, 'golden-apple-1', SALT])).ok, 'anyone with the preimage reveals');
  assert.equal(await read('printOf', [CARD(1n)]), 'golden-apple-1');
  assert.equal((await call(RELAYER, 'reveal', [1n, 'golden-apple-1', SALT])).ok, false, 'revealed twice');
});

test('a listing made while sealed dies at the open: the pack id cannot be moved once it is opened', async () => {
  const { call, read } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  await call(MINTER, 'mint', [1n, [ALICE, ALICE], [packCommit(1, 'banana-peel-17', SALT), packCommit(2, 'paper-bag-3', SALT)]]);
  const CONDUIT = addr(0xc0);
  assert.ok((await call(ALICE, 'setApprovalForAll', [CONDUIT, true])).ok);
  assert.ok((await call(ALICE, 'open', [1n])).ok);
  assert.equal((await call(CONDUIT, 'transferFrom', [ALICE, BOB, 1n])).ok, false, 'the listed pack is gone');
  assert.ok((await call(CONDUIT, 'transferFrom', [ALICE, BOB, 2n])).ok, 'a pack still sealed still sells');
  assert.equal(await owner(read, CARD(1n)), ALICE, 'the card stayed with its opener');
});

test("a relayed open needs the current holder's signature, in time, and reveals in the same transaction", async () => {
  const { call, read, sign } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  await call(MINTER, 'mint', [1n, [ALICE, ALICE], [packCommit(1, 'banana-peel-17', SALT), packCommit(2, 'paper-bag-3', SALT)]]);
  const sig = await sign(1n, FAR);
  assert.equal((await call(RELAYER, 'openFor', [1n, FAR, sig, 'banana-peel-18', SALT])).ok, false, 'the wrong card, even signed');
  assert.equal((await call(RELAYER, 'openFor', [2n, FAR, sig, 'paper-bag-3', SALT])).ok, false, 'a signature for another pack');
  assert.ok((await call(RELAYER, 'openFor', [1n, FAR, sig, 'banana-peel-17', SALT])).ok);
  assert.equal(await read('printOf', [CARD(1n)]), 'banana-peel-17');
  assert.equal(await owner(read, CARD(1n)), ALICE, 'the card goes to the signer, never the relayer');
  assert.equal((await call(RELAYER, 'openFor', [1n, FAR, sig, 'banana-peel-17', SALT])).ok, false, 'a signature opens once');
  const old = await sign(2n, FAR);
  assert.ok((await call(ALICE, 'transferFrom', [ALICE, BOB, 2n])).ok, 'sold sealed');
  assert.equal((await call(RELAYER, 'openFor', [2n, FAR, old, 'paper-bag-3', SALT])).ok, false, "the seller's signature after the sale");
  assert.ok((await call(BOB, 'open', [2n])).ok, 'the buyer opens it');
});

test('a signature past its deadline is refused', async () => {
  const { call, sign, setTime } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  await call(MINTER, 'mint', [1n, [ALICE], [packCommit(1, 'banana-peel-17', SALT)]]);
  const sig = await sign(1n, 1_000n);
  setTime(1_001n);
  assert.equal((await call(RELAYER, 'openFor', [1n, 1_000n, sig, 'banana-peel-17', SALT])).ok, false, 'one second late');
  setTime(1_000n);
  assert.ok((await call(RELAYER, 'openFor', [1n, 1_000n, sig, 'banana-peel-17', SALT])).ok, 'at the deadline itself');
});

test('the EIP-712 typed data a wallet signs is exactly what the contract checks', async () => {
  const { call, read, at } = await deploy();
  await call(OWNER, 'setMinter', [MINTER, true]);
  await call(MINTER, 'mint', [1n, [ALICE], [packCommit(1, 'banana-peel-17', SALT)]]);
  const typed = {
    domain: { name: 'Sherwood Park Fair Cards', version: '1', chainId: 1, verifyingContract: at as Hex },
    types: { Open: [{ name: 'tokenId', type: 'uint256' }, { name: 'deadline', type: 'uint256' }] },
    primaryType: 'Open' as const,
    message: { tokenId: 1n, deadline: FAR },
  };
  assert.equal(await read('openDigest', [1n, FAR]), hashTypedData(typed), 'the same digest');
  assert.ok((await call(RELAYER, 'openFor', [1n, FAR, await alice.signTypedData(typed), 'banana-peel-17', SALT])).ok);
});

test('nobody but the owner sets anything, and the royalty is capped', async () => {
  const { call, read } = await deploy();
  for (const [fn, args] of [['setMinter', [BOB, true]], ['setRoyalty', [BOB, 100n]], ['setBaseURI', ['x']], ['setContractURI', ['x']], ['transferOwnership', [BOB]]] as const)
    assert.equal((await call(BOB, fn, args)).ok, false, fn);
  assert.equal((await call(OWNER, 'setRoyalty', [OWNER, 1001n])).ok, false, 'over 10%');
  const [to, fee] = (await read('royaltyInfo', [1n, 10_000n])) as [string, bigint];
  assert.deepEqual([to.toLowerCase(), fee], [OWNER, 500n]);
});
