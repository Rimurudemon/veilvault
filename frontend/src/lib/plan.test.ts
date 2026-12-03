// Checks the browser-side helpers against the live Unichain Sepolia contracts (read-only calls).
//   npm test
import { test } from "node:test";
import assert from "node:assert/strict";
import { hookAbi, backtestAbi } from "../generated/abis.ts";
import { addresses, chain, publicClient, referencePoolId } from "./chain.ts";
import { planHash, randomSalt } from "./plan.ts";
import { poolId, poolSlot, readSlot0 } from "./pool.ts";

test("planHash matches VeilVaultHook.planHash (dummy plan)", async () => {
  const plan = { tickLower: -600, tickUpper: 600, bandLowerTick: -60, bandUpperTick: 60 };
  const salt = randomSalt();
  const onChain = await publicClient.readContract({
    address: addresses.hook, abi: hookAbi, functionName: "planHash", args: [0n, 3n, plan, salt],
  });
  assert.equal(planHash(chain.id, addresses.hook, 0n, 3n, plan, salt), onChain);
});

test("poolId and poolSlot match the deployment and VeilVaultBacktest.poolSlot", async () => {
  const v = await publicClient.readContract({ address: addresses.hook, abi: hookAbi, functionName: "getVault", args: [0n] });
  const id = poolId(v.key);
  const ref = poolId({ ...v.key, fee: 500, tickSpacing: 10, hooks: "0x0000000000000000000000000000000000000000" });
  assert.equal(ref, referencePoolId);
  const slot = await publicClient.readContract({ address: addresses.backtest, abi: backtestAbi, functionName: "poolSlot", args: [id] });
  assert.equal(poolSlot(id), slot);
  const s0 = await readSlot0(id);
  assert.ok(s0.sqrtPriceX96 > 0n);
});
