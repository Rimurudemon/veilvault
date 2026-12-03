import { useEffect, useRef, useState } from "react";
import { maxUint256, type Address, type Hex } from "viem";
import { backtestAbi, erc20Abi, hookAbi } from "./generated/abis.ts";
import { addresses, publicClient } from "./lib/chain.ts";
import { poolId, poolSlot, readSlot0, sqrtPriceToPrice } from "./lib/pool.ts";

/// Polls `fn` every `ms` and whenever `deps` change. Keeps the last good value on errors.
export function usePoll<T>(fn: () => Promise<T>, deps: unknown[], ms = 5000) {
  const [data, setData] = useState<T>();
  const [error, setError] = useState<string>();
  const fnRef = useRef(fn);
  fnRef.current = fn;
  useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout>;
    const run = async () => {
      try {
        const v = await fnRef.current();
        if (alive) { setData(v); setError(undefined); }
      } catch (e) {
        if (alive) setError(e instanceof Error ? e.message : String(e));
      }
      if (alive) timer = setTimeout(run, ms);
    };
    run();
    return () => { alive = false; clearTimeout(timer); };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, deps);
  return { data, error };
}

const hook = { address: addresses.hook, abi: hookAbi } as const;
const backtest = { address: addresses.backtest, abi: backtestAbi } as const;

export async function loadChainHead() {
  const b = await publicClient.getBlock();
  return { number: b.number, timestamp: Number(b.timestamp) };
}

export async function loadVault(id: bigint) {
  const [vault, totals, nav, vaultCount, latest, inRangeBps, step] = await publicClient.multicall({
    contracts: [
      { ...hook, functionName: "getVault", args: [id] },
      { ...hook, functionName: "vaultTotals", args: [id] },
      { ...hook, functionName: "navPerShare", args: [id] },
      { ...hook, functionName: "vaultCount" },
      { ...backtest, functionName: "latest", args: [id] },
      { ...backtest, functionName: "inRangeBps", args: [id] },
      { ...backtest, functionName: "step" },
    ],
    allowFailure: false,
  });
  const pid = poolId(vault.key);
  const [slot0, blockStart, records] = await Promise.all([
    readSlot0(pid),
    publicClient.readContract({ ...hook, functionName: "blockStartTick", args: [pid] }),
    vault.planCount === 0
      ? Promise.resolve([])
      : publicClient.multicall({
          contracts: Array.from({ length: vault.planCount }, (_, i) => ({
            ...hook, functionName: "getRecord" as const, args: [id, BigInt(i)] as const,
          })),
          allowFailure: false,
        }),
  ]);
  const price = sqrtPriceToPrice(slot0.sqrtPriceX96);
  const tvl1 = (Number(totals[0]) * price + Number(totals[1])) / 1e18; // in token1
  return {
    id, vault, poolId: pid, totals, nav, vaultCount, latest, inRangeBps, step: Number(step),
    slot0, price, tvl1, blockStart: { blockNumber: blockStart[0], tick: blockStart[1] }, records,
  };
}
export type VaultData = Awaited<ReturnType<typeof loadVault>>;
export type VaultRecord = VaultData["records"][number];

export async function loadAccount(id: bigint, account: Address) {
  const t0 = { address: addresses.token0, abi: erc20Abi } as const;
  const t1 = { address: addresses.token1, abi: erc20Abi } as const;
  const [bal0, bal1, allow0, allow1, allowSwap0, allowSwap1, shares, eth] = await Promise.all([
    publicClient.multicall({
      contracts: [
        { ...t0, functionName: "balanceOf", args: [account] },
        { ...t1, functionName: "balanceOf", args: [account] },
        { ...t0, functionName: "allowance", args: [account, addresses.hook] },
        { ...t1, functionName: "allowance", args: [account, addresses.hook] },
        { ...t0, functionName: "allowance", args: [account, addresses.swapRouter] },
        { ...t1, functionName: "allowance", args: [account, addresses.swapRouter] },
        { ...hook, functionName: "sharesOf", args: [id, account] },
      ],
      allowFailure: false,
    }),
    publicClient.getBalance({ address: account }),
  ]).then(([r, e]) => [...r, e] as const);
  return { bal0, bal1, allow0, allow1, allowSwap0, allowSwap1, shares, eth };
}
export type AccountData = Awaited<ReturnType<typeof loadAccount>>;

/// Ticks of the reference pool proven on-chain for a backtest window (unrecorded samples are null).
export async function loadSamples(refPool: Hex, startBlock: number, step: number) {
  const slot = poolSlot(refPool);
  const blocks = Array.from({ length: 64 }, (_, i) => BigInt(startBlock + i * step));
  const res = await publicClient.multicall({
    contracts: blocks.map((b) => ({ ...backtest, functionName: "samples" as const, args: [slot, b] as const })),
    allowFailure: false,
  });
  return res.map(([recorded, tick], i) => ({ block: blocks[i], tick: recorded ? tick : null }));
}

export const MAX = maxUint256;
