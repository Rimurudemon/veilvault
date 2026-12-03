import type { VaultData } from "../data.ts";
import { fmt, fmtTime, short, signedPct } from "../lib/format.ts";
import { Tile } from "./ui.tsx";

const STATUS = ["–", "Committed", "Executed", "Expired"] as const;
const CLS = ["", "accent", "ok", "bad"] as const;

export function TrackRecord({ v }: { v: VaultData }) {
  const recs = v.records.map((r, i) => ({ ...r, i }));
  const scored = recs.filter((r) => r.scored && r.navPerShareAtCommit > 0n);
  const edge = (r: (typeof recs)[number]) => {
    const c = Number(r.navPerShareAtCommit);
    return { vault: Number(r.navPerShareAtClose) / c - 1, hold: Number(r.holdPerShareAtClose) / c - 1 };
  };
  const beat = scored.filter((r) => { const e = edge(r); return e.vault >= e.hold; }).length;
  return (
    <div className="card stack">
      <div className="tiles">
        <Tile label="Commitments" value={v.vault.planCount} hint="all stay on the record" />
        <Tile label="Executed" value={v.vault.executedCount} hint="revealed and run" />
        <Tile label="Expired" value={v.vault.expiredCount} hint="count against the curator" />
        <Tile label="Beat just-holding" value={scored.length ? `${beat}/${scored.length}` : "–"} hint="scored periods" />
      </div>
      {recs.length === 0 ? (
        <div className="note">No commitments yet. Each commit opens a scoring period that closes at the curator's next commit: the vault's
          value per share against simply holding the tokens it had at the commit.</div>
      ) : (
        <div className="table-wrap">
          <table>
            <thead>
              <tr><th>#</th><th>Status</th><th>Committed</th><th>Fingerprint</th><th>Tick at commit</th><th>Revealed range</th><th>Tick at run</th><th>Vault</th><th>Just hold</th><th>Fee shares</th></tr>
            </thead>
            <tbody>
              {[...recs].reverse().map((r) => {
                const e = r.scored ? edge(r) : undefined;
                return (
                  <tr key={r.i}>
                    <td>{r.i}</td>
                    <td><span className={`pill ${CLS[r.status]}`}>{STATUS[r.status]}</span></td>
                    <td>{fmtTime(r.committedAt)}</td>
                    <td className="mono" title={r.commitHash}>{short(r.commitHash, 8, 4)}</td>
                    <td>{r.tickAtCommit}</td>
                    <td>{r.status === 2 ? `${r.tickLower} → ${r.tickUpper}` : r.status === 1 ? "hidden" : "never revealed"}</td>
                    <td>{r.status === 2 ? r.tickAtExecution : "–"}</td>
                    <td style={{ color: e ? (e.vault >= e.hold ? "var(--ok)" : "var(--bad)") : undefined }}>{e ? signedPct(e.vault) : "open"}</td>
                    <td>{e ? signedPct(e.hold) : "–"}</td>
                    <td>{r.scored ? fmt(r.feeShares, 4) : "–"}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}
