// Compiles contracts/ in-process with solc-js, with the compiler and settings each contract is deployed with.
// Bakery, Cards and Heist need the IR pipeline (too many locals for the legacy one); Market and Split do not.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { Abi, Hex } from 'viem';

const require = createRequire(import.meta.url);
type Solc = { compile: (input: string) => string; version: () => string };
// The live Bakery, Cards, Split and Markets were built with 0.8.28 (their on-chain metadata says so); the Heist's
// deploy artifact with 0.8.38. Each contract compiles with its own, or its bytecode would not match the chain.
const SOLC: Record<string, Solc> = { '0.8.28': require('solc'), '0.8.38': require('solc-0.8.38') };
export const COMPILER: Record<string, string> = { RockinhoodHeist: '0.8.38' };
const solcFor = (name: string) => SOLC[COMPILER[name] ?? '0.8.28'];
const root = join(dirname(fileURLToPath(import.meta.url)), '..');

export const VIA_IR = new Set(['RockinhoodBakery', 'RockinhoodCards', 'RockinhoodHeist']);

export interface Artifact { abi: Abi; bytecode: Hex; runtime: Hex; immutables: { start: number; length: number }[] }
const cache = new Map<string, Artifact>();

export function compile(name: string, path = `contracts/${name}.sol`): Artifact {
  const hit = cache.get(name);
  if (hit) return hit;
  const input = {
    language: 'Solidity',
    sources: { [`${name}.sol`]: { content: readFileSync(join(root, path), 'utf8') } },
    settings: {
      optimizer: { enabled: true, runs: 200 },
      viaIR: VIA_IR.has(name),
      evmVersion: 'paris',
      outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object', 'evm.deployedBytecode.immutableReferences'] } },
    },
  };
  const out = JSON.parse(solcFor(name).compile(JSON.stringify(input)));
  const errors = (out.errors ?? []).filter((e: { severity: string }) => e.severity === 'error');
  if (errors.length) throw new Error(errors.map((e: { formattedMessage: string }) => e.formattedMessage).join('\n'));
  const c = out.contracts[`${name}.sol`][name];
  const art = { abi: c.abi, bytecode: `0x${c.evm.bytecode.object}` as Hex, runtime: `0x${c.evm.deployedBytecode.object}` as Hex,
    immutables: Object.values(c.evm.deployedBytecode.immutableReferences ?? {}).flat() as { start: number; length: number }[] };
  cache.set(name, art);
  return art;
}

export const solcVersion = (name: string) => solcFor(name).version();
