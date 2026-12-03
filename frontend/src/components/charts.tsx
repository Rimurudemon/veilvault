import { tickToPrice } from "../lib/pool.ts";
import { fmtNum } from "../lib/format.ts";

/// Price axis around the current tick: the vault's live range, and where the next plan's range may be centred.
export function RangeChart({ tick, lower, upper, centerDist, sealed }: {
  tick: number; lower: number; upper: number; centerDist: number; sealed: boolean;
}) {
  const W = 680, H = 190, padX = 16, top = 30, base = 150;
  const lo = Math.min(lower, tick - centerDist) - 150;
  const hi = Math.max(upper, tick + centerDist) + 150;
  const x = (t: number) => padX + ((t - lo) / (hi - lo)) * (W - 2 * padX);
  const inRange = tick >= lower && tick < upper;
  const ticks = niceTicks(lo, hi, 6);
  return (
    <svg viewBox={`0 0 ${W} ${H}`} width="100%" role="img" aria-label="Vault range and current price">
      <rect x={x(tick - centerDist)} y={top} width={x(tick + centerDist) - x(tick - centerDist)} height={base - top}
        fill="var(--accent)" opacity={sealed ? 0.07 : 0.04} rx="8" />
      {sealed && (
        <text x={x(tick + centerDist) - 8} y={top + 16} textAnchor="end" fontSize="11.5" fill="var(--accent)">
          next range centres somewhere here · hidden
        </text>
      )}
      <rect x={x(lower)} y={top + 24} width={Math.max(2, x(upper) - x(lower))} height={base - top - 24}
        fill={inRange ? "var(--ok)" : "var(--warn)"} opacity="0.16" rx="6" />
      <line x1={x(lower)} x2={x(lower)} y1={top + 24} y2={base} stroke={inRange ? "var(--ok)" : "var(--warn)"} strokeWidth="2" />
      <line x1={x(upper)} x2={x(upper)} y1={top + 24} y2={base} stroke={inRange ? "var(--ok)" : "var(--warn)"} strokeWidth="2" />
      <text x={x(lower) + 8} y={top + 42} fontSize="12" fill="var(--n2)">live position</text>
      <line x1={x(tick)} x2={x(tick)} y1={top - 6} y2={base} stroke="var(--n1)" strokeWidth="2" strokeDasharray="4 3" />
      <rect x={x(tick) - 44} y={4} width="88" height="20" rx="10" fill="var(--n1)" />
      <text x={x(tick)} y={18} textAnchor="middle" fontSize="11.5" fill="var(--s1)" fontWeight="600">price {fmtNum(tickToPrice(tick), 4)}</text>
      <line x1={padX} x2={W - padX} y1={base} y2={base} stroke="var(--line)" />
      {ticks.map((t) => (
        <g key={t}>
          <line x1={x(t)} x2={x(t)} y1={base} y2={base + 5} stroke="var(--n3)" />
          <text x={x(t)} y={base + 19} textAnchor="middle" fontSize="11" fill="var(--n3)">{fmtNum(tickToPrice(t), 3)}</text>
          <text x={x(t)} y={base + 33} textAnchor="middle" fontSize="10" fill="var(--n3)">tick {t}</text>
        </g>
      ))}
    </svg>
  );
}

function niceTicks(lo: number, hi: number, n: number) {
  const raw = (hi - lo) / n;
  const mag = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 5, 10].map((m) => m * mag).find((s) => s >= raw) ?? raw;
  const out: number[] = [];
  for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) out.push(t);
  return out;
}

/// Backtest: reference-pool tick at each sample, and each step's move against the vault's half-width.
export function BacktestChart({ ticks, width }: { ticks: (number | null)[]; width: number }) {
  const W = 680, H = 250, L = 46, R = 10, T = 10, mid = 128, B = 222;
  const known = ticks.filter((t): t is number => t !== null);
  if (known.length < 2) return <div className="note">Samples for this window aren't recorded on-chain, so only the summary is shown.</div>;
  const min = Math.min(...known), max = Math.max(...known);
  const span = Math.max(max - min, 1);
  const xs = (i: number) => L + (i / (ticks.length - 1)) * (W - L - R);
  const ys = (t: number) => T + (1 - (t - min) / span) * (mid - T - 18);
  const pts = ticks.map((t, i) => (t === null ? null : `${xs(i)},${ys(t)}`)).filter(Boolean).join(" ");
  const moves = ticks.slice(1).map((t, i) => (t === null || ticks[i] === null ? null : Math.abs(t - (ticks[i] as number))));
  const half = width / 2;
  const mMax = Math.max(half * 1.4, ...moves.map((m) => m ?? 0));
  const yb = (m: number) => B - (m / mMax) * (B - mid - 6);
  const bw = ((W - L - R) / moves.length) * 0.7;
  return (
    <svg viewBox={`0 0 ${W} ${H}`} width="100%" role="img" aria-label="Backtest price path and per-step moves">
      <text x={L - 8} y={ys(max) + 4} textAnchor="end" fontSize="10.5" fill="var(--n3)">{max}</text>
      <text x={L - 8} y={ys(min) + 4} textAnchor="end" fontSize="10.5" fill="var(--n3)">{min}</text>
      <text x={L} y={T + 2} fontSize="11" fill="var(--n2)" dy="-1">reference-pool tick</text>
      <polyline points={pts} fill="none" stroke="var(--accent)" strokeWidth="2" strokeLinejoin="round" />
      {ticks.map((t, i) => t !== null && <circle key={i} cx={xs(i)} cy={ys(t)} r="1.8" fill="var(--accent)" />)}
      <text x={L} y={mid + 8} fontSize="11" fill="var(--n2)">move per step</text>
      {moves.map((m, i) => m !== null && (
        <rect key={i} x={xs(i + 0.5) - bw / 2} y={yb(m)} width={bw} height={Math.max(1, B - yb(m))} rx="1.5"
          fill={2 * m <= width ? "var(--ok)" : "var(--bad)"} opacity="0.85">
          <title>{`step ${i + 1}: moved ${m} ticks (${2 * m <= width ? "stayed in range" : "left the range"})`}</title>
        </rect>
      ))}
      <line x1={L} x2={W - R} y1={yb(half)} y2={yb(half)} stroke="var(--n2)" strokeDasharray="4 3" />
      <text x={W - R} y={yb(half) - 4} textAnchor="end" fontSize="10.5" fill="var(--n2)">half-width {half} ticks</text>
      <line x1={L} x2={W - R} y1={B} y2={B} stroke="var(--line)" />
      <text x={L} y={B + 16} fontSize="10.5" fill="var(--n3)">sample 1</text>
      <text x={W - R} y={B + 16} textAnchor="end" fontSize="10.5" fill="var(--n3)">sample {ticks.length}</text>
    </svg>
  );
}
