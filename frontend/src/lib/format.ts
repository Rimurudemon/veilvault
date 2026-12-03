import { formatUnits } from "viem";

export function fmt(x: bigint, digits = 4, decimals = 18): string {
  const n = Number(formatUnits(x, decimals));
  return fmtNum(n, digits);
}

export function fmtNum(n: number, digits = 4): string {
  if (!Number.isFinite(n)) return "–";
  if (n !== 0 && Math.abs(n) < 10 ** -digits) return `<${10 ** -digits}`;
  return n.toLocaleString("en-US", { maximumFractionDigits: digits });
}

export const short = (h: string, a = 6, b = 4) => (h.length > a + b + 2 ? `${h.slice(0, a)}…${h.slice(-b)}` : h);

export function fmtDuration(s: number): string {
  s = Math.max(0, Math.floor(s));
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
  if (h) return `${h}h ${m}m`;
  if (m) return `${m}m ${sec.toString().padStart(2, "0")}s`;
  return `${sec}s`;
}

export const fmtTime = (ts: number | bigint) =>
  new Date(Number(ts) * 1000).toLocaleString("en-US", { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });

export const pct = (x: number, digits = 1) => `${(x * 100).toFixed(digits)}%`;
export const signedPct = (x: number, digits = 2) => `${x >= 0 ? "+" : ""}${(x * 100).toFixed(digits)}%`;
