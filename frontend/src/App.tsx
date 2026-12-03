import { useEffect, useState } from "react";
import { loadAccount, loadChainHead, loadVault, usePoll } from "./data.ts";
import { addresses, addressUrl, EXPLORER } from "./lib/chain.ts";
import { fmt, fmtNum, short } from "./lib/format.ts";
import { tickToPrice } from "./lib/pool.ts";
import { deployment } from "./generated/deployment.ts";
import { useWallet } from "./wallet.tsx";
import { ActionCard, SYMBOLS } from "./components/ActionCard.tsx";
import { Backtest } from "./components/Backtest.tsx";
import { RangeChart } from "./components/charts.tsx";
import { CuratorPanel } from "./components/CuratorPanel.tsx";
import { Guards } from "./components/Guards.tsx";
import { Toasts } from "./components/Toasts.tsx";
import { TrackRecord } from "./components/TrackRecord.tsx";
import { AddrLink, Check, Lock, Logo, Tile, TokenDot } from "./components/ui.tsx";

const vaultFromUrl = () => {
  const m = /vault=(\d+)/.exec(location.hash);
  return m ? BigInt(m[1]) : 0n;
};

export function App() {
  const { account, nonce } = useWallet();
  const [vaultId, setVaultId] = useState(vaultFromUrl);
  useEffect(() => { history.replaceState(null, "", `#vault=${vaultId}`); }, [vaultId]);
  const head = usePoll(loadChainHead, [], 4000);
  const vault = usePoll(() => loadVault(vaultId), [vaultId, nonce], 5000);
  const acct = usePoll(() => (account ? loadAccount(vaultId, account) : Promise.resolve(undefined)), [vaultId, account, nonce], 6000);
  const v = vault.data && vault.data.id === vaultId ? vault.data : undefined;

  return (
    <>
      <Nav block={head.data?.number} />
      <main>
        <Hero />
        <div className="wrap">
          <HowItWorks />
          {!v ? (
            <section><div className="card note">{vault.error ? `Couldn't load vault ${vaultId}: ${vault.error}` : "Loading live state from Unichain Sepolia…"}</div></section>
          ) : (
            <>
              <section id="vault">
                <div className="section-head">
                  <div>
                    <div className="eyebrow">Vault</div>
                    <h2 className="row" style={{ gap: 12 }}>
                      <span className="row" style={{ gap: 0 }}><span className="token" style={{ boxShadow: "none", background: "transparent", padding: 0 }}><TokenDot symbol="vvWETH" /></span><span className="token" style={{ boxShadow: "none", background: "transparent", padding: 0, marginLeft: -8 }}><TokenDot symbol="vvUSD" /></span></span>
                      {SYMBOLS[0]} / {SYMBOLS[1]} <span className="muted" style={{ fontWeight: 450 }}>#{vaultId.toString()}</span>
                    </h2>
                  </div>
                  <VaultPicker count={Number(v.vaultCount)} value={vaultId} onChange={setVaultId} />
                </div>
                <div className="grid main-side">
                  <Overview v={v} sharesMine={acct.data?.shares} />
                  <ActionCard key={vaultId.toString()} v={v} acct={acct.data} />
                </div>
              </section>
              <section id="curator">
                <div className="section-head"><div><div className="eyebrow">Curator</div><h2>Commit hidden, reveal and execute at once</h2>
                  <p>The curator's next range is sealed until the transaction that moves the liquidity.</p></div></div>
                <CuratorPanel key={vaultId.toString()} v={v} chainTs={head.data?.timestamp ?? Date.now() / 1000} onCreated={(id) => { setVaultId(id); document.getElementById("vault")?.scrollIntoView(); }} />
              </section>
              <section id="record">
                <div className="section-head"><div><div className="eyebrow">Track record</div><h2>Every commitment, kept on-chain</h2>
                  <p>Executed or expired, nothing is deleted. Each period is scored against simply holding the tokens.</p></div></div>
                <TrackRecord v={v} />
              </section>
              <section id="backtest">
                <div className="section-head"><div><div className="eyebrow">Proven backtest</div><h2>Does the mandate fit the market?</h2>
                  <p>Before depositing, check how a range this wide would have done over recent history, proven from Unichain's own block hashes.</p></div></div>
                <Backtest key={vaultId.toString()} v={v} head={head.data?.number ?? 0n} />
              </section>
              <section id="guards">
                <div className="section-head"><div><div className="eyebrow">Protection</div><h2>What stops bots and manipulation</h2></div></div>
                <Guards v={v} head={head.data?.number ?? 0n} />
              </section>
            </>
          )}
        </div>
      </main>
      <Footer />
      <Toasts />
    </>
  );
}

function Nav({ block }: { block?: bigint }) {
  const { account, connect, chainOk, hasWallet } = useWallet();
  return (
    <header className="nav">
      <div className="wrap">
        <a className="brand" href="#top"><Logo /> VeilVault</a>
        <nav className="nav-links">
          <a href="#vault">Vault</a><a href="#curator">Curator</a><a href="#record">Record</a><a href="#backtest">Backtest</a><a href="#guards">Protection</a>
        </nav>
        <div className="nav-right">
          <span className="pill" title="Latest block">
            <span className="dot live" style={{ color: "var(--unichain)" }} />Unichain Sepolia{block ? <span className="faint num net-block"> · {block.toString()}</span> : null}
          </span>
          <ThemeToggle />
          {account ? (
            chainOk ? <span className="pill mono">{short(account)}</span> : <button className="btn sm primary" onClick={connect}>Switch network</button>
          ) : (
            <button className="btn sm primary" onClick={connect}>{hasWallet ? "Connect" : "No wallet"}</button>
          )}
        </div>
      </div>
    </header>
  );
}

function ThemeToggle() {
  const [t, setT] = useState<string>(() => { try { return localStorage.getItem("veilvault:theme") ?? "auto"; } catch { return "auto"; } });
  useEffect(() => {
    if (t === "auto") delete document.documentElement.dataset.theme; else document.documentElement.dataset.theme = t;
    try { localStorage.setItem("veilvault:theme", t); } catch { /* optional */ }
  }, [t]);
  const next = t === "auto" ? "light" : t === "light" ? "dark" : "auto";
  return <button className="btn sm" onClick={() => setT(next)} title={`Theme: ${t}`} aria-label={`Theme: ${t}`}>{t === "dark" ? "☾" : t === "light" ? "☀" : "◐"}</button>;
}

function Hero() {
  return (
    <div className="hero" id="top">
      <div className="wrap">
        <span className="pill accent"><span className="dot live" />Live on Unichain Sepolia · Uniswap v4 hook</span>
        <h1>LP vaults whose next move <em>stays hidden</em> until it executes.</h1>
        <p className="lede">
          A curator manages the range for everyone. The plan is sealed as a hash, then revealed and executed in one transaction, so bots have
          nothing to trade against. Every decision stays on a public track record, and the mandate comes with a backtest proven on-chain.
        </p>
        <div className="row" style={{ gap: 10, marginBottom: 22 }}>
          <a className="btn primary" href="#vault">Open the vault</a>
          <a className="btn" href="#backtest">See the proven backtest</a>
        </div>
        <div className="chips">
          <span className="pill"><Check size={13} /> 75 Solidity tests · Go circuit tests</span>
          <span className="pill"><Lock size={13} /> Commit → reveal</span>
          <span className="pill"><Check size={13} /> Storage proofs via EIP-2935</span>
          <span className="pill"><Check size={13} /> Brevis circuit (real PLONK proof)</span>
        </div>
      </div>
    </div>
  );
}

function HowItWorks() {
  const steps = [
    ["Deposit", "LPs deposit both tokens into a vault with a public mandate: max range width, price band, timing, fee."],
    ["Commit", "The curator seals the next range as a salted hash. Everyone sees that a move is coming, not where."],
    ["Reveal + execute", "After a short wait, one transaction reveals the plan, checks it, and moves the liquidity. If the price was pushed, it reverts."],
    ["Score", "At the next commit the period is scored against just holding. Expired plans count too. The track record is permanent."],
  ];
  return (
    <section>
      <div className="steps">
        {steps.map(([t, d], i) => (
          <div className="step" key={t}><div className="n">{i + 1}</div><h4>{t}</h4><p>{d}</p></div>
        ))}
      </div>
    </section>
  );
}

function VaultPicker({ count, value, onChange }: { count: number; value: bigint; onChange: (v: bigint) => void }) {
  if (count <= 1) return null;
  return (
    <div className="tabs">
      {Array.from({ length: count }, (_, i) => (
        <button key={i} aria-selected={BigInt(i) === value} onClick={() => onChange(BigInt(i))}>#{i}</button>
      ))}
    </div>
  );
}

function Overview({ v, sharesMine }: { v: Awaited<ReturnType<typeof loadVault>>; sharesMine?: bigint }) {
  const { vault, slot0 } = v;
  const m = vault.mandate;
  const inRange = slot0.tick >= vault.tickLower && slot0.tick < vault.tickUpper;
  const pending = v.records.length > 0 && v.records[v.records.length - 1].status === 1;
  const mine = sharesMine && vault.totalShares > 0n ? Number(sharesMine) / Number(vault.totalShares) : 0;
  return (
    <div className="card stack">
      <div className="row-between">
        <div className="row">
          <span className={`pill ${inRange ? "ok" : "warn"}`}><span className="dot" />{inRange ? "In range" : "Out of range"}</span>
          {pending && <span className="pill accent"><Lock size={13} /> Move sealed</span>}
          <span className="pill">0.30% fee</span>
        </div>
        <span className="muted" style={{ fontSize: 13 }}>Curator <AddrLink a={vault.curator} /></span>
      </div>
      <div className="tiles">
        <Tile label="Vault value" value={fmtNum(v.tvl1, 2)} hint={`${SYMBOLS[1]} · ${fmt(v.totals[0], 2)} + ${fmt(v.totals[1], 2)}`} />
        <Tile label="Value per share" value={fmt(v.nav, 4)} hint={SYMBOLS[1]} />
        <Tile label="Price" value={fmtNum(v.price, 4)} hint={`${SYMBOLS[1]} per ${SYMBOLS[0]} · tick ${slot0.tick}`} />
        <Tile label="Backtest fit" value={v.latest.source ? `${fmtNum(Number(v.inRangeBps) / 100, 1)}%` : "–"} hint="steps in range (proven)" />
      </div>
      <RangeChart tick={slot0.tick} lower={vault.tickLower} upper={vault.tickUpper} centerDist={m.maxCenterDistanceTicks} sealed={pending} />
      <div className="grid cols-2" style={{ gap: 12 }}>
        <dl className="panel kv" style={{ margin: 0 }}>
          <dt>Live range</dt><dd>{fmtNum(tickToPrice(vault.tickLower), 4)} – {fmtNum(tickToPrice(vault.tickUpper), 4)}</dd>
          <dt>Ticks</dt><dd>{vault.tickLower} → {vault.tickUpper}</dd>
          <dt>Shares</dt><dd>{fmt(vault.totalShares, 2)}</dd>
          <dt>Yours</dt><dd>{sharesMine ? `${fmt(sharesMine, 4)} (${fmtNum(mine * 100, 2)}%)` : "–"}</dd>
        </dl>
        <dl className="panel kv" style={{ margin: 0 }}>
          <dt>Max width</dt><dd>{m.maxWidthTicks} ticks</dd>
          <dt>Max from price</dt><dd>{m.maxCenterDistanceTicks} ticks</dd>
          <dt>Price band ≤</dt><dd>{m.maxBandWidthTicks} ticks</dd>
          <dt>Wait / window</dt><dd>{m.minCommitDelay / 60}m / {m.executionWindow / 60}m</dd>
          <dt>Performance fee</dt><dd>{m.performanceFeeBps / 100}%</dd>
        </dl>
      </div>
    </div>
  );
}

function Footer() {
  const rows: [string, string][] = [
    ["VeilVaultHook", addresses.hook], ["VeilVaultBacktest", addresses.backtest], ["PoolManager (v4)", addresses.poolManager],
    ["vvWETH (test)", addresses.token0], ["vvUSD (test)", addresses.token1], ["Swap router (test)", addresses.swapRouter],
  ];
  return (
    <footer>
      <div className="wrap stack">
        <div className="row"><Logo size={22} /><strong style={{ color: "var(--n1)" }}>VeilVault</strong><span>· UHI11 Hookathon · Unichain Sepolia (chain {deployment.chainId})</span></div>
        <div className="contracts">
          {rows.map(([k, a]) => <div key={k}><span>{k}</span><a className="mono" href={addressUrl(a)} target="_blank" rel="noreferrer">{short(a)} ↗</a></div>)}
        </div>
        <div className="faint" style={{ fontSize: 13 }}>Testnet only. Test tokens have no value. Explorer: <a href={EXPLORER} target="_blank" rel="noreferrer">Uniscan</a>.</div>
      </div>
    </footer>
  );
}
