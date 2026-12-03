import { encodeAbiParameters, encodePacked, hexToBigInt, keccak256, type Address, type Hex } from "viem";
import { poolManagerAbi } from "../generated/abis.ts";
import { addresses, publicClient } from "./chain.ts";

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address };

/// v4 PoolId = keccak256(abi.encode(PoolKey)).
export function poolId(key: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
      [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
    ),
  );
}

/// Storage slot of a pool's packed Slot0 in the PoolManager (`_pools` mapping at slot 6).
export function poolSlot(id: Hex): Hex {
  return keccak256(encodePacked(["bytes32", "uint256"], [id, 6n]));
}

/// Decodes a packed Slot0 word: sqrtPriceX96 (bits 0-159), tick (bits 160-183, signed).
export function decodeSlot0(word: Hex) {
  const v = hexToBigInt(word);
  const sqrtPriceX96 = v & ((1n << 160n) - 1n);
  let tick = Number((v >> 160n) & 0xffffffn);
  if (tick >= 0x800000) tick -= 0x1000000;
  return { sqrtPriceX96, tick };
}

export async function readSlot0(id: Hex) {
  const word = await publicClient.readContract({
    address: addresses.poolManager,
    abi: poolManagerAbi,
    functionName: "extsload",
    args: [poolSlot(id)],
  });
  return decodeSlot0(word as Hex);
}

/// token1 per token0 at a tick (both test tokens use 18 decimals).
export const tickToPrice = (tick: number) => Math.pow(1.0001, tick);

/// Price from sqrtPriceX96 (exact to float precision).
export function sqrtPriceToPrice(sqrtPriceX96: bigint) {
  const s = Number(sqrtPriceX96) / 2 ** 96;
  return s * s;
}

export const MIN_SQRT_PRICE = 4295128739n;
export const MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342n;
