import { useState } from "react";
import { decodeEventLog, type Hex } from "viem";
import { backtestAbi } from "../generated/abis.ts";
import { addresses, blockUrl, referencePoolId, txUrl } from "../lib/chain.ts";
import { friendly } from "../lib/errors.ts";
import { fmtNum } from "../lib/format.ts";
import { poolSlot } from "../lib/pool.ts";
import { fetchSample, windowStatus, type SampleProof } from "../lib/proofs.ts";
import { loadSamples, usePoll, type VaultData } from "../data.ts";
import { useWallet } from "../wallet.tsx";
import { BacktestChart } from "./charts.tsx";
import { Shield, Tile } from "./ui.tsx";

const SOURCE = ["none", "Brevis ZK proof", "On-chain history proof"] as const;
const BATCH = 12; // ≈ 7M gas per recordSamples transaction
const HISTORY = 8191; // EIP-2935 block-hash history

const FIRST_LIVE_TX = "0x00a98be46c0a1c7b25534b73ea237e4ee8c1ac68a7193a3175291735e4bd2599";

export function Backtest({ v, head }: { v: VaultData; head: bigint }) {
  const r = v.latest;
  const has = r.source !== 0;
  const { nonce } = useWallet();
  const samples = usePoll(
    () => (has ? loadSamples(r.referencePool, r.startBlock, (r.endBlock - r.startBlock) / (r.samples - 1)) : Promise.resolve(null)),
    [v.id, r.startBlock, has, nonce], 60_000,
  );
  return (
    <div className="grid main-side">
      <div className="card stack">
        <div className="row-between">
          <div>
            <h3>Range-fit backtest</h3>
            <p className="sub" style={{ margin: 0 }}>
              Would a range of this vault's maximum width ({v.vault.mandate.maxWidthTicks} ticks) have kept up with the market? Replays
              the reference pool (same pair, no hook) at 64 points.
            </p>
          </div>
          {has && <span className={`pill ${r.source === 2 ? "ok" : "accent"}`}><Shield size={13} /> {SOURCE[r.source]}</span>}
        </div>
        {has ? (
          <>
            <div className="tiles">
              <Tile label="Steps in range" value={`${fmtNum(Number(v.inRangeBps) / 100, 1)}%`} hint={`${r.inRangeCount} of ${r.samples - 1}`} />
              <Tile label="Biggest move" value={r.maxMoveTicks} hint="ticks between samples" />
              <Tile label="Total movement" value={fmtNum(r.sumMoveTicks, 0)} hint="ticks over the window" />
              <Tile label="Proven at" value={new Date(Number(r.verifiedAt) * 1000).toLocaleTimeString("en-US", { hour: "2-digit", minute: "2-digit" })} hint={`${new Date(Number(r.verifiedAt) * 1000).toLocaleDateString("en-US", { month: "short", day: "numeric" })} · ${r.samples} samples`} />
            </div>
            {samples.data ? <BacktestChart ticks={samples.data.map((s) => s.tick)} width={r.width} /> : <div className="note">Loading proven samples…</div>}
            <div className="chart-legend">
              <span><i style={{ background: "var(--accent)" }} />price path (proven)</span>
              <span><i style={{ background: "var(--ok)" }} />step stayed in range</span>
              <span><i style={{ background: "var(--bad)" }} />step left the range</span>
            </div>
            <div className="muted" style={{ fontSize: 13 }}>
              Window <a href={blockUrl(r.startBlock)} target="_blank" rel="noreferrer">#{r.startBlock}</a> → <a href={blockUrl(r.endBlock)} target="_blank" rel="noreferrer">#{r.endBlock}</a>,
              every {(r.endBlock - r.startBlock) / (r.samples - 1)} blocks. The window is fixed by the contract when the backtest is requested, so nobody can pick a calm stretch.
              {v.id === 0n && <> First live run: <a href={txUrl(FIRST_LIVE_TX)} target="_blank" rel="noreferrer">finalize tx ↗</a></>}
            </div>
          </>
        ) : (
          <div className="note">No backtest for this vault yet. Run one from the panel. Every number is proven from Unichain's own block hashes.</div>
        )}
      </div>
      <div className="stack">
        <RunBacktest v={v} head={head} />
        <div className="card stack" style={{ gap: 10 }}>
          <h3>How the proof works</h3>
          <ol className="muted" style={{ margin: 0, paddingLeft: 18, fontSize: 14, display: "grid", gap: 6 }}>
            <li>For each sample block, the browser fetches the block header and an <span className="mono">eth_getProof</span> of the pool's price slot.</li>
            <li>The contract hashes the header and compares it with the chain's own block hash (<span className="mono">BLOCKHASH</span> or EIP-2935, last 8191 blocks).</li>
            <li>It walks the Merkle-Patricia proofs from that header's state root to the PoolManager's storage and reads the tick.</li>
            <li>It computes the stats itself. No oracle, no trusted relayer.</li>
          </ol>
          <div className="faint" style={{ fontSize: 12.5 }}>On chains Brevis serves, the same stats can arrive as a Brevis ZK proof (circuit in <span className="mono">circuit/</span>); both paths share the same checks.</div>
        </div>
      </div>
    </div>
  );
}

type Stage = { label: string; done: number; total: number } | null;

function RunBacktest({ v, head }: { v: VaultData; head: bigint }) {
  const { account, write, connect, notify } = useWallet();
  const storeKey = `veilvault:backtest:${addresses.backtest.toLowerCase()}:${v.id}`;
  const [req, setReq] = useState<number | null>(() => {
    try { const s = localStorage.getItem(storeKey); return s ? Number(s) : null; } catch { return null; }
  });
  const [stage, setStage] = useState<Stage>(null);
  const [busy, setBusy] = useState(false);
  const resumable = req !== null && req > v.latest.startBlock && Number(head) - req < HISTORY - 200;
  const slot: Hex = poolSlot(referencePoolId);

  const run = async (resume: boolean) => {
    if (!account) return connect();
    setBusy(true);
    try {
      let start = req;
      if (!resume || start === null) {
        setStage({ label: "Requesting a window", done: 0, total: 1 });
        const rc = await write({ address: addresses.backtest, abi: backtestAbi, functionName: "requestBacktest", args: [v.id], label: "Request backtest" });
        if (!rc) return;
        for (const log of rc.logs) {
          try {
            const ev = decodeEventLog({ abi: backtestAbi, data: log.data, topics: log.topics });
            if (ev.eventName === "BacktestRequested") start = ev.args.startBlock;
          } catch { /* other events */ }
        }
        if (start === null) throw new Error("No BacktestRequested event.");
        setReq(start);
        try { localStorage.setItem(storeKey, String(start)); } catch { /* optional */ }
      }
      const status = await windowStatus(slot, start!, v.step);
      const missing = status.filter((s) => !s.recorded).map((s) => s.blockNumber);
      const proofs: SampleProof[] = [];
      setStage({ label: "Fetching proofs from Unichain", done: 0, total: missing.length });
      for (let i = 0; i < missing.length; i += 8) {
        proofs.push(...(await Promise.all(missing.slice(i, i + 8).map((b) => fetchSample(b, slot)))));
        setStage({ label: "Fetching proofs from Unichain", done: proofs.length, total: missing.length });
      }
      const batches = Math.ceil(proofs.length / BATCH);
      for (let b = 0; b < batches; b++) {
        setStage({ label: "Recording proofs on-chain", done: b, total: batches });
        const rc = await write({ address: addresses.backtest, abi: backtestAbi, functionName: "recordSamples", args: [slot, proofs.slice(b * BATCH, (b + 1) * BATCH)], label: `Record proofs ${b + 1}/${batches}` });
        if (!rc) return;
      }
      setStage({ label: "Computing the result on-chain", done: 0, total: 1 });
      const rc = await write({ address: addresses.backtest, abi: backtestAbi, functionName: "finalizeFromHistory", args: [v.id, start!], label: "Finalize backtest" });
      if (rc) {
        setStage({ label: "Done", done: 1, total: 1 });
        setReq(null);
        try { localStorage.removeItem(storeKey); } catch { /* optional */ }
      }
    } catch (e) {
      notify({ kind: "error", title: "Backtest", body: friendly(e) });
    } finally {
      setBusy(false);
    }
  };

  const recordedNote = `${Math.ceil(64 / BATCH) + 2} wallet confirmations, roughly 40–60M gas in total, a tiny amount of testnet ETH.`;
  return (
    <div className="card stack">
      <div>
        <h3>Run a new backtest</h3>
        <p className="sub" style={{ margin: 0 }}>Anyone can. The contract picks the last 64 grid blocks (every {v.step} blocks); your browser proves them.</p>
      </div>
      {stage && (
        <div className="stack" style={{ gap: 6 }}>
          <div className="row-between" style={{ fontSize: 14 }}><span>{stage.label}</span><span className="num muted">{stage.done}/{stage.total}</span></div>
          <div className="progress"><div style={{ width: `${(stage.total ? stage.done / stage.total : 1) * 100}%` }} /></div>
        </div>
      )}
      <button className="btn primary big" disabled={busy} onClick={() => run(false)}>{busy ? "Working…" : account ? "Request & prove" : "Connect wallet"}</button>
      {resumable && !busy && <button className="btn" onClick={() => run(true)}>Resume window #{req}</button>}
      <div className="faint" style={{ fontSize: 12.5 }}>{recordedNote} Samples already proven by anyone are reused.</div>
    </div>
  );
}

