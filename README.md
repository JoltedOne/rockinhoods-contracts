# Rockinhoods — Smart Contracts

> **Repository scope.** This repository holds the Solidity contracts that run the Rockinhoods game economy on Robinhood Chain (chain id 4663). The WebGL frontend, the 3D asset pipelines and the server are maintained in a private repository to protect IP. Read-only access is available to Arbitrum and Robinhood Chain reviewers on request: [@JoltedJeremy](https://x.com/JoltedJeremy) on X, or JoltedDesigns@gmail.com.

## Overview

Rockinhoods is a live browser game hub on Robinhood Chain. It is built to bring people who have never used a wallet on chain without any friction:

- The first screen is an instant 2D map that needs no install, no wallet and no download.
- Free practice play needs no wallet.
- A wallet is asked for only when a player's action carries value: a scored run, a prize or a card.

Behind that sits a **closed-loop on-chain economy**:

- Value enters as ETH ticket purchases and flows through a fixed split.
- Play earns ledger balances. These are settled on chain in bounded batches, with a daily Merkle anchor, so any player can audit their own history.
- Prizes are collectible cards whose contents are committed before anyone can see them.
- Players can leave the loop by burning cards into a vault that pays a pro-rata share of a funded pool.

Every contract is self-contained (no imports), so the source in this repository is the whole of what is deployed.

## System architecture

```
 ┌──────────────────────────────────────────────────────────────────────────┐
 │ CLIENT                                                                     │
 │  2D map (instant, SVG/CSS) ──► 3D WebGL park (lazy, <10 s on broadband)    │
 │  Games: Racer · Climber · Skipper · Slyder · fair booths                   │
 │  Deterministic simulation: every scored run is re-simulated server-side    │
 └───────────────┬──────────────────────────────────────────────────────────┘
                 │ input log + signed lobby ticket (the client never sends a score)
 ┌───────────────▼──────────────────────────────────────────────────────────┐
 │ SERVER (private)                                                           │
 │  Re-simulation validator · append-only ledger · passport stamps            │
 │  Daily Merkle root of ledger rows ─────────────────────────┐               │
 └───────────────┬────────────────────────────────────────────┼──────────────┘
                 │ bounded settlement batches                 │ anchor
 ┌───────────────▼────────────────────────────────────────────▼──────────────┐
 │ ROBINHOOD CHAIN                                                            │
 │  RockinhoodBakery (ERC-1155)   earned balances, soulbound + Fresh Bread    │
 │  RockinhoodCards  (ERC-721)    committed sealed packs → revealed cards     │
 │  RockinhoodHeist               burn cards → pro-rata claim on an ETH pool  │
 │  RockinhoodSplit               immutable revenue split, paid on arrival    │
 │  RockinhoodMarket              atomic rock-for-ETH listings, fixed fee     │
 └──────────────────────────────────────────────────────────────────────────┘
```

**The player's path:**

1. **Map → 3D.** The map is the first view on every device. The 3D park is fetched only when the player asks for it.
2. **Multi-tier gameplay.** There is free practice, scored solo runs, ranked seasons and live multiplayer. Scores come only from a server re-simulation of the player's recorded inputs, never from the client.
3. **Passport progression.** A settled play at each game earns a stamp. A full passport pays one sealed card pack.
4. **Collectible cards.** Each pack is minted with `keccak256(tokenId, printKey, salt)`, so its contents are fixed before anyone opens it. Opening burns the pack and mints its card. A relayer can open it gaslessly using the holder's EIP-712 signature.
5. **Burn-to-heist.** Cards burned into the vault count for their rarity weight. The weights are locked on chain before the first round. When a round ends, each burner claims `pool × their weight ÷ total weight`. Every claim is paid in proportion; there is no draw.

## Deployed contracts (Robinhood Chain, 4663)

| Contract | Standard | Address | Role | Explorer |
|---|---|---|---|---|
| `RockinhoodBakery` | ERC-1155 + ERC-2981 | `0x08bdbD5C97D06e6f61326e4dCC1A898881378f19` | Settles the game ledger on chain. Earned balances are soulbound. Fresh Bread is transferable and is held either in the ledger or on chain, never both. Per-batch and per-day mint caps keep a compromised settler key a bounded loss. Holds the daily Merkle anchor. | [Blockscout](https://robinhoodchain.blockscout.com/address/0x08bdbD5C97D06e6f61326e4dCC1A898881378f19) |
| `RockinhoodCards` | ERC-721 + EIP-712 + ERC-1271 + ERC-4906 | `0xd366682c5d190138D6bdee7870623667efff3F7D` | Sealed packs with commit–reveal contents, capped at 1,200. Opening burns pack #N and mints card #N+1200. A signed open is valid only for the wallet holding the pack when it is used. | [Blockscout](https://robinhoodchain.blockscout.com/address/0xd366682c5d190138D6bdee7870623667efff3F7D) |
| `RockinhoodSplit` | — | `0x38B87C77012733182fAD5517efa9D550Ae9d9905` | Revenue split with no owner. Payees and shares are fixed in the constructor. Pays out when ETH arrives. A payee that refuses ETH is skipped and can claim later, so it never blocks the others. | [Blockscout](https://robinhoodchain.blockscout.com/address/0x38B87C77012733182fAD5517efa9D550Ae9d9905) |
| `RockinhoodMarket` (Phase 1) | — | `0x7842D10bb9299a070213d2bC67A0CBF8aDEc1f77` | Atomic listings: the token and the payment move in one `buy()`. The creator fee is a constant, not a setter. Deployed with CREATE2, one market per collection contract. | [Blockscout](https://robinhoodchain.blockscout.com/address/0x7842D10bb9299a070213d2bC67A0CBF8aDEc1f77) |
| `RockinhoodMarket` (Phase 2) | — | `0x2c772D59669832A9b73fE25eB2e537fAA5b4a6e4` | The same source, deployed for the Phase 2 collection. | [Blockscout](https://robinhoodchain.blockscout.com/address/0x2c772D59669832A9b73fE25eB2e537fAA5b4a6e4) |
| `RockinhoodHeist` | — | Not yet deployed | The burn-to-claim vault, finished and tested here, deployed once its launch is ready. It has no function that moves a card out. Weights are read from `RockinhoodCards.printOf` and locked before the first round. A round starts only when the owner starts it from the admin panel; until then nothing can be burned. Players claim their payout themselves, so a single wallet that refuses ETH blocks nobody. | — |

**External contracts the system uses (not in this repository):**
- the Rockinhood collections, which are SeaDrop ERC-721A clones: Phase 1 at `0x21fb040821f67BdDD9dA1aB185cce87818dE73f0` and Phase 2 at `0x81C0CA58d53dEF6AA183Bf5340b4149C3cc39C6c`;
- Seaport 1.6 at its canonical address `0x0000000000000068F116a894984e2DB1123eB395`, used for rock-for-rock swaps.

## What is here is what is deployed

`npm run check:deployed` compiles each contract and compares it with the code on Robinhood Chain. It compares the runtime bytecode with constructor-set immutables masked, and it compares the metadata hash, which commits to the exact source text and compiler. All five live deployments match on both, so these files are, byte for byte, the sources that were deployed.

```
✓ RockinhoodBakery  0x08bdbD5C…8f19  solc 0.8.28  bytecode matches, metadata hash matches
✓ RockinhoodCards   0xd366682c…3F7D  solc 0.8.28  bytecode matches, metadata hash matches
✓ RockinhoodSplit   0x38B87C77…9905  solc 0.8.28  bytecode matches, metadata hash matches
✓ RockinhoodMarket  0x7842D10b…1f77  solc 0.8.28  bytecode matches, metadata hash matches
✓ RockinhoodMarket  0x2c772D59…a6e4  solc 0.8.28  bytecode matches, metadata hash matches
```

**Compiler settings**, which are also what Blockscout's "Solidity (single file)" verification needs:

| Contract | solc | Optimizer | viaIR | EVM |
|---|---|---|---|---|
| `RockinhoodBakery` | 0.8.28 | on, 200 runs | yes | paris |
| `RockinhoodCards` | 0.8.28 | on, 200 runs | yes | paris |
| `RockinhoodSplit` | 0.8.28 | on, 200 runs | no | paris |
| `RockinhoodMarket` | 0.8.28 | on, 200 runs | no | paris |
| `RockinhoodHeist` | 0.8.38 | on, 200 runs | yes | paris |

The sources must keep LF line endings (`.gitattributes` pins them): CRLF changes the metadata hash.

## Tests

```
npm install
npm test               # 27 tests, each contract deployed into an in-process EVM; no chain, no keys
npm run check:deployed # compare these sources with the live deployments
```

The tests deploy the real contracts into `@ethereumjs/evm` and exercise them with `viem`:

- **Bakery:** the withdrawal and deposit doors, the per-day and per-batch caps, soulbound transfers and the Merkle anchor.
- **Cards:** commit–reveal, open burning the pack, relayed opens bound to the current holder, deadlines, and the exact EIP-712 digest a wallet signs.
- **Heist:** run against the real Cards contract. Locked weights, burns credited at the card contract's own weight, no way out for a burned card, pro-rata claims, and rollover.
- **Market:** against a minimal ERC-721. Exact price, the 90/10 payout in one transaction, moved or unapproved tokens refused, no setters.
- **Split:** payment on arrival, a refusing payee skipped and paid later, no owner, and malformed constructors refused.

The suite was checked against deliberate mutations (a changed fee, a removed deadline check, a removed 1st Edition multiplier), and each one fails it.

## Security posture

- **Automated scan:** RootCrak, 96% (free tier). A full scan with a public report will follow.
- **Nothing to trust in a dependency.** No contract imports another file, so the deployed bytecode compiles from these sources alone, and `npm run check:deployed` proves it.
- **Caps rather than permissions.**
  - The Bakery bounds every settlement batch and every day's Fresh Bread withdrawals.
  - Each batch id settles once.
  - `settle` cannot touch a transferable balance a player holds.
- **Fixed rules wherever the rules are the product:**
  - The split has no owner.
  - The market fee is a constant.
  - Heist weights are locked once and never again.
  - Pack contents are committed when the pack is minted.
- **Pull over push.** Heist claims and the split's skipped-payee releases are withdrawn by their owners, so one reverting receiver cannot stall a payout.
- **Signature hygiene.** EIP-712 opens are bound to the current holder and a deadline. ERC-1271 is honoured for contract wallets. The holder's own key is checked first, so EIP-7702 accounts work.
- **Off-chain controls:**
  - The server re-simulates every scored run before anything is settled.
  - Ledger tables are append-only at the database level.
  - Admin and settler keys are separate addresses from the treasury and the prize float.

## Who builds this

Rockinhoods is designed, drawn and built by Jeremy ([@JoltedJeremy](https://x.com/JoltedJeremy)), a 3D artist in crypto since 2017 and making NFT art since late 2020.

- **Earlier work:** Crypto Crystals, 1/1 3D crystal renders sculpted from real crystal structures (Rarible, OpenSea, then Foundation), and work on Hic Et Nunc. Art for Refracted Visions / Mainstream Orbit on the Fractal Visions marketplace, part of Soneium's Season 1 quest launch on Galxe, which sold 18.6k NFTs.
- **Live:** [rockinhoods.com](https://rockinhoods.com), with the Sherwood Park Fair at [rockinhoods.com/fair](https://rockinhoods.com/fair).
- **Also:** the front end of [Ape City](https://apecity.wtf), a 3D city for the Ape Hood community, built with Reido, who did the back end. The fair is entered from Ape City, and its crowd is Ape City's apes.
- **Contact:** [@JoltedJeremy](https://x.com/JoltedJeremy) on X, or JoltedDesigns@gmail.com.

## Repository layout

```
contracts/                the five contracts, unchanged from deployment
test/                     node:test suites, the in-process compiler and EVM helpers
test/mocks/MockERC721.sol test-only collection for the market tests
scripts/check-deployed.ts compares compiled bytecode with Robinhood Chain
LICENSE                   MIT (matches each file's SPDX header)
```

Source comments mention files in the private repository, such as `lib/bakery.ts`. They are left unchanged, because editing even a comment changes the metadata hash and these files would no longer match the deployed code.

## License

MIT
