import { test } from "node:test";
import assert from "node:assert/strict";
import { hookAbi } from "../generated/abis.ts";
import { addresses, publicClient } from "./chain.ts";
import { tryDirectLiquidity } from "./guard.ts";

test("adding liquidity to the vault pool directly is blocked by the hook", async () => {
  const v = await publicClient.readContract({ address: addresses.hook, abi: hookAbi, functionName: "getVault", args: [0n] });
  const r = await tryDirectLiquidity(v.key, "0x000000000000000000000000000000000000dEaD");
  assert.equal(r.blocked, true, r.message);
});
