import { encodeAbiParameters, keccak256, toHex, type Address, type Hex } from "viem";

export type Plan = { tickLower: number; tickUpper: number; bandLowerTick: number; bandUpperTick: number };
export type SavedPlan = { chainId: number; hook: Address; vaultId: string; planId: string; plan: Plan; salt: Hex; commitHash: Hex };

/// Same as VeilVaultHook.planHash, computed locally so the plan never leaves the browser before reveal
/// (an eth_call would send it to the RPC provider).
export function planHash(chainId: number, hook: Address, vaultId: bigint, planId: bigint, plan: Plan, salt: Hex): Hex {
  return keccak256(
    encodeAbiParameters(
      [
        { type: "uint256" },
        { type: "address" },
        { type: "uint256" },
        { type: "uint256" },
        {
          type: "tuple",
          components: [
            { name: "tickLower", type: "int24" },
            { name: "tickUpper", type: "int24" },
            { name: "bandLowerTick", type: "int24" },
            { name: "bandUpperTick", type: "int24" },
          ],
        },
        { type: "bytes32" },
      ],
      [BigInt(chainId), hook, vaultId, planId, plan, salt],
    ),
  );
}

export function randomSalt(): Hex {
  return toHex(crypto.getRandomValues(new Uint8Array(32)));
}

const key = (hook: Address, vaultId: bigint, planId: bigint) => `veilvault:plan:${hook.toLowerCase()}:${vaultId}:${planId}`;

export function savePlan(p: SavedPlan) {
  try {
    localStorage.setItem(key(p.hook, BigInt(p.vaultId), BigInt(p.planId)), JSON.stringify(p));
  } catch {
    /* storage unavailable: the user still has the downloaded backup */
  }
}

export function loadPlan(hook: Address, vaultId: bigint, planId: bigint): SavedPlan | null {
  try {
    const s = localStorage.getItem(key(hook, vaultId, planId));
    return s ? (JSON.parse(s) as SavedPlan) : null;
  } catch {
    return null;
  }
}

export function downloadPlan(p: SavedPlan) {
  const blob = new Blob([JSON.stringify(p, null, 2)], { type: "application/json" });
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = `veilvault-plan-vault${p.vaultId}-plan${p.planId}.json`;
  a.click();
  URL.revokeObjectURL(a.href);
}
