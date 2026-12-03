// Click-through of the frontend against a local anvil fork of Unichain Sepolia, as vault 0's curator
// (impersonated by anvil, so no private key is involved). Nothing touches the live chain.
//
//   anvil --fork-url https://sepolia.unichain.org --port 8545 &
//   VITE_RPC_URL=http://127.0.0.1:8545 npx vite --port 5174 &
//   node scripts/e2e-fork.mjs [chrome-path] [screenshot-dir]
import puppeteer from "puppeteer-core";

const CHROME = process.argv[2] ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const OUT = process.argv[3] ?? ".";
const RPC = "http://127.0.0.1:8545";
const APP = "http://localhost:5174/#vault=0";
const ACCOUNT = "0x904829EE7fe2c62ce895899bB0Ac8A2F8607d2aE"; // deployer = vault 0's curator

const rpc = async (method, params = []) => {
  const r = await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
  const j = await r.json();
  if (j.error) throw new Error(`${method}: ${j.error.message}`);
  return j.result;
};

await rpc("anvil_impersonateAccount", [ACCOUNT]);
await rpc("anvil_setBalance", [ACCOUNT, "0x56BC75E2D63100000"]);

const browser = await puppeteer.launch({ executablePath: CHROME, headless: true, args: ["--window-size=1440,1000"] });
const page = await browser.newPage();
await page.setViewport({ width: 1440, height: 1000 });
const errors = [];
page.on("pageerror", (e) => errors.push(e.message));
page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
const cdp = await page.createCDPSession();
await cdp.send("Browser.setDownloadBehavior", { behavior: "allow", downloadPath: OUT });

// A minimal EIP-1193 wallet that forwards to anvil.
await page.evaluateOnNewDocument((rpcUrl, account) => {
  const listeners = {};
  window.ethereum = {
    on: (e, f) => (listeners[e] ||= []).push(f),
    removeListener: (e, f) => (listeners[e] = (listeners[e] || []).filter((x) => x !== f)),
    request: async ({ method, params }) => {
      if (method === "eth_requestAccounts" || method === "eth_accounts") return [account];
      if (method === "wallet_switchEthereumChain" || method === "wallet_addEthereumChain") return null;
      const r = await fetch(rpcUrl, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params: params ?? [] }) });
      const j = await r.json();
      if (j.error) throw Object.assign(new Error(j.error.message), { code: j.error.code, data: j.error.data });
      return j.result;
    },
  };
}, RPC, ACCOUNT);

const step = (s) => console.log(`• ${s}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(fn, what, timeout = 30000, ...args) {
  const t0 = Date.now();
  for (;;) {
    const v = await page.evaluate(fn, ...args).catch(() => false);
    if (v) return v;
    if (Date.now() - t0 > timeout) throw new Error(`timed out waiting for ${what}`);
    await sleep(300);
  }
}
const hasText = (t) => waitFor((t) => document.body.innerText.includes(t), `text "${t}"`, 30000, t);

/// Clicks the first enabled button under `scope` whose text starts with `label`.
async function click(label, scope) {
  const find = (label, scope) => [...document.querySelectorAll(`${scope} button`)].find((b) => !b.disabled && b.innerText.trim().startsWith(label));
  await waitFor((l, s, f) => !!new Function(`return ${f}`)()(l, s), `button "${label}" in ${scope}`, 30000, label, scope, find.toString());
  await page.evaluate((l, s, f) => new Function(`return ${f}`)()(l, s).click(), label, scope, find.toString());
}

/// Waits for a confirmed toast with this title, then dismisses it.
async function confirmed(title) {
  const ok = await waitFor((title) => {
    const t = [...document.querySelectorAll(".toast")].find((t) => t.querySelector(".t")?.innerText === title);
    if (!t) return false;
    const b = t.querySelector(".b")?.innerText ?? "";
    if (b.startsWith("Confirmed")) { t.querySelector("button[aria-label=Dismiss]").click(); return "ok"; }
    if (!b.includes("wallet") && !b.includes("Waiting")) return `error: ${b}`;
    return false;
  }, `confirmation of "${title}"`, 60000, title);
  if (ok !== "ok") throw new Error(`${title}: ${ok}`);
  step(`${title}: confirmed`);
}

const mainButton = () => page.evaluate(() => document.querySelector("#trade .btn.primary.big")?.innerText.trim());

/// In the trade card: clicks through any "Approve …" steps, then the main button once it reads `label`.
async function act(label, toast = label) {
  for (;;) {
    await sleep(600);
    const txt = await mainButton();
    if (txt?.startsWith("Approve")) { await click("Approve", "#trade"); await confirmed(txt); continue; }
    break;
  }
  await waitFor((l) => { const b = document.querySelector("#trade .btn.primary.big"); return b && !b.disabled && b.innerText.trim() === l; }, `"${label}" enabled`, 30000, label);
  await page.evaluate(() => document.querySelector("#trade .btn.primary.big").click());
  await confirmed(toast);
}

async function typeInto(selector, index, value) {
  const els = await page.$$(selector);
  await els[index].click({ clickCount: 3 });
  await els[index].type(value);
}

try {
  await page.goto(APP, { waitUntil: "networkidle2" });
  await hasText("vvWETH / vvUSD");
  step("page loaded from the fork");
  await waitFor(() => document.querySelector(".nav .pill.mono")?.innerText.startsWith("0x9048"), "wallet connected");
  step("wallet connected (shim)");

  // Deposit
  await typeInto("#trade .field input", 0, "5");
  await act("Deposit");

  // Withdraw
  await click("Withdraw", "#trade .tabs");
  await click("25%", "#trade");
  await act("Withdraw");

  // Swap
  await click("Swap", "#trade .tabs");
  await typeInto("#trade .field input", 0, "1");
  await act("Swap", "Swap vvWETH → vvUSD");

  // Commit → wait → reveal
  await click("Seal & commit plan", "#curator");
  await confirmed("Commit plan #0");
  await hasText("Plan #0 · contents hidden");
  step("plan sealed; only the hash is shown");
  const box = await page.$eval("#curator", (e) => { const r = e.getBoundingClientRect(); return { x: 0, y: r.top + scrollY, width: 1440, height: r.height }; });
  await page.screenshot({ path: `${OUT}/e2e-sealed.png`, clip: box, captureBeyondViewport: true });
  await rpc("evm_increaseTime", [301]);
  await rpc("evm_mine");
  await click("Reveal & execute", "#curator");
  await confirmed("Reveal & execute plan #0");
  await waitFor(() => document.querySelector("#record")?.innerText.includes("Executed"), "track record shows Executed");
  step("track record: plan #0 executed");

  // Commit again (scores plan #0), then give up → expired
  await click("Seal & commit plan", "#curator");
  await confirmed("Commit plan #1");
  await click("Give up", "#curator");
  await confirmed("Expire plan #1");
  await waitFor(() => document.querySelector("#record")?.innerText.includes("Expired"), "track record shows Expired");
  await waitFor(() => /[+-]\d+\.\d+%/.test(document.querySelector("#record")?.innerText ?? ""), "plan #0 scored");
  step("track record: plan #1 expired, plan #0 scored");

  // Guard probe
  await click("Try adding liquidity directly", "#guards");
  await waitFor(() => document.querySelector("#guards")?.innerText.includes("LiquidityOnlyViaVault"), "guard probe");
  step("direct liquidity add blocked (LiquidityOnlyViaVault)");

  await page.screenshot({ path: `${OUT}/e2e-vault0.png`, fullPage: true });

  // Create a vault, then the first deposit into it (any mix)
  await click("Create vault", "#curator");
  await confirmed("Create vault");
  await waitFor(() => location.hash === "#vault=1" && document.querySelector("#vault h2")?.innerText.includes("#1"), "switched to vault #1");
  await click("Deposit", "#trade .tabs");
  await typeInto("#trade .field input", 0, "10");
  await typeInto("#trade .field input", 1, "12");
  await waitFor(() => [...document.querySelectorAll("#trade .field input")].map((i) => i.value).join(",") === "10,12", "both amounts kept");
  await act("Deposit");
  step("vault #1 created and funded with an arbitrary mix");

  if (errors.length) { console.log("page errors:"); for (const e of errors) console.log(`  ${e}`); }
  console.log("E2E OK");
} catch (e) {
  await page.screenshot({ path: `${OUT}/e2e-failure.png`, fullPage: true }).catch(() => {});
  console.error("E2E FAILED:", e.message);
  if (errors.length) console.error(`page errors:\n  ${errors.join("\n  ")}`);
  process.exitCode = 1;
} finally {
  await browser.close();
}
