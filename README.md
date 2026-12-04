# VeilVault

**A Uniswap v4 hook and vault where a curator's rebalancing plan stays hidden until the moment it runs, the LPs' rules are enforced on-chain, and every decision lands on an honest, public track record.**

Uniswap Hook Incubator (UHI11) Hookathon. Theme: *Active Management & Curation*.

A beginner-friendly explainer is in [docs/VeilVault_Explained.pdf](docs/VeilVault_Explained.pdf).

---

## The problem

Curated LP vaults show their hand on-chain:

- **Front-running.** When a curator's "move the range" transaction is visible before it lands, searchers trade around it at the LPs' expense.
- **Copycats.** Rival vaults copy the curator's moves for free.
- **No honest scorecard.** LPs can't tell a skilled curator from a lucky one. They also can't see whether bad calls were quietly dropped.

## How VeilVault works

1. **Vault owned by the hook.** A curator creates a vault on a pool that uses the VeilVault hook. LPs deposit both tokens and receive shares. The hook holds one Uniswap position per vault.
2. **The mandate (LPs' rules).** These are fixed at creation and public:
   - maximum range width;
   - maximum distance of the range from the current price;
   - maximum width of the price-safety band;
   - maximum price move allowed within one block;
   - minimum wait after committing, and the deadline to execute;
   - minimum time between moves;
   - performance fee and minimum time between fee charges.
3. **Commit.** The curator posts only a fingerprint: `keccak256(chainId, hook, vaultId, planId, plan, salt)`. Everyone can see *that* a plan exists and *when* it was made, but not *what* it is.
4. **Reveal & execute in one transaction.** After the waiting time and before the deadline, anyone holding the plan can reveal it, for example a private relayer acting for the curator. The hook then checks:
   - the fingerprint matches;
   - the plan obeys the mandate;
   - the current price is inside the committed **price-safety band**;
   - the price hasn't been pushed within the current block.

   If all checks pass, it moves the liquidity.
5. **Nothing can be hidden.** Every commitment ends as *Executed* or *Expired*, and expired or abandoned plans count against the curator.
6. **Scored from the moment of decision.** Each commitment opens a period that closes at the curator's next commitment. The vault's value per share is compared with *just holding* the tokens it had at the commit.
7. **Fee only for real outperformance.** The curator is paid only on value above a "just hold" basket and above the high-water mark. That basket resets only when a fee is actually paid, and fees are charged at most once per `feePeriod`. This means committing again can't erase a loss.
8. **Many curators.** One hook hosts many vaults. LPs can `migrate` their shares to another curator's vault for the same pair in one step.
9. **Proven "range-fit" backtest** ([below](#the-range-fit-backtest)). It is a proof over the chain's real price history of how well a mandate's range width fits the pair's actual volatility. It is delivered in one of two ways:
   - **On-chain history proofs** (EIP-2935 block hashes plus Merkle-Patricia storage proofs). This path is live on Unichain Sepolia.
   - **Brevis ZK proofs**, for chains where Brevis runs.

### Hook callbacks

| Callback | What it does |
|---|---|
| `beforeAddLiquidity` | Reverts for everyone but the hook. v4 skips callbacks for the hook's own calls, so all liquidity in a VeilVault pool is vault liquidity. |
| `beforeSwap` | Records the tick before the first swap of each block. Reveals and commits are refused if the price moved more than the mandate allows within that block, which guards against same-block sandwiches. |

### Deposits are pro rata

A new LP pays for exactly their slice of the current position (paid straight to the pool) and their slice of the idle tokens. The cost is computed exactly, with the pool's own rounding. A deposit never moves the existing LPs' tokens, so it can't be used to make the vault trade at a manipulated price. `test_depositCannotBeUsedToDumpIdleAtBadPrice` covers this: the attack it checks drained about 2.4% from LPs in an earlier version.

## The range-fit backtest

The question: over the last 64 evenly spaced blocks of the pair's reference pool, how often did the price move by at most half of this vault's widest allowed range between two samples? What was the biggest move, and the total? Every rule that stops cherry-picking (below) is enforced by one shared function, `_accept`, whichever way the result arrives.

### Path 1: on-chain history proofs (no off-chain trust)

[`VeilVaultBacktest.recordSamples`](src/VeilVaultBacktest.sol) takes each sample block's RLP header plus `eth_getProof` data. For each sample it checks four things:
1. **The header hashes to the chain's own hash for that block.** It looks this up with `BLOCKHASH` for the last 256 blocks, and otherwise in the **EIP-2935** history contract (last 8191 blocks).
2. **The header is for that block number.** Its block-number field must match.
3. **The account proof is valid.** It leads from the header's `stateRoot` to the PoolManager's `storageRoot`.
4. **The storage proof is valid.** It leads from that root to the reference pool's `Slot0`, and the slot must exist with a non-zero price.

It then stores the tick. The proofs are checked with OpenZeppelin's audited `TrieProof` and `RLP` (vendored, see Credits).

`finalizeFromHistory` reads the window's 64 stored ticks and computes the same statistics as the circuit.

- **Same numbers as the circuit:** `test_historyPathMatchesCircuit` gives it the circuit fixture's 64 ticks and checks it matches the circuit's numbers exactly.
- **Tested against real Unichain Sepolia data:** a header, account proof and storage proof for each of 5 real blocks ([`test/fixtures/history_samples.json`](test/fixtures/history_samples.json)). They are rejected if the hash is unavailable, if the header belongs to another block or is relabelled, if a proof is tampered with, or if the proof is for another slot, another PoolManager or the time before the pool existed.
- **Cost:** about 570k gas per sample.
- **Limit:** each sample must be recorded within 8191 blocks (about 2.3 h on Unichain) of its block. Recorded samples are kept and shared by every vault, so a keeper can record as it goes for longer windows.
- **Tooling:** [`script/run_backtest.sh`](script/run_backtest.sh) requests a backtest, fetches the 64 proofs ([`script/fetch_samples.sh`](script/fetch_samples.sh)), records them in batches and finalizes.

### Path 2: Brevis (ZK coprocessor), an optional proof path

| Where | What |
|---|---|
| [`circuit/backtest.go`](circuit/backtest.go) | Brevis app circuit (Go, `brevis-sdk` v0.3.33). Reads the reference pool's `Slot0` from the PoolManager's storage at 64 blocks `start + i*step` and extracts the tick. It counts how often the price moved by at most half the range width between samples, plus the biggest and total move. It requires all 64 samples, the exact blocks, the same contract and slot, and a non-zero price. |
| [`src/VeilVaultBacktest.sol`](src/VeilVaultBacktest.sol) | On-chain receiver. Implements Brevis's `brevisCallback(bytes32 vkHash, bytes output)`. It checks the caller (BrevisRequest), the circuit's verifying-key hash, and every pinned field: vault, reference pool slot, window, step, sample count and width. Requests are consumed, so replays fail, and only a newer window can replace a stored result. |
| [`circuit/backtest_test.go`](circuit/backtest_test.go), [`test/VeilVaultBacktest.t.sol`](test/VeilVaultBacktest.t.sol) | Tests for both halves (see below). |

**Nobody can cherry-pick the result:**
- **The pool:** the admin pins one reference pool per token pair. A never-traded lookalike pool is rejected (tested).
- **The window:** derived on-chain from the current block on a fixed grid.
- **The samples:** all 64, at exact blocks.
- **The width:** the vault's own `maxWidthTicks`.

Anyone can request a backtest.

**What is and isn't demonstrated:**
- ✅ **A real PLONK proof, made and verified locally.**
  - `go run ./cmd/prove -srs <dir>` compiles the full Brevis host circuit (1,866,380 constraints) and runs the PLONK setup with Brevis's KZG SRS (`kzg_srs_100800000_bn254_MAIN_IGNITION`, 3.2 GB, checksum checked by the SDK).
  - It then proves the demo backtest and verifies the proof. Proving takes about 12 s, the full run about 2.5 min, with about 5 GB of RAM on an M-series Mac.
  - The verifying key, proof and summary are committed in [`circuit/artifacts/`](circuit/artifacts/). Our circuit's vk hash is `0x2bd0f0791151e98f8394ebe99baca4930cd4047d76e1bd81272da2a23d47add0`.
- ✅ **`TestProofArtifacts` re-checks the committed proof in seconds, without the SRS.** It rebuilds the public inputs from the 64 demo samples and checks:
  - the proof verifies;
  - the proven output is byte-for-byte the fixture the Solidity tests decode;
  - the proof fails for a different width, for different prices, and even for one changed storage bit that leaves the output unchanged.
- ✅ **The inputs come from Brevis's own `BuildCircuitInput`, run offline.** That builds the input commitments, Merkle root, toggles commitment, dry run and keccak output commitment.
  - A loopback stand-in answers the two gateway calls it makes.
  - The stand-in's "dummy" padding commitments never reach the Merkle tree, because all 64 slots are used, but they are public inputs. A proof for Brevis would need Brevis's real values ([`circuit/offline_input.go`](circuit/offline_input.go)).
- ✅ **The circuit logic matches a plain-Go reference model.** It rejects wrong results, wrong blocks, other pools or contracts, missing samples and zero prices.
- ✅ **The callback is tested with a simulated BrevisRequest** (Foundry `vm.prank`), using the real vk hash above.
- ❌ **Not yet run through Brevis's network**, so there is no storage proof of real chain data and no on-chain delivery.
  - The vk hash that BrevisRequest passes on-chain is Poseidon(Brevis's aggregation-circuit digests, our vk hash). The digests are served only by Brevis's gateway.
  - The gateway of the newest SDK (v0.3.33, `appsdkv3.brevis.network`) answered **502 Bad Gateway** when tested (2026-12-01). The TLS connection itself works.
  - `go run ./cmd/prove -srs <dir> -brevis-digest` and the opt-in `TestLiveGatewayDryRun` will compute the full hash and run the live dry run once the gateway is back.
- **Scope:** same-chain only. Brevis's documented deployments list Ethereum → Arbitrum, and I found no Unichain deployment. So on Unichain, results come from path 1. The Brevis path stays for chains where Brevis runs, and for history older than 8191 blocks.
- **Honest naming:** this checks whether a range width fits a pair's real volatility. It is not a full simulation of a strategy.

## Partner integrations

**Unichain.** VeilVault is deployed and running on Unichain Sepolia (chain 1301), and its backtest is proven from Unichain's own block-hash history.

- **Deployment:** the hook, the backtest contract and the test pools are deployed against Uniswap's PoolManager on Unichain Sepolia by [`script/DeployVeilVault.s.sol`](script/DeployVeilVault.s.sol). Addresses are in [`deployments/1301.json`](deployments/1301.json) and [below](#live-on-unichain-sepolia-chain-1301).
- **Unichain's EIP-2935 block hashes:** [`src/VeilVaultBacktest.sol`](src/VeilVaultBacktest.sol)
  - reads Unichain's block-hash history contract ([`HISTORY_STORAGE`](src/VeilVaultBacktest.sol#L57), [`_blockHash`](src/VeilVaultBacktest.sol#L281)) to check each submitted block header;
  - verifies the storage proof of a pool's Slot0 against that header in [`recordSamples`](src/VeilVaultBacktest.sol#L213);
  - scores the vault's range width over the proven samples in [`finalizeFromHistory`](src/VeilVaultBacktest.sol#L224). No oracle is involved.
- **Tested with real Unichain Sepolia blocks:** [`test/VeilVaultHistoryProof.t.sol`](test/VeilVaultHistoryProof.t.sol), using [`test/fixtures/history_samples.json`](test/fixtures/history_samples.json).
- **Live result:** vault 0's first backtest was proven from 64 real Unichain Sepolia samples ([details](#live-on-unichain-sepolia-chain-1301)).
- **Frontend:** the app targets Unichain Sepolia ([`frontend/src/lib/chain.ts`](frontend/src/lib/chain.ts)). It builds and checks the block headers in the browser and submits the proofs ([`frontend/src/lib/proofs.ts`](frontend/src/lib/proofs.ts)).

Brevis is not a partner integration here: the Brevis path above has not run on Brevis's network.

## Repository layout

```
src/VeilVaultHook.sol          hook + vaults + commit/reveal + scoring + fees + migration
src/VeilVaultBacktest.sol      range-fit backtest: history-proof path + Brevis receiver
src/vendor/openzeppelin/       OpenZeppelin RLP + TrieProof (v5.7.0, see Credits)
script/                        deploy, backtest deploy, proof fetch + submit
src/libraries/VaultMath.sol    valuation helpers
circuit/                       Brevis app circuit (Go) + tests + reference model + offline input builder
circuit/cmd/prove/             PLONK setup (Brevis SRS) + prove + verify
circuit/artifacts/             committed verifying key, demo proof, summary
test/VeilVaultHook.t.sol       core tests (incl. attacks and fuzzing)
test/VeilVaultRealisticPool.t.sol  18-decimals vs 6-decimals token at ~$2,000 (tick ~ ±200,000)
test/VeilVaultBacktest.t.sol   Brevis receiver tests
test/VeilVaultHistoryProof.t.sol  history proofs with real Unichain Sepolia data + finalize
test/fixtures/                 output fixture generated by `go test` in circuit/
frontend/                      web app (Vite + React + viem) for the live Unichain Sepolia deployment
docs/                          beginner explainer (PDF + LaTeX source)
```

## Running

Tool versions are pinned in `mise.toml` (Foundry 1.7.1, Go 1.26, Node 24).

```sh
git clone --recurse-submodules <repo-url>   # libraries are git submodules (pinned in foundry.lock)
forge test                     # 75 Solidity tests
cd circuit && go test ./...    # circuit tests + re-verifies the committed proof; regenerates the fixture
cd circuit && go run ./cmd/prove -srs <dir>   # PLONK setup with Brevis's SRS (3.2 GB download), prove, verify
```

`test/fixtures/backtest_output.json` is committed. Re-run the Go tests after changing the circuit's output layout.

## Deploying

[`script/DeployVeilVault.s.sol`](script/DeployVeilVault.s.sol) deploys a complete demo:
- two test tokens;
- the hook at a mined address whose low bits are its permissions;
- a VeilVault pool and a plain reference pool, with Uniswap's test routers;
- a vault with a first deposit, and one swap through it;
- the Brevis backtest receiver.

Addresses are written to `deployments/<chainId>.json`.

```sh
# local
anvil &
forge script script/DeployVeilVault.s.sol --rpc-url http://127.0.0.1:8545 --private-key <anvil key> --broadcast

# Unichain Sepolia (uses Uniswap's PoolManager there)
source .env   # PRIVATE_KEY, POOL_MANAGER=0x00b036b58a818b1bc34d502d3fe730db729e62ac
forge script script/DeployVeilVault.s.sol --rpc-url https://sepolia.unichain.org --private-key $PRIVATE_KEY --broadcast
```

### Live on Unichain Sepolia (chain 1301)

| Contract | Address |
|---|---|
| VeilVaultHook | [`0xA3268adC4127c9cADEB2A5D5D9A54A2695eA8880`](https://sepolia.uniscan.xyz/address/0xA3268adC4127c9cADEB2A5D5D9A54A2695eA8880) |
| VeilVaultBacktest | [`0x8E0fa865A8827d70AC19E355DCd8A68a2A3Eda68`](https://sepolia.uniscan.xyz/address/0x8E0fa865A8827d70AC19E355DCd8A68a2A3Eda68) (step 20 blocks; history-proof path) |
| PoolManager (Uniswap) | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Test tokens vvWETH / vvUSD | [`0x2128b017…7AcE`](https://sepolia.uniscan.xyz/address/0x2128b017A84172E31047A8aCC090BeCe84757AcE), [`0xA2A23509…323F`](https://sepolia.uniscan.xyz/address/0xA2A23509F2b9E1B71BceBb5ae15C22F455Cd323F) |
| Swap / liquidity test routers | [`0x7580CEd1…A22d`](https://sepolia.uniscan.xyz/address/0x7580CEd1f9FE6F27D8F96ac4645DC4768be7A22d), [`0xbA734Ad5…79d5`](https://sepolia.uniscan.xyz/address/0xbA734Ad511cF24819761EAd34C4779193d3879d5) |

- **Vault 0** holds a 1,000 + 1,000 token deposit, and a swap has gone through it.
- **Pool ids:** the VeilVault pool is `0x5ff367b1…cdb1` and the reference pool is `0xed4144e4…5b8e`. All values are in [`deployments/1301.json`](deployments/1301.json).
- **Results here arrive through on-chain history proofs (path 1).** It is deployed without a BrevisRequest, since Brevis has no Unichain deployment.
- **First live backtest (vault 0, 2026-12-01).** The reference pool's price was moved with test swaps, then all 64 real samples were proven on-chain from Unichain's own block hashes ([`deployments/samples-1301-vault0-69222520.json`](deployments/samples-1301-vault0-69222520.json)) and finalized.
  - **Window:** blocks 69,222,520–69,223,780, every 20 blocks.
  - **Result:** **52 of 63 steps in range (82.5%)** for the mandate's 1,200-tick width. Biggest move 899 ticks, total 15,919.
  - **Transactions:** 8 batches of proofs plus the finalize, about 62M gas in total. Finalize tx: [`0x00a98be4…2599`](https://sepolia.uniscan.xyz/tx/0x00a98be46c0a1c7b25534b73ea237e4ee8c1ac68a7193a3175291735e4bd2599).
  - **Check:** the stored numbers equal an independent recomputation from the values the RPC reported.

## Frontend

[`frontend/`](frontend/) is a single-page app for the live Unichain Sepolia deployment. It talks to the contracts directly, with no backend. Connect any browser wallet; the app adds and switches to Unichain Sepolia itself.

- **Vault:** live price, range chart, value, mandate. Deposit and withdraw with on-chain previews, swap through the vault pool, and mint test tokens.
- **Curator:**
  - **Commit:** the plan hash is computed in the browser (the plan never reaches an RPC before the reveal). The plan and salt are saved locally and downloaded as a backup.
  - **Reveal and expire:** a countdown to the reveal window, live checks against the mandate, then reveal and execute, or expire.
  - **Become a curator:** anyone can create their own vault to try the curator flow.
- **Track record:** every commitment with its status, the revealed range, and the score against just holding.
- **Backtest:** the proven result, the price path and per-step chart, and "Request & prove". That button runs the whole history-proof path from the browser: it fetches the headers and `eth_getProof`s, records them in batches of 12 (about 8.2M gas each) and finalizes. A new run replaces the vault's displayed result.
- **Protection:** the in-block guard's live numbers, and a button that simulates adding liquidity directly so you can watch the hook block it.

```sh
cd frontend
npm install
npm run dev          # http://localhost:5173
npm run build        # static site in dist/ (relative paths, host anywhere)
npm run sync         # after forge build / a redeploy: copy ABIs + deployments/1301.json into src/generated/
npm test             # read-only checks against the live chain (plan hash, pool ids, headers, proofs, simulated txs)
```

`npm run e2e` is a click-through in headless Chrome against a local anvil fork. It acts as vault 0's curator, impersonated by anvil, so no key is used. It covers deposit, withdraw, swap, commit, reveal, expire, scoring, the guard probe, and creating and funding a new vault. Usage is at the top of [`frontend/scripts/e2e-fork.mjs`](frontend/scripts/e2e-fork.mjs).

## Known limits

- **Hidden only until it runs.** After a move, the new range is visible on-chain, so copycats are always one move behind rather than blocked.
- **The reveal transaction should be sent privately** (private RPC) or on a chain without a public mempool. Otherwise it can be seen in the instant before it executes. The price band and the in-block guard limit the damage but don't remove all MEV.
- **Commit-time scoring reads the spot price.** It is only guarded against moves within the same block.
- **The fee's "just hold" basket resets when a fee is paid.** A fee charged mid-trend can understate later losses. `feePeriod` limits how often that can happen.
- **v1 simplifications:**
  - Leftover tokens that don't fit a new range's ratio stay idle.
  - ERC-20 pairs only (no native ETH).
  - Shares are internal balances, not transferable tokens.
- **Not audited.**

## Credits

- [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks): `BaseHook`, `CurrencySettler`.
- Uniswap v4 core and periphery: core libraries, `HookMiner`, `V4Quoter`, and the test utilities `Deployers`, `PoolSwapTest` and `PoolModifyLiquidityTest`.
- [forge-std](https://github.com/foundry-rs/forge-std) v1.17.0 (in `lib/forge-std/`, MIT/Apache-2.0).
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) v5.7.0: `RLP` and `TrieProof` (itself based on Optimism's `MerkleTrie`), vendored in `src/vendor/openzeppelin/`. The only change is that `require(cond, CustomError())` is rewritten as `if (!(cond)) revert CustomError();`, because Uniswap v4's `PoolManager` pins solc 0.8.26.
- [Brevis SDK](https://github.com/brevis-network/brevis-sdk): circuit API. The receiver's callback interface follows Brevis's `BrevisApp`. The receiver itself was written for this project.
- Uniswap Hook Incubator course material on hook-owned liquidity and rebalancing, for the concepts. No course code was copied.
