import { useState } from "react";
import type { VaultData } from "../data.ts";
import { tryDirectLiquidity } from "../lib/guard.ts";
import { useWallet } from "../wallet.tsx";
import { Lock, Shield } from "./ui.tsx";

export function Guards({ v, head }: { v: VaultData; head: bigint }) {
  const { account } = useWallet();
  const [probe, setProbe] = useState<{ blocked: boolean; message: string } | "busy" | null>(null);
  const m = v.vault.mandate;
  const sameBlock = v.blockStart.blockNumber === head;
  const drift = Math.abs(v.slot0.tick - v.blockStart.tick);
  return (
    <div className="grid" style={{ gridTemplateColumns: "repeat(auto-fit, minmax(250px, 1fr))" }}>
      <div className="card stack" style={{ gap: 8 }}>
        <span className="pill accent" style={{ justifySelf: "start" }}><Lock size={13} /> Hidden plan</span>
        <h3>Nothing to front-run</h3>
        <p className="muted" style={{ margin: 0, fontSize: 14 }}>
          The curator commits only a salted hash. Bots can see that a move is coming, but not the new range, so they can't trade ahead of it.
        </p>
      </div>
      <div className="card stack" style={{ gap: 8 }}>
        <span className="pill accent" style={{ justifySelf: "start" }}><Shield size={13} /> One transaction</span>
        <h3>Check and move together</h3>
        <p className="muted" style={{ margin: 0, fontSize: 14 }}>
          Reveal checks the hash, the mandate and the committed price band, then moves the liquidity in the same transaction. If the price was
          pushed outside the band, the move reverts instead of running at a bad price. Nobody can squeeze a trade between the check and the move.
        </p>
      </div>
      <div className="card stack" style={{ gap: 8 }}>
        <span className="pill accent" style={{ justifySelf: "start" }}><Shield size={13} /> In-block guard</span>
        <h3>Pushed price? Revert.</h3>
        <p className="muted" style={{ margin: 0, fontSize: 14 }}>
          The hook records the price at each block's first swap. A commit or reveal in a block where the price has since moved more than {m.maxBlockDeviationTicks} ticks reverts.
        </p>
        <div className="panel kv" style={{ fontSize: 13 }}>
          <dt>First swap seen</dt><dd>block {v.blockStart.blockNumber.toString()}{sameBlock ? " (this block)" : ""}</dd>
          <dt>Tick then → now</dt><dd>{v.blockStart.tick} → {v.slot0.tick}</dd>
          <dt>Same-block drift</dt><dd>{sameBlock ? `${drift} / ${m.maxBlockDeviationTicks}` : "n/a (new block)"}</dd>
        </div>
      </div>
      <div className="card stack" style={{ gap: 8 }}>
        <span className="pill accent" style={{ justifySelf: "start" }}><Shield size={13} /> Vault-only liquidity</span>
        <h3>No outside liquidity</h3>
        <p className="muted" style={{ margin: 0, fontSize: 14 }}>
          <span className="mono">beforeAddLiquidity</span> blocks everyone except the hook, so a bot can't park just-in-time liquidity next to the vault's range.
        </p>
        <button className="btn soft" disabled={probe === "busy"} onClick={async () => { setProbe("busy"); setProbe(await tryDirectLiquidity(v.vault.key, account ?? "0x000000000000000000000000000000000000dEaD")); }}>
          {probe === "busy" ? "Simulating…" : "Try adding liquidity directly"}
        </button>
        {probe && probe !== "busy" && <div className={`note ${probe.blocked ? "ok" : "bad"}`}>{probe.blocked ? "Blocked. " : ""}{probe.message}</div>}
      </div>
    </div>
  );
}
