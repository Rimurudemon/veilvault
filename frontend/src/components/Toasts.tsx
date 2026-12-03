import { useWallet } from "../wallet.tsx";
import { Check } from "./ui.tsx";

export function Toasts() {
  const { toasts, dismiss } = useWallet();
  return (
    <div className="toasts" aria-live="polite">
      {toasts.map((t) => (
        <div key={t.id} className="toast">
          {t.kind === "pending" ? <div className="spin" /> : t.kind === "ok" ? <span style={{ color: "var(--ok)" }}><Check /></span>
            : t.kind === "error" ? <span style={{ color: "var(--bad)", fontWeight: 700 }}>!</span> : <span className="dot" style={{ color: "var(--accent)", marginTop: 6 }} />}
          <div>
            <div className="t">{t.title}</div>
            {t.body && <div className="b">{t.body}</div>}
            {t.href && <a className="linkbtn" href={t.href} target="_blank" rel="noreferrer">View on Uniscan ↗</a>}
          </div>
          <button className="linkbtn" style={{ color: "var(--n3)" }} onClick={() => dismiss(t.id)} aria-label="Dismiss">✕</button>
        </div>
      ))}
    </div>
  );
}
