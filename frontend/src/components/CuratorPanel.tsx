import { useEffect, useState } from "react";
import { decodeEventLog, type Hex } from "viem";
import { hookAbi } from "../generated/abis.ts";
import { addresses, chain } from "../lib/chain.ts";
import { fmtDuration, fmtNum, short } from "../lib/format.ts";
import { downloadPlan, loadPlan, planHash, randomSalt, savePlan, type Plan, type SavedPlan } from "../lib/plan.ts";
import { tickToPrice } from "../lib/pool.ts";
import type { VaultData } from "../data.ts";
import { useWallet } from "../wallet.tsx";
import { AddrLink, Check, Lock } from "./ui.tsx";

const snap = (t: number, s: number) => Math.round(t / s) * s;

/// Same checks as VeilVaultHook._checkPlan, at a given tick.
export function planChecks(v: VaultData, p: Plan, tick: number) {
  const m = v.vault.mandate, s = v.vault.key.tickSpacing;
  const center = Math.trunc((p.tickLower + p.tickUpper) / 2);
  return [
    { ok: p.tickLower < p.tickUpper && p.tickLower % s === 0 && p.tickUpper % s === 0, text: `Range ticks ordered, multiples of ${s}` },
    { ok: p.tickUpper - p.tickLower <= m.maxWidthTicks, text: `Width ${p.tickUpper - p.tickLower} ≤ ${m.maxWidthTicks} ticks` },
    { ok: Math.abs(center - tick) <= m.maxCenterDistanceTicks, text: `Middle within ${m.maxCenterDistanceTicks} ticks of price (now ${Math.abs(center - tick)})` },
    { ok: p.bandLowerTick <= p.bandUpperTick && p.bandUpperTick - p.bandLowerTick <= m.maxBandWidthTicks, text: `Safety band ≤ ${m.maxBandWidthTicks} ticks wide` },
    { ok: tick >= p.bandLowerTick && tick <= p.bandUpperTick, text: `Price (tick ${tick}) inside the safety band` },
  ];
}

function Checklist({ items }: { items: { ok: boolean; text: string }[] }) {
  return (
    <div className="stack" style={{ gap: 6 }}>
      {items.map((c) => (
        <div key={c.text} className="row" style={{ fontSize: 13.5, color: c.ok ? "var(--ok)" : "var(--bad)", flexWrap: "nowrap" }}>
          <span style={{ width: 16, flex: "none" }}>{c.ok ? <Check size={14} /> : "✕"}</span><span>{c.text}</span>
        </div>
      ))}
    </div>
  );
}

function useNow(chainTs: number) {
  const [offset] = useState(() => chainTs - Date.now() / 1000);
  const [now, setNow] = useState(chainTs);
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now() / 1000 + offset), 1000);
    return () => clearInterval(t);
  }, [offset]);
  return Math.max(now, chainTs);
}

export function CuratorPanel({ v, chainTs, onCreated }: { v: VaultData; chainTs: number; onCreated: (id: bigint) => void }) {
  const { account } = useWallet();
  const isCurator = !!account && account.toLowerCase() === v.vault.curator.toLowerCase();
  const last = v.records.length ? v.records[v.records.length - 1] : undefined;
  const pending = last?.status === 1;
  return (
    <div className="grid cols-2">
      <div className="card stack">
        <div className="row-between">
          <div>
            <h3>{pending ? "A plan is sealed" : "Next move"}</h3>
            <p className="sub" style={{ margin: 0 }}>Curator <AddrLink a={v.vault.curator} /> {isCurator && <span className="pill accent" style={{ marginLeft: 6 }}>you</span>}</p>
          </div>
          {pending ? <span className="pill accent"><Lock size={13} /> Committed</span> : <span className="pill">No pending plan</span>}
        </div>
        {pending ? <Pending v={v} chainTs={chainTs} isCurator={isCurator} /> : isCurator ? <CommitForm v={v} chainTs={chainTs} /> : (
          <div className="note">
            When the curator commits, only a fingerprint (hash) of the plan appears here. The new range stays hidden until the
            reveal transaction, which checks it and moves the liquidity in one step. {account ? "Create your own vault to try the curator flow." : "Connect a wallet to try the curator flow on your own vault."}
          </div>
        )}
      </div>
      <CreateVault v={v} onCreated={onCreated} />
    </div>
  );
}

function Pending({ v, chainTs, isCurator }: { v: VaultData; chainTs: number; isCurator: boolean }) {
  const { write, account } = useWallet();
  const now = useNow(chainTs);
  const planId = BigInt(v.records.length - 1);
  const r = v.records[v.records.length - 1];
  const m = v.vault.mandate;
  const earliest = Number(r.committedAt) + m.minCommitDelay;
  const deadline = earliest + m.executionWindow;
  const moveReady = v.vault.lastExecutedAt === 0n || now >= Number(v.vault.lastExecutedAt) + m.minMoveInterval;
  const [saved, setSaved] = useState<SavedPlan | null>(() => loadPlan(addresses.hook, v.id, planId));
  const [show, setShow] = useState(false);
  const phase = now < earliest ? "wait" : now <= deadline ? "open" : "expired";
  const progress = phase === "wait" ? 1 - (earliest - now) / m.minCommitDelay : phase === "open" ? 1 - (deadline - now) / m.executionWindow : 1;

  const importFile = async (f: File) => {
    try {
      const p = JSON.parse(await f.text()) as SavedPlan;
      if (planHash(chain.id, addresses.hook, v.id, planId, p.plan, p.salt) !== r.commitHash) throw new Error("This backup doesn't match the commitment.");
      savePlan(p);
      setSaved(p);
    } catch (e) {
      alert(e instanceof Error ? e.message : String(e));
    }
  };

  return (
    <div className="stack">
      <div className="sealed stack" style={{ gap: 8 }}>
        <div className="row" style={{ color: "var(--accent)", fontWeight: 560 }}><Lock /> Plan #{planId.toString()} · contents hidden</div>
        <div className="mono" style={{ fontSize: 13, wordBreak: "break-all" }}>{r.commitHash}</div>
        <div className="muted" style={{ fontSize: 13 }}>Committed at tick {r.tickAtCommit}. Bots see that a move is coming, but not where, so there's nothing to front-run.</div>
      </div>
      <div className="stack" style={{ gap: 6 }}>
        <div className="row-between" style={{ fontSize: 14 }}>
          <span>{phase === "wait" ? "Reveal opens in" : phase === "open" ? "Reveal window closes in" : "Window closed"}</span>
          <strong className="num">{phase === "wait" ? fmtDuration(earliest - now) : phase === "open" ? fmtDuration(deadline - now) : "expired"}</strong>
        </div>
        <div className="progress"><div style={{ width: `${Math.min(100, progress * 100)}%`, background: phase === "open" ? "var(--ok)" : phase === "expired" ? "var(--bad)" : undefined }} /></div>
      </div>
      {isCurator && saved && (
        <div className="panel stack" style={{ gap: 8 }}>
          <div className="row-between"><strong style={{ fontSize: 14 }}>Your sealed plan (only in this browser)</strong><button className="linkbtn" onClick={() => setShow(!show)}>{show ? "Hide" : "Show"}</button></div>
          {show && (
            <div className="kv" style={{ fontSize: 13.5 }}>
              <dt>New range</dt><dd>{saved.plan.tickLower} → {saved.plan.tickUpper}</dd>
              <dt>Price range</dt><dd>{fmtNum(tickToPrice(saved.plan.tickLower), 4)} – {fmtNum(tickToPrice(saved.plan.tickUpper), 4)}</dd>
              <dt>Safety band</dt><dd>tick {saved.plan.bandLowerTick} … {saved.plan.bandUpperTick}</dd>
            </div>
          )}
          <Checklist items={planChecks(v, saved.plan, v.slot0.tick)} />
          {!moveReady && <div className="note warn">The last move was under {fmtDuration(m.minMoveInterval)} ago; wait before revealing.</div>}
        </div>
      )}
      {isCurator && !saved && phase !== "expired" && (
        <div className="note warn">
          This browser doesn't have the plan for this commitment. Import your backup file to reveal it:
          <input type="file" accept="application/json" style={{ marginTop: 8, display: "block" }} onChange={(e) => e.target.files?.[0] && importFile(e.target.files[0])} />
        </div>
      )}
      <div className="row">
        {saved && phase !== "expired" && (
          <button className="btn primary" style={{ flex: 1 }} disabled={phase !== "open" || !account || !moveReady}
            onClick={() => write({ address: addresses.hook, abi: hookAbi, functionName: "reveal", args: [v.id, saved.plan, saved.salt], label: `Reveal & execute plan #${planId}` })}>
            {phase === "wait" ? `Reveal in ${fmtDuration(earliest - now)}` : "Reveal & execute"}
          </button>
        )}
        {(phase === "expired" || isCurator) && (
          <button className="btn danger" disabled={!account} style={phase === "expired" ? { flex: 1 } : undefined}
            onClick={() => write({ address: addresses.hook, abi: hookAbi, functionName: "expire", args: [v.id], label: `Expire plan #${planId}` })}>
            {phase === "expired" ? "Mark expired (anyone can)" : "Give up"}
          </button>
        )}
      </div>
      {isCurator && saved && <button className="linkbtn" onClick={() => downloadPlan(saved)}>Download plan backup again</button>}
    </div>
  );
}

function CommitForm({ v, chainTs }: { v: VaultData; chainTs: number }) {
  const { write } = useWallet();
  const m = v.vault.mandate, s = v.vault.key.tickSpacing, tick = v.slot0.tick;
  const recenter = (): Plan => {
    const half = Math.floor(m.maxWidthTicks / 2 / s) * s;
    const c = snap(tick, s);
    const bh = Math.floor(m.maxBandWidthTicks / 2);
    return { tickLower: c - half, tickUpper: c + half, bandLowerTick: tick - bh, bandUpperTick: tick + bh };
  };
  const [p, setP] = useState<Plan>(recenter);
  const now = useNow(chainTs);
  const checks = planChecks(v, p, tick);
  const set = (k: keyof Plan) => (e: React.ChangeEvent<HTMLInputElement>) => setP({ ...p, [k]: Number(e.target.value) });
  const commit = async () => {
    const planId = BigInt(v.vault.planCount);
    const salt = randomSalt();
    const commitHash: Hex = planHash(chain.id, addresses.hook, v.id, planId, p, salt);
    const saved: SavedPlan = { chainId: chain.id, hook: addresses.hook, vaultId: v.id.toString(), planId: planId.toString(), plan: p, salt, commitHash };
    savePlan(saved);
    downloadPlan(saved); // a backup: without plan + salt the commitment can't be revealed
    await write({ address: addresses.hook, abi: hookAbi, functionName: "commit", args: [v.id, commitHash], label: `Commit plan #${planId}` });
  };
  const earliest = now + m.minCommitDelay;
  return (
    <div className="stack">
      <div className="row-between">
        <span style={{ fontSize: 14 }} className="muted">Plan your next range. Only its hash goes on-chain now.</span>
        <button className="btn sm" onClick={() => setP(recenter())}>Recenter on price</button>
      </div>
      <div className="form-grid">
        <label>Lower tick<input className="small-input" type="number" step={s} value={p.tickLower} onChange={set("tickLower")} /></label>
        <label>Upper tick<input className="small-input" type="number" step={s} value={p.tickUpper} onChange={set("tickUpper")} /></label>
        <label>Band lower tick<input className="small-input" type="number" value={p.bandLowerTick} onChange={set("bandLowerTick")} /></label>
        <label>Band upper tick<input className="small-input" type="number" value={p.bandUpperTick} onChange={set("bandUpperTick")} /></label>
      </div>
      <div className="muted" style={{ fontSize: 13 }}>
        Price range {fmtNum(tickToPrice(p.tickLower), 4)} – {fmtNum(tickToPrice(p.tickUpper), 4)}. The band says "only run this if the price is
        still here", so a pushed price makes the plan revert instead of trading at a bad price.
      </div>
      <Checklist items={checks} />
      <div className="note">Checked again at reveal, against the price then. You can reveal from {fmtDuration(m.minCommitDelay)} after committing (≈ {new Date(earliest * 1000).toLocaleTimeString()}) for {fmtDuration(m.executionWindow)}. The plan and its random salt are saved in this browser and downloaded as a backup.</div>
      <button className="btn primary big" onClick={commit} disabled={!checks.slice(0, 4).every((c) => c.ok)}>Seal &amp; commit plan</button>
    </div>
  );
}

function CreateVault({ v, onCreated }: { v: VaultData; onCreated: (id: bigint) => void }) {
  const { account, write, connect } = useWallet();
  const s = v.vault.key.tickSpacing, tick = v.slot0.tick;
  const [m, setM] = useState({ ...v.vault.mandate, minCommitDelay: 120, minMoveInterval: 120, executionWindow: 1800 });
  const half = 600;
  const create = async () => {
    const c = snap(tick, s);
    const r = await write({ address: addresses.hook, abi: hookAbi, functionName: "createVault", args: [v.vault.key, m, c - half, c + half], label: "Create vault" });
    if (!r) return;
    for (const log of r.logs) {
      try {
        const ev = decodeEventLog({ abi: hookAbi, data: log.data, topics: log.topics });
        if (ev.eventName === "VaultCreated") onCreated(ev.args.vaultId);
      } catch { /* other events */ }
    }
  };
  const num = (k: keyof typeof m) => (e: React.ChangeEvent<HTMLInputElement>) => setM({ ...m, [k]: Number(e.target.value) });
  return (
    <div className="card stack">
      <div>
        <h3>Become a curator</h3>
        <p className="sub" style={{ margin: 0 }}>Open your own vault on the same pool with a public mandate, then try commit → reveal yourself.</p>
      </div>
      <div className="form-grid">
        <label>Max range width (ticks)<input className="small-input" type="number" value={m.maxWidthTicks} onChange={num("maxWidthTicks")} /></label>
        <label>Max distance from price<input className="small-input" type="number" value={m.maxCenterDistanceTicks} onChange={num("maxCenterDistanceTicks")} /></label>
        <label>Max safety band (ticks)<input className="small-input" type="number" value={m.maxBandWidthTicks} onChange={num("maxBandWidthTicks")} /></label>
        <label>Max in-block move (ticks)<input className="small-input" type="number" value={m.maxBlockDeviationTicks} onChange={num("maxBlockDeviationTicks")} /></label>
        <label>Wait before reveal (s)<input className="small-input" type="number" value={m.minCommitDelay} onChange={num("minCommitDelay")} /></label>
        <label>Reveal window (s)<input className="small-input" type="number" value={m.executionWindow} onChange={num("executionWindow")} /></label>
        <label>Performance fee (bps)<input className="small-input" type="number" value={m.performanceFeeBps} onChange={num("performanceFeeBps")} /></label>
        <label>Min time between moves (s)<input className="small-input" type="number" value={m.minMoveInterval} onChange={num("minMoveInterval")} /></label>
      </div>
      <div className="muted" style={{ fontSize: 13 }}>Starts with range {snap(tick, s) - half} → {snap(tick, s) + half} around the current price (tick {tick}). The mandate is fixed forever once created; LPs read it before depositing.</div>
      {account ? <button className="btn soft big" onClick={create}>Create vault</button> : <button className="btn primary big" onClick={connect}>Connect wallet</button>}
      <div className="faint" style={{ fontSize: 12.5 }}>Hook {short(addresses.hook)} · the hook is the only liquidity provider in this pool.</div>
    </div>
  );
}
