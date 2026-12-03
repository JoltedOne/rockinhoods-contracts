// Compiles contracts/ and compares each contract's runtime bytecode with the code deployed on Robinhood Chain.
// Immutables (constructor-set addresses) are masked; the CBOR metadata tail is compared separately, because it holds
// the hash of the exact source text and compiler: a match there means the deployed code came from these files.
// Add the Heist here once it is deployed.
//
//   npm run check:deployed
import { createPublicClient, defineChain, http, type Hex } from 'viem';
import { compile, solcVersion } from '../test/compile.ts';

const robinhood = defineChain({
  id: 4663, name: 'Robinhood Chain', nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [process.env.RPC_URL ?? 'https://rpc.mainnet.chain.robinhood.com'] } },
});

const DEPLOYED: [string, Hex][] = [
  ['RockinhoodBakery', '0x08bdbD5C97D06e6f61326e4dCC1A898881378f19'],
  ['RockinhoodCards', '0xd366682c5d190138D6bdee7870623667efff3F7D'],
  ['RockinhoodSplit', '0x38B87C77012733182fAD5517efa9D550Ae9d9905'],
  ['RockinhoodMarket', '0x7842D10bb9299a070213d2bC67A0CBF8aDEc1f77'],
  ['RockinhoodMarket', '0x2c772D59669832A9b73fE25eB2e537fAA5b4a6e4'],
];

/** Splits code into (body, metadata): the last two bytes give the CBOR section's length. */
function split(code: Hex) {
  const bytes = code.slice(2);
  const len = parseInt(bytes.slice(-4), 16);
  const cut = bytes.length - (len + 2) * 2;
  return { body: bytes.slice(0, cut), meta: bytes.slice(cut) };
}
function mask(hex: string, refs: { start: number; length: number }[]) {
  const chars = hex.split('');
  for (const r of refs) for (let i = r.start * 2; i < (r.start + r.length) * 2; i++) chars[i] = '0';
  return chars.join('');
}

const client = createPublicClient({ chain: robinhood, transport: http() });
let bad = 0;
for (const [name, address] of DEPLOYED) {
  const art = compile(name);
  const onChain = await client.getCode({ address });
  if (!onChain) { console.log(`✗ ${name} ${address}: no code`); bad++; continue; }
  const a = split(art.runtime), b = split(onChain);
  const body = mask(a.body, art.immutables) === mask(b.body, art.immutables);
  const meta = a.meta === b.meta;
  console.log(`${body ? '✓' : '✗'} ${name.padEnd(17)} ${address}  solc ${solcVersion(name).split('+')[0]}  bytecode ${body ? 'matches' : 'DIFFERS'}, metadata hash ${meta ? 'matches' : 'differs'}`);
  if (!body) bad++;
}
process.exit(bad ? 1 : 0);
