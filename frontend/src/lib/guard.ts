import { BaseError, toFunctionSelector, type Address } from "viem";
import { liquidityRouterAbi } from "../generated/abis.ts";
import { deployment } from "../generated/deployment.ts";
import { publicClient } from "./chain.ts";
import type { PoolKey } from "./pool.ts";

const SELECTOR = toFunctionSelector("LiquidityOnlyViaVault()").slice(2);

/// Simulates adding liquidity to the vault pool directly (not through a vault). Returns whether the
/// hook blocked it. The PoolManager wraps hook reverts, so look for the hook's error selector in the data.
export async function tryDirectLiquidity(key: PoolKey, from: Address): Promise<{ blocked: boolean; message: string }> {
  try {
    await publicClient.simulateContract({
      account: from, address: deployment.liquidityRouter as Address, abi: liquidityRouterAbi, functionName: "modifyLiquidity",
      args: [key, { tickLower: -600, tickUpper: 600, liquidityDelta: 10n ** 18n, salt: `0x${"00".repeat(32)}` }, "0x"],
    });
    return { blocked: false, message: "The add would have gone through." };
  } catch (e) {
    let raw = "";
    if (e instanceof BaseError) e.walk((x) => { const d = (x as { data?: unknown; raw?: unknown }); if (typeof d.raw === "string") raw += d.raw; if (typeof d.data === "string") raw += d.data; return false; });
    raw += e instanceof Error ? e.message : "";
    const blocked = raw.toLowerCase().includes(SELECTOR);
    return { blocked, message: blocked ? "Reverted in beforeAddLiquidity: LiquidityOnlyViaVault()" : (e instanceof BaseError ? e.shortMessage : String(e)) };
  }
}
