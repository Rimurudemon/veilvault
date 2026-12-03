import { useEffect, useState } from "react";
import { parseUnits, type Address } from "viem";
import { erc20Abi, hookAbi, swapRouterAbi } from "../generated/abis.ts";
import { addresses, publicClient } from "../lib/chain.ts";
import { friendly } from "../lib/errors.ts";
import { fmt, fmtNum } from "../lib/format.ts";
import { MAX_SQRT_PRICE, MIN_SQRT_PRICE } from "../lib/pool.ts";
import type { AccountData, VaultData } from "../data.ts";
import { MAX } from "../data.ts";
import { useWallet } from "../wallet.tsx";
import { Tabs, TokenDot } from "./ui.tsx";

export const SYMBOLS = ["vvWETH", "vvUSD"] as const;

const parse = (s: string) => {
  try { return s && Number(s) > 0 ? parseUnits(s as `${number}`, 18) : 0n; } catch { return 0n; }
};
const ratioFill = (s: string, r: number) => (s && Number(s) > 0 && Number.isFinite(r) ? String(+(Number(s) * r).toPrecision(8)) : "");

/// Debounced eth_call preview; returns the result or the revert reason.
function usePreview<T>(fn: (() => Promise<T>) | null, deps: unknown[]) {
  const [state, setState] = useState<{ result?: T; error?: string; loading?: boolean }>({});
  useEffect(() => {
    if (!fn) { setState({}); return; }
    let alive = true;
    setState((s) => ({ ...s, loading: true }));
    const t = setTimeout(() => {
      fn().then((result) => alive && setState({ result }), (e) => alive && setState({ error: friendly(e) }));
    }, 350);
    return () => { alive = false; clearTimeout(t); };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, deps);
  return state;
}

function Field({ label, value, onChange, symbol, balance, onMax }: {
  label: string; value: string; onChange: (v: string) => void; symbol: string; balance?: bigint; onMax?: () => void;
}) {
  return (
    <div className="field">
      <div className="top"><span>{label}</span></div>
      <div className="row">
        <input inputMode="decimal" placeholder="0" value={value} onChange={(e) => onChange(e.target.value.replace(/[^0-9.]/g, ""))} />
        <span className="token"><TokenDot symbol={symbol} />{symbol}</span>
      </div>
      <div className="bottom">
        <span />
        {balance !== undefined && (
          <span>Balance {fmt(balance, 4)} {onMax && <button className="linkbtn" onClick={onMax}>Max</button>}</span>
        )}
      </div>
    </div>
  );
}

export function ActionCard({ v, acct }: { v: VaultData; acct?: AccountData }) {
  const [tab, setTab] = useState<"deposit" | "withdraw" | "swap">("deposit");
  return (
    <div className="card stack" id="trade">
      {acct && acct.eth === 0n && (
        <div className="note warn">This wallet has no Unichain Sepolia ETH for gas. Get some from a Unichain Sepolia faucet, or bridge Sepolia ETH.</div>
      )}
      <div className="row-between">
        <Tabs value={tab} onChange={setTab} options={[["deposit", "Deposit"], ["withdraw", "Withdraw"], ["swap", "Swap"]]} />
        <Faucet acct={acct} />
      </div>
      {tab === "deposit" && <Deposit v={v} acct={acct} />}
      {tab === "withdraw" && <Withdraw v={v} acct={acct} />}
      {tab === "swap" && <Swap v={v} acct={acct} />}
    </div>
  );
}

function Faucet({ acct }: { acct?: AccountData }) {
  const { account, write } = useWallet();
  const [busy, setBusy] = useState(false);
  if (!account) return null;
  const low = !acct || acct.bal0 < parseUnits("100", 18) || acct.bal1 < parseUnits("100", 18);
  const mint = async () => {
    setBusy(true);
    for (const [i, t] of [addresses.token0, addresses.token1].entries()) {
      await write({ address: t, abi: erc20Abi, functionName: "mint", args: [account, parseUnits("1000", 18)], label: `Mint 1,000 ${SYMBOLS[i]}` });
    }
    setBusy(false);
  };
  return <button className={`btn sm ${low ? "soft" : ""}`} onClick={mint} disabled={busy} title="Mint test tokens (testnet only)">{busy ? "Minting…" : "Get test tokens"}</button>;
}

function ApproveOr({ need, children }: { need: { token: Address; spender: Address; symbol: string; allowance: bigint; amount: bigint }[]; children: React.ReactNode }) {
  const { write } = useWallet();
  const missing = need.find((n) => n.amount > 0n && n.allowance < n.amount);
  if (!missing) return <>{children}</>;
  return (
    <button className="btn primary big" onClick={() => write({ address: missing.token, abi: erc20Abi, functionName: "approve", args: [missing.spender, MAX], label: `Approve ${missing.symbol}` })}>
      Approve {missing.symbol}
    </button>
  );
}

function ConnectOr({ children }: { children: React.ReactNode }) {
  const { account, connect, hasWallet, chainOk } = useWallet();
  if (!account) return <button className="btn primary big" onClick={connect}>{hasWallet ? "Connect wallet" : "Install a wallet to continue"}</button>;
  if (!chainOk) return <button className="btn primary big" onClick={connect}>Switch to Unichain Sepolia</button>;
  return <>{children}</>;
}

function Deposit({ v, acct }: { v: VaultData; acct?: AccountData }) {
  const { account, write, nonce } = useWallet();
  const [a0, setA0] = useState("");
  const [a1, setA1] = useState("");
  const [t0, t1] = v.totals;
  const ratio = t0 > 0n ? Number(t1) / Number(t0) : NaN; // token1 per token0 in the vault
  // Auto-fill the other amount only when the vault holds both tokens (an empty vault takes any mix).
  const auto = Number.isFinite(ratio) && ratio > 0;
  const x0 = parse(a0), x1 = parse(a1);
  const approved = !!acct && acct.allow0 >= x0 && acct.allow1 >= x1;
  const preview = usePreview(
    account && approved && x0 + x1 > 0n
      ? () => publicClient.simulateContract({ account, address: addresses.hook, abi: hookAbi, functionName: "deposit", args: [v.id, x0, x1, 0n] }).then((r) => r.result)
      : null,
    [account, approved, x0, x1, v.id, nonce],
  );
  const [shares, used0, used1] = preview.result ?? [];
  const ownShare = shares && v.vault.totalShares > 0n ? Number(shares) / Number(v.vault.totalShares + shares) : undefined;
  return (
    <div className="stack">
      <Field label="You deposit" value={a0} symbol={SYMBOLS[0]} balance={acct?.bal0}
        onChange={(s) => { setA0(s); if (auto) setA1(ratioFill(s, ratio)); }}
        onMax={acct && (() => { const s = String(Number(acct.bal0) / 1e18); setA0(s); if (auto) setA1(ratioFill(s, ratio)); })} />
      <Field label="and" value={a1} symbol={SYMBOLS[1]} balance={acct?.bal1}
        onChange={(s) => { setA1(s); if (auto) setA0(ratioFill(s, 1 / ratio)); }}
        onMax={!auto && acct ? () => setA1(String(Number(acct.bal1) / 1e18)) : undefined} />
      <div className="panel kv">
        <dt>Vault mix</dt><dd>{Number.isFinite(ratio) ? `1 ${SYMBOLS[0]} : ${fmtNum(ratio, 4)} ${SYMBOLS[1]}` : "empty: any mix"}</dd>
        <dt>Shares you get</dt><dd>{preview.loading ? "…" : shares !== undefined ? fmt(shares, 4) : "–"}</dd>
        <dt>Tokens used</dt><dd>{used0 !== undefined ? `${fmt(used0, 4)} + ${fmt(used1!, 4)}` : "–"}</dd>
        <dt>Your share after</dt><dd>{ownShare !== undefined ? `${fmtNum(ownShare * 100, 3)}%` : "–"}</dd>
      </div>
      <div className="note">Deposits are pro rata: you buy exactly your slice of the position and idle tokens, so a deposit can't move existing LPs' tokens. Leftovers stay in your wallet.</div>
      {preview.error && <div className="note bad">{preview.error}</div>}
      <ConnectOr>
        <ApproveOr need={[
          { token: addresses.token0, spender: addresses.hook, symbol: SYMBOLS[0], allowance: acct?.allow0 ?? 0n, amount: x0 },
          { token: addresses.token1, spender: addresses.hook, symbol: SYMBOLS[1], allowance: acct?.allow1 ?? 0n, amount: x1 },
        ]}>
          <button className="btn primary big" disabled={!shares}
            onClick={async () => {
              const r = await write({ address: addresses.hook, abi: hookAbi, functionName: "deposit", args: [v.id, x0, x1, (shares! * 99n) / 100n], label: "Deposit" });
              if (r) { setA0(""); setA1(""); }
            }}>
            {x0 + x1 === 0n ? "Enter an amount" : "Deposit"}
          </button>
        </ApproveOr>
      </ConnectOr>
    </div>
  );
}

function Withdraw({ v, acct }: { v: VaultData; acct?: AccountData }) {
  const { account, write, nonce } = useWallet();
  const [s, setS] = useState("");
  const shares = parse(s);
  const preview = usePreview(
    account && shares > 0n
      ? () => publicClient.simulateContract({ account, address: addresses.hook, abi: hookAbi, functionName: "withdraw", args: [v.id, shares, 0n, 0n] }).then((r) => r.result)
      : null,
    [account, shares, v.id, nonce],
  );
  const [o0, o1] = preview.result ?? [];
  const setPct = (p: number) => acct && setS(String(Number((acct.shares * BigInt(p)) / 100n) / 1e18));
  return (
    <div className="stack">
      <div className="field">
        <div className="top"><span>Shares to burn</span><span className="row">{[25, 50, 100].map((p) => <button key={p} className="btn sm" onClick={() => setPct(p)}>{p === 100 ? "Max" : `${p}%`}</button>)}</span></div>
        <div className="row"><input inputMode="decimal" placeholder="0" value={s} onChange={(e) => setS(e.target.value.replace(/[^0-9.]/g, ""))} /><span className="token">shares</span></div>
        <div className="bottom"><span /><span>You hold {acct ? fmt(acct.shares, 4) : "–"}</span></div>
      </div>
      <div className="panel kv">
        <dt>You receive</dt><dd>{preview.loading ? "…" : o0 !== undefined ? `${fmt(o0, 4)} ${SYMBOLS[0]}` : "–"}</dd>
        <dt /><dd>{o1 !== undefined ? `${fmt(o1, 4)} ${SYMBOLS[1]}` : ""}</dd>
      </div>
      {preview.error && <div className="note bad">{preview.error}</div>}
      <ConnectOr>
        <button className="btn primary big" disabled={o0 === undefined}
          onClick={async () => {
            const r = await write({ address: addresses.hook, abi: hookAbi, functionName: "withdraw", args: [v.id, shares, (o0! * 99n) / 100n, (o1! * 99n) / 100n], label: "Withdraw" });
            if (r) setS("");
          }}>
          {shares === 0n ? "Enter shares" : "Withdraw"}
        </button>
      </ConnectOr>
    </div>
  );
}

/// BalanceDelta packs amount0 (high 128 bits) and amount1 (low 128 bits) as signed int128s.
function unpackDelta(d: bigint): [bigint, bigint] {
  const s = (x: bigint) => BigInt.asIntN(128, x);
  return [s(d >> 128n), s(d & ((1n << 128n) - 1n))];
}

function Swap({ v, acct }: { v: VaultData; acct?: AccountData }) {
  const { account, write, nonce } = useWallet();
  const [zeroForOne, setDir] = useState(true);
  const [a, setA] = useState("");
  const amt = parse(a);
  const inSym = SYMBOLS[zeroForOne ? 0 : 1], outSym = SYMBOLS[zeroForOne ? 1 : 0];
  const allowance = acct ? (zeroForOne ? acct.allowSwap0 : acct.allowSwap1) : 0n;
  const params = { zeroForOne, amountSpecified: -amt, sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE + 1n : MAX_SQRT_PRICE - 1n };
  const settings = { takeClaims: false, settleUsingBurn: false };
  const preview = usePreview(
    account && amt > 0n && allowance >= amt
      ? () => publicClient.simulateContract({ account, address: addresses.swapRouter, abi: swapRouterAbi, functionName: "swap", args: [v.vault.key, params, settings, "0x"] }).then((r) => unpackDelta(r.result))
      : null,
    [account, amt, zeroForOne, allowance >= amt, nonce],
  );
  const out = preview.result ? (zeroForOne ? preview.result[1] : preview.result[0]) : undefined;
  const execPrice = out !== undefined && amt > 0n ? Number(out) / Number(amt) : undefined;
  const spot = zeroForOne ? v.price : 1 / v.price;
  const impact = execPrice !== undefined ? 1 - execPrice / spot : undefined;
  return (
    <div className="stack">
      <Field label="You sell" value={a} onChange={setA} symbol={inSym} balance={acct ? (zeroForOne ? acct.bal0 : acct.bal1) : undefined} />
      <div style={{ display: "grid", placeItems: "center", margin: "-14px 0" }}>
        <button className="btn sm" style={{ background: "var(--s1)", boxShadow: "var(--shadow)", zIndex: 1 }} onClick={() => setDir(!zeroForOne)} aria-label="Flip direction">↓↑</button>
      </div>
      <div className="field">
        <div className="top"><span>You buy</span></div>
        <div className="row"><input readOnly value={preview.loading ? "…" : out !== undefined ? fmtNum(Number(out) / 1e18, 6) : ""} placeholder="0" /><span className="token"><TokenDot symbol={outSym} />{outSym}</span></div>
      </div>
      <div className="panel kv">
        <dt>Pool</dt><dd>vault pool · 0.30% · hooked</dd>
        <dt>Price impact</dt><dd style={{ color: impact !== undefined && impact > 0.02 ? "var(--warn)" : undefined }}>{impact !== undefined ? `${fmtNum(impact * 100, 2)}%` : "–"}</dd>
      </div>
      <div className="note">Swaps trade against vault liquidity. The hook notes the price at each block's first swap; a reveal in a block where the price was pushed further than the mandate allows reverts.</div>
      {preview.error && <div className="note bad">{preview.error}</div>}
      <ConnectOr>
        <ApproveOr need={[{ token: zeroForOne ? addresses.token0 : addresses.token1, spender: addresses.swapRouter, symbol: inSym, allowance, amount: amt }]}>
          <button className="btn primary big" disabled={out === undefined}
            onClick={async () => {
              const r = await write({ address: addresses.swapRouter, abi: swapRouterAbi, functionName: "swap", args: [v.vault.key, params, settings, "0x"], label: `Swap ${inSym} → ${outSym}` });
              if (r) setA("");
            }}>
            {amt === 0n ? "Enter an amount" : "Swap"}
          </button>
        </ApproveOr>
      </ConnectOr>
    </div>
  );
}
