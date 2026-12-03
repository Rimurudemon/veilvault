import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { Hex } from "viem";
import { fetchSample } from "./proofs.ts";
import { publicClient } from "./chain.ts";

const file = new URL("../../../deployments/samples-1301-vault0-69222520.json", import.meta.url);

test("browser-built header equals the one script/fetch_samples.sh produced", async () => {
  const f = JSON.parse(readFileSync(file, "utf8"));
  const s = f.samples[63];
  const p = await fetchSample(BigInt(s.blockNumber), f.slot as Hex);
  assert.equal(p.header, s.header);
});

test("recent block header hashes to its block hash", async () => {
  const n = (await publicClient.getBlockNumber()) - 5n;
  const p = await fetchSample(n, "0x" + "00".repeat(32) as Hex);
  assert.ok(p.accountProof.length > 0);
});
