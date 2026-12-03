// Shared test plumbing: an in-process EVM (@ethereumjs/evm), no chain, nothing deployed anywhere.
import { createEVM } from '@ethereumjs/evm';
import { createAccount, createAddressFromString, createZeroAddress, hexToBytes, bytesToHex } from '@ethereumjs/util';
import { decodeFunctionResult, encodeAbiParameters, encodeFunctionData, keccak256, type Abi, type Hex } from 'viem';

export const ETH = 10n ** 18n;
export const addr = (n: number) => `0x${n.toString(16).padStart(40, '0')}`;

/** A pack's commitment: keccak256(abi.encode(tokenId, printKey, salt)), exactly as RockinhoodCards checks it. */
export const packCommit = (tokenId: number | bigint, printKey: string, salt: Hex) =>
  keccak256(encodeAbiParameters([{ type: 'uint256' }, { type: 'string' }, { type: 'bytes32' }], [BigInt(tokenId), printKey, salt]));

export async function chain(funded: string[] = []) {
  const evm = await createEVM();
  let now = 0n;
  const block = () => ({ header: { number: 1n, coinbase: createZeroAddress(), timestamp: now, difficulty: 0n, prevRandao: new Uint8Array(32), gasLimit: 30_000_000n, baseFeePerGas: 0n, getBlobGasPrice: () => 0n } });
  for (const a of funded) await evm.stateManager.putAccount(createAddressFromString(a), createAccount({ balance: 1000n * ETH }));

  /** Deploys init code; returns the address, or null if the constructor reverted. */
  const create = async (from: string, data: Hex) => {
    const r = await evm.runCall({ caller: createAddressFromString(from), data: hexToBytes(data), gasLimit: 30_000_000n, block: block() as never });
    return r.execResult.exceptionError ? null : r.createdAddress!.toString();
  };
  const deployArgs = (bytecode: Hex, types: { type: string }[] = [], values: unknown[] = []) =>
    (types.length ? `${bytecode}${encodeAbiParameters(types, values).slice(2)}` : bytecode) as Hex;

  /** A contract handle: call(from, fn, args, value) and read(fn, args). */
  const at = (abi: Abi, address: string) => {
    const call = async (from: string, functionName: string, args: readonly unknown[] = [], value = 0n) => {
      const r = await evm.runCall({ caller: createAddressFromString(from), to: createAddressFromString(address), value, data: hexToBytes(encodeFunctionData({ abi, functionName, args } as never)), gasLimit: 30_000_000n, block: block() as never });
      return { ok: r.execResult.exceptionError === undefined, out: bytesToHex(r.execResult.returnValue) as Hex, logs: r.execResult.logs ?? [] };
    };
    const read = async (functionName: string, args: readonly unknown[] = []) =>
      decodeFunctionResult({ abi, functionName, data: (await call(addr(0xfeed), functionName, args)).out } as never) as unknown;
    return { call, read, address };
  };
  const send = async (from: string, to: string, value: bigint) =>
    (await evm.runCall({ caller: createAddressFromString(from), to: createAddressFromString(to), value, gasLimit: 1_000_000n, block: block() as never })).execResult.exceptionError === undefined;
  const balance = async (who: string) => (await evm.stateManager.getAccount(createAddressFromString(who)))?.balance ?? 0n;
  const putCode = (who: string, code: Hex) => evm.stateManager.putCode(createAddressFromString(who), hexToBytes(code));
  return { evm, create, deployArgs, at, send, balance, putCode, setTime: (t: bigint) => { now = t; } };
}
