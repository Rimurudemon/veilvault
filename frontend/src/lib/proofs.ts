// Builds VeilVaultBacktest.recordSamples inputs in the browser, like script/fetch_samples.sh:
// for each sample block, its RLP header (checked against the block hash) and eth_getProof for the slot.
import { keccak256, numberToHex, toRlp, type Hex } from "viem";
import { backtestAbi } from "../generated/abis.ts";
import { addresses, publicClient } from "./chain.ts";

type RpcBlock = Record<string, Hex | undefined> & { hash: Hex; number: Hex };

/// Minimal big-endian bytes of a quantity; 0 encodes as the empty string (RLP integer rules).
const qty = (h: Hex | undefined): Hex => (!h || BigInt(h) === 0n ? "0x" : numberToHex(BigInt(h)));

// Post-Prague header field order. Optional trailing fields are present on Unichain Sepolia.
const FIELDS: [string, "data" | "qty"][] = [
  ["parentHash", "data"], ["sha3Uncles", "data"], ["miner", "data"], ["stateRoot", "data"],
  ["transactionsRoot", "data"], ["receiptsRoot", "data"], ["logsBloom", "data"], ["difficulty", "qty"],
  ["number", "qty"], ["gasLimit", "qty"], ["gasUsed", "qty"], ["timestamp", "qty"], ["extraData", "data"],
  ["mixHash", "data"], ["nonce", "data"], ["baseFeePerGas", "qty"], ["withdrawalsRoot", "data"],
  ["blobGasUsed", "qty"], ["excessBlobGas", "qty"], ["parentBeaconBlockRoot", "data"], ["requestsHash", "data"],
];

export function encodeHeader(b: RpcBlock): Hex {
  const items: Hex[] = [];
  for (const [name, kind] of FIELDS) {
    const v = b[name];
    if (v === undefined) break; // older forks: trailing fields absent
    items.push(kind === "qty" ? qty(v) : v);
  }
  return toRlp(items);
}

export type SampleProof = { blockNumber: bigint; header: Hex; accountProof: Hex[]; storageProof: Hex[] };

export async function fetchSample(blockNumber: bigint, slot: Hex): Promise<SampleProof> {
  const tag = numberToHex(blockNumber);
  const [block, proof] = await Promise.all([
    publicClient.request({ method: "eth_getBlockByNumber", params: [tag, false] }) as unknown as Promise<RpcBlock>,
    publicClient.request({
      method: "eth_getProof",
      params: [addresses.poolManager, [slot], tag],
    }) as unknown as Promise<{ accountProof: Hex[]; storageProof: { proof: Hex[] }[] }>,
  ]);
  const header = encodeHeader(block);
  if (keccak256(header) !== block.hash) throw new Error(`header of block ${blockNumber} does not hash to its block hash`);
  return { blockNumber, header, accountProof: proof.accountProof, storageProof: proof.storageProof[0].proof };
}

/// Sample blocks of a window, and which of them are already recorded on-chain (shared across vaults).
export async function windowStatus(slot: Hex, startBlock: number, step: number, count = 64) {
  const blocks = Array.from({ length: count }, (_, i) => BigInt(startBlock + i * step));
  const res = await publicClient.multicall({
    contracts: blocks.map((b) => ({
      address: addresses.backtest, abi: backtestAbi, functionName: "samples" as const, args: [slot, b] as const,
    })),
    allowFailure: false,
  });
  return blocks.map((b, i) => ({ blockNumber: b, recorded: res[i][0], tick: res[i][1] }));
}
