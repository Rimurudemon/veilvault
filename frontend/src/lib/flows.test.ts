// Simulates the transactions the frontend sends, as the deployer (vault 0's curator), against the live
// chain. Read-only: eth_call / eth_estimateGas, nothing is signed or broadcast.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseUnits, type Hex } from "viem";
import { backtestAbi, hookAbi, swapRouterAbi } from "../generated/abis.ts";
import { deployment } from "../generated/deployment.ts";
import { addresses, chain, publicClient, referencePoolId } from "./chain.ts";
import { planHash, randomSalt } from "./plan.ts";
import { MIN_SQRT_PRICE, poolSlot } from "./pool.ts";
import { fetchSample } from "./proofs.ts";

const deployer = "0x904829EE7fe2c62ce895899bB0Ac8A2F8607d2aE" as const;
const getVault = () => publicClient.readContract({ address: addresses.hook, abi: hookAbi, functionName: "getVault", args: [0n] });

test("deposit, withdraw and commit simulate for vault 0's curator", async () => {
  const dep = await publicClient.simulateContract({
    account: deployer, address: addresses.hook, abi: hookAbi, functionName: "deposit", args: [0n, parseUnits("10", 18), parseUnits("10", 18), 0n],
  });
  assert.ok(dep.result[0] > 0n);
  const wd = await publicClient.simulateContract({
    account: deployer, address: addresses.hook, abi: hookAbi, functionName: "withdraw", args: [0n, parseUnits("1", 18), 0n, 0n],
  });
  assert.ok(wd.result[0] + wd.result[1] > 0n);
  const v = await getVault();
  const plan = { tickLower: -600, tickUpper: 600, bandLowerTick: -60, bandUpperTick: 60 };
  const h = planHash(chain.id, addresses.hook, 0n, BigInt(v.planCount), plan, randomSalt());
  const c = await publicClient.simulateContract({ account: deployer, address: addresses.hook, abi: hookAbi, functionName: "commit", args: [0n, h] });
  assert.equal(c.result, BigInt(v.planCount));
});

test("swap through the vault pool simulates", async (t) => {
  const v = await getVault();
  try {
    const s = await publicClient.simulateContract({
      account: deployer, address: addresses.swapRouter, abi: swapRouterAbi, functionName: "swap",
      args: [v.key, { zeroForOne: true, amountSpecified: -parseUnits("1", 18), sqrtPriceLimitX96: MIN_SQRT_PRICE + 1n }, { takeClaims: false, settleUsingBurn: false }, "0x"],
    });
    assert.ok(s.result !== 0n);
  } catch (e) {
    t.diagnostic(`swap simulation failed (allowance to router?): ${(e as Error).message.split("\n")[0]}`);
    throw e;
  }
});

test("recordSamples with a batch of 12 browser-built proofs (incl. EIP-2935 range) fits in gas", async (t) => {
  const head = await publicClient.getBlockNumber();
  const slot: Hex = poolSlot(referencePoolId);
  // 12 blocks from ~3000 to ~2780 blocks ago: beyond BLOCKHASH's 256, inside EIP-2935's 8191. Offset 7 so
  // they're not on any backtest grid (nothing recorded yet, so the full cost is measured).
  const blocks = Array.from({ length: 12 }, (_, i) => head - 3000n + BigInt(i * 20) + 7n);
  const proofs = await Promise.all(blocks.map((b) => fetchSample(b, slot)));
  const args = [slot, proofs] as const;
  const gas = await publicClient.estimateContractGas({ account: deployer, address: addresses.backtest, abi: backtestAbi, functionName: "recordSamples", args });
  t.diagnostic(`recordSamples(12) gas estimate: ${gas}`);
  assert.ok(gas < 20_000_000n, `gas ${gas}`);
  assert.equal(deployment.backtest.toLowerCase(), addresses.backtest.toLowerCase());
});
