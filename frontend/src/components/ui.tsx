import type { ReactNode } from "react";
import { addressUrl, txUrl } from "../lib/chain.ts";
import { short } from "../lib/format.ts";

export function Logo({ size = 28 }: { size?: number }) {
  // A vault door half-covered by a veil.
  return (
    <svg width={size} height={size} viewBox="0 0 32 32" aria-hidden="true">
      <defs>
        <linearGradient id="vv-g" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0" stopColor="var(--accent)" />
          <stop offset="1" stopColor="var(--unichain)" />
        </linearGradient>
      </defs>
      <rect x="1" y="1" width="30" height="30" rx="9" fill="url(#vv-g)" />
      <circle cx="16" cy="16" r="8.2" fill="none" stroke="#fff" strokeWidth="2.2" />
      <circle cx="16" cy="16" r="2.4" fill="#fff" />
      <path d="M3 13.5 C 9 10, 13 17, 18 13.5 S 26 11, 29 13 L 29 3.5 Q 29 3, 28 3 L 4 3 Q 3 3, 3 4 Z" fill="#fff" opacity="0.92" />
    </svg>
  );
}

export function TokenDot({ symbol }: { symbol: string }) {
  const bg = symbol.includes("WETH") ? "linear-gradient(135deg,#8a92b2,#454a75)" : "linear-gradient(135deg,#3ec7a0,#1b8f6f)";
  return <i style={{ background: bg }} />;
}

export function Tile({ label, value, hint, icon }: { label: ReactNode; value: ReactNode; hint?: ReactNode; icon?: ReactNode }) {
  return (
    <div className="tile">
      <div className="label">{icon}{label}</div>
      <div className="value">{value}</div>
      {hint && <div className="hint">{hint}</div>}
    </div>
  );
}

export function Tabs<T extends string>({ value, options, onChange }: { value: T; options: [T, string][]; onChange: (v: T) => void }) {
  return (
    <div className="tabs" role="tablist">
      {options.map(([k, label]) => (
        <button key={k} role="tab" aria-selected={value === k} onClick={() => onChange(k)}>{label}</button>
      ))}
    </div>
  );
}

export const AddrLink = ({ a, label }: { a: string; label?: string }) => (
  <a className="mono" href={addressUrl(a)} target="_blank" rel="noreferrer">{label ?? short(a)}</a>
);
export const TxLink = ({ h, label }: { h: string; label?: string }) => (
  <a className="mono" href={txUrl(h)} target="_blank" rel="noreferrer">{label ?? short(h, 8, 6)}</a>
);

export function Lock({ size = 16 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <rect x="4" y="11" width="16" height="10" rx="2.5" /><path d="M8 11V7.5a4 4 0 0 1 8 0V11" />
    </svg>
  );
}
export function Check({ size = 16 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7.5" /></svg>
  );
}
export function Shield({ size = 16 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinejoin="round" aria-hidden="true"><path d="M12 3l7 3v6c0 4.5-3 7.5-7 9-4-1.5-7-4.5-7-9V6z" /></svg>
  );
}
export const ExtArrow = () => <span aria-hidden="true">↗</span>;
