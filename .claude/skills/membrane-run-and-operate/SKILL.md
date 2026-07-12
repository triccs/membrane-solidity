---
name: membrane-run-and-operate
description: >-
  Runbook for RUNNING and DEPLOYING the membrane-solidity system: the exact CI
  test commands and per-suite match-path recipes, the two deploy scripts
  (DeployLiquidationCore = core slice, DeployFullSystem = all 21 organs), the
  _assertConformance deploy-sim gate, the local anvil live-chain flow
  (script/anvil-test.sh + DeployLocalExtras Multicall3 etch), broadcast/cache
  artifact conventions, the A–J mainnet operational checklist, and the
  ownership / SET-ONCE-sink handoff runbook. LOAD THIS when the task is: "run
  the tests", "which forge test command", "deploy the system", "run the deploy
  script", "conformance gate", "deploy sim failing", "wire the organs", "anvil
  scenario", "run-latest.json", "hand off ownership to governance", "mainnet
  checklist", "SET-ONCE sink", "re-run the gate after a wiring change", or any
  question about how this repo is exercised, deployed, or operated.
---

# membrane-run-and-operate

Imperative runbook for exercising and deploying the Membrane Solidity port. All
commands run from the repo root `/Users/EBmic/membrane-solidity`. Verified
against the working tree **as of 2026-07-08**; the repo is dirty (bad-debt
waterfall rework in flight), so this skill anchors on **function names, script
constants, and doc sections**, not raw line numbers in the churny contracts.

**Vocabulary (defined once):** *organ* = one deployed protocol contract (CDP,
Debt, Oracle, …). *Wiring* = the post-deploy `initialize(...)` / setter calls
that connect organs. *Conformance gate* = the `require(...)` block at the end of
each deploy script that asserts the real cross-organ graph and makes a mis-wire
fail the deploy **simulation** instead of mainnet. *SET-ONCE sink* = a setter
that reverts if called twice — you get one shot.

## When NOT to use this skill

- **Recreating the build environment, EIP-170/via_ir/submodule/OZ build traps** →
  `membrane-build-and-env`.
- **WHY the wiring graph is shaped this way, the organ/auth map, invariants** →
  `membrane-architecture-contract`.
- **The decision-gated launch campaign (land the WIP, EIP-170 size reduction,
  the A–J checklist executed as a campaign)** → `membrane-launch-campaign`
  (this skill *reproduces* the checklist; that skill *drives* it).
- **How to MEASURE coverage / mutation / invariants** →
  `membrane-diagnostics-and-tooling`.
- **What counts as sufficient test evidence, adding tests** →
  `membrane-validation-and-qa`.
- **How changes are classified/gated/merged (drift gates, PR checklist)** →
  `membrane-change-control`. This skill never routes around those gates.

---

## 1. The four run/deploy entrypoints

| File | What it is | How you run it |
|---|---|---|
| `script/DeployLiquidationCore.s.sol` | **Core slice** — Oracle, Collateral, RevenueDistributor, Debt, CDP, Auction, LiqQueue, LiquidationEngine + CDT/collateral tokens. Mirrors `membrane-core/deploy/osmosis_deploy.sh` constants. | `forge script script/DeployLiquidationCore.s.sol --sender <addr>` |
| `script/DeployFullSystem.s.sol` | **Full 20-organ system** — core slice PLUS Transmuter, LtvDisco, CapController, Staking, Vesting, Governance, PointsSystem, SystemDiscounts, Acquisition, TwalOracle, FounderRevenue. Carries the A–J mainnet checklist. | `forge script script/DeployFullSystem.s.sol --sender <addr>` |
| `script/DeployLocalExtras.s.sol` | **Local-only tooling** — etches canonical Multicall3 for frontend read-batching. PORT-ONLY, idempotent, no-op on real chains. | `forge script script/DeployLocalExtras.s.sol` (or `.run()` in a test) |
| `script/anvil-test.sh` | **Live-chain smoke** — boots anvil, runs the Stream-3 fixed-rate peg-debt end-to-end scenario (`test/anvil/CdpFixedRatePegDebt.s.sol`), asserts exit-0, kills anvil. | `bash script/anvil-test.sh` |

Both scripts read `GOVERNANCE` (default `0xBEEF`) and `UNISWAP_V3_SWAP_ROUTER`
(default `address(0)` ⇒ sell wall off) from the env. `DeployFullSystem`
additionally reads `FOUNDER` (default `0xF04D`), used for **both** the
`FounderRevenue` recipient (`DeployFullSystem.s.sol:227`) and the `Vesting`
founder (`:308`); `DeployLiquidationCore` has no founder organ and ignores
`FOUNDER` (setting it before a core-slice deploy is a silent no-op).

---

## 2. forge test anatomy

### 2.1 The CI-literal commands (`.github/workflows/foundry.yml`, job `build-test-coverage`)

Run these verbatim to reproduce CI locally, in order:

```bash
forge build --sizes                                    # NOTE: FAILS at HEAD — see §2.4
forge test -vvv                                         # 5-minute CI budget
forge script script/DeployLiquidationCore.s.sol --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
forge script script/DeployFullSystem.s.sol      --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
forge coverage --ir-minimum --no-match-coverage 'test/|script/' --report summary
```

- **Test budget:** the `Test` step has `timeout-minutes: 5`. Keep the full suite
  under 5 minutes wall time; a slow new test that blows the budget fails CI even
  if every assertion passes. The one deliberately expensive test
  (`test_StressUltra_10000Iters_1MBids_TightAlt`) is why `foundry.toml` lifts
  `block_gas_limit` — per-call gas is still asserted `≤ 600k` in-test.
- **Coverage gate:** a follow-on step enforces `MIN_LINE=95`, `MIN_BRANCH=90` on
  the `Total` row. `--ir-minimum` is required (the full via_ir pipeline OOMs
  under coverage instrumentation); `--no-match-coverage 'test/|script/'`
  excludes test and script files from the denominator.

### 2.2 Per-suite match-path recipes

`forge test -vvv` runs everything. To run one suite, use `--match-path`:

| Suite | Location | Command |
|---|---|---|
| Unit / per-organ | `test/*.t.sol` (top level) | `forge test --match-path 'test/*.t.sol'` |
| One organ | e.g. `test/Cdp.t.sol` | `forge test --match-path 'test/Cdp.t.sol'` |
| Invariants (Quint-mirrored handlers) | `test/invariants/` | `forge test --match-path 'test/invariants/*'` |
| Differential / trace replay | `test/differential/` | `forge test --match-path 'test/differential/*'` |
| Regression (`Bug01..Bug07`) | `test/regression/` | `forge test --match-path 'test/regression/*'` |
| Stream 1 (oracle route / onboarding) | `test/Stream1/` | `forge test --match-path 'test/Stream1/*'` |
| Stream 3 (CDP fixed-rate) | `test/Stream3/` | `forge test --match-path 'test/Stream3/*'` |
| Stream 4 (deployment venue / recall) | `test/Stream4/` | `forge test --match-path 'test/Stream4/*'` |
| DeploymentVault (Yearn venue slice) | `test/DeploymentVault/` | `forge test --match-path 'test/DeploymentVault/*'` |
| Adversarial ("kill" + reentrancy) | `test/*Kill.t.sol`, `test/DeploymentVault/Reentrancy.t.sol` | `forge test --match-path 'test/*Kill.t.sol'` |

> **No directory is literally named `redteam`.** The adversarial surface is the
> `*Kill.t.sol` files (`CdtOracleKill.t.sol`, `CreditPriceControllerKill.t.sol`)
> plus `test/DeploymentVault/Reentrancy.t.sol`. Don't grep for `redteam/`.

Combine with `--match-test <fn>` / `--match-contract <C>` to narrow further.

### 2.3 The `--no-match-test anvil` convention

The mutation harness (`scripts/mutation-sandbox.sh`) runs
`forge test --match-path '<TEST_MATCH>' --no-match-test anvil` to keep mutation
kills **hermetic** — no test that depends on a live anvil/RPC leaks into a
mutation run. The live-chain scenario itself lives OUTSIDE `forge test`: it is a
forge **script** at `test/anvil/CdpFixedRatePegDebt.s.sol`, run only via
`script/anvil-test.sh` (§4). Mirror the `--no-match-test anvil` flag whenever you
script a run that must not require a live chain.

### 2.4 `forge build --sizes` FAILS at HEAD (EIP-170) — expected, as of 2026-07-08

The CI `Build` step is `forge build --sizes`, which **fails** the PR when any
runtime bytecode exceeds the EIP-170 limit of **24,576 bytes**. At the current
working tree, `Cdp`, `LtvDisco`, and `Transmuter` are over the limit. This is the
hardest live launch-readiness problem. The size table and the reduction plan live
in `membrane-build-and-env` (build side) and `membrane-launch-campaign` (the
campaign to fix it) — do not re-derive numbers here; re-verify with
`forge build --sizes` (see Provenance).

---

## 3. Deploy story

### 3.1 Two scripts, one pattern

Both scripts follow: **deploy organs in dependency order → grant token roles →
one-shot `initialize` wiring → conformance gate → log addresses.** `DeployFullSystem`
captures every organ into a `Sys` struct (`DeployFullSystem.s.sol`, `struct Sys`)
so the gate and logger can reference them. The `Sys` field order IS the deploy
order:

```
cdt, mbrn, wethToken, oracle, twal, collateral, founderRevenue, revdist,
discounts, debt, cdp, auction, liqQueue, engine, sellWall, points, vesting,
staking, governance, disco, acquisition, transmuter, capController
```

`DeployLiquidationCore` deploys only the first slice (through `engine`, plus a
`sellWall` if `UNISWAP_V3_SWAP_ROUTER` is set) and leaves the optional organs at
`address(0)` (guarded no-ops), so the core is independently deployable.

### 3.2 Deploy ordering — prediction-free except Debt→CDP

The scripts deploy in strict dependency order so every constructor already has the
addresses it needs. **Exactly one CREATE-address prediction exists:** Debt needs
the CDP address, and CDP is deployed as the very next `CREATE` from the same
sender. Both scripts do:

```solidity
uint256 nonce = vm.getNonce(owner);
address predictedCdp = vm.computeCreateAddress(owner, nonce + 1); // CDP = the create AFTER Debt
// ... new Debt(..., predictedCdp, ...) ...
Cdp cdp = new Cdp(cp);
require(address(cdp) == predictedCdp, "CDP address prediction mismatch");
```

**Debt and CDP must stay ADJACENT in the deploy sequence.** Insert anything
between them and the nonce math breaks and the `require` fires. All other cycles
are broken by **post-deploy wiring, not prediction** (`_wire()` in
`DeployFullSystem`):

| Cycle | How it's broken |
|---|---|
| RevDist ↔ Transmuter | RevDist defers its Transmuter sink to `address(0)`; Transmuter's `TConfig` takes the already-deployed RevDist; then `revdist.setTransmuter(...)` (SET-ONCE) wires back **and flushes held revenue**. Same shape for `setDiscoExcessYield`. |
| Transmuter ↔ CapController | Transmuter deploys first; `CapController` ctor takes it; `transmuter.initialize(ltvDisco, capController)` wires back. |
| Auction ↔ Staking | Kept **asymmetric on purpose** (`sendToStakers=false`, `Auction.stakingContract=0`) so there is no cycle. Enabling staker fees means redeploying Auction with a predicted Staking address (checklist §E). |

### 3.3 The conformance gate — `_assertConformance()` / the core script's require block

Every unit and integration test wires its OWN stack, so a mis-wire in a deploy
**script** is invisible to `forge test`. The gate is the only thing that sees the
real graph. Each `require` traces to a real incident:

| Assertion | What it catches (the incident) |
|---|---|
| `LiqQueue.positionsContract == engine` | The shipped bug: `liqQueue.initialize(cdp)` when the **ENGINE** is the caller of `q.liquidate` (`Cdp → engine._step4 → queue.liquidate`). Wrong wire ⇒ every queue liquidation reverts `NotPositionsContract` on mainnet. Regression: `test/LiquidationQueueWiring.t.sol`. |
| `engine.liqQueue == liqQueue` | Engine can't route to the queue. |
| `engine.positionView == cdp`, `engine.feeExtractor == cdp`, `engine.badDebtSink == cdp` | The headline wiring of this branch — CDP serves the position snapshot and seizes/sells collateral. Zero here ⇒ liquidation runs in the old accounting-only no-op mode. |
| `revdist.transmuter == transmuter`, `revdist.discoExcessYield == disco` | The SET-ONCE sinks are live, so held junior/senior/disco revenue actually flushes to its destination instead of stranding. |
| `capController.transmuter == transmuter` | Transmuter↔CapController back-wire completed. |
| `governance.stakingVotingPower == staking` | Voting power reads the live Staking organ. |
| `cdt.hasRole(BURNER_ROLE, liqQueue)` and `... revdist` | The **latent runtime gap the core script leaves open**: the queue burns bidder CDT and `revdist.absorbFromReserve` burns reserve. Missing grant ⇒ runtime revert. The full deploy closes it; the core deploy does not grant these. |
| `revdist.founderRevenueRecipient == founderRevenue`, `founderRevenueExpiry == vesting.founderVestStart + FOUNDER_VEST_DURATION_S`, `vesting.founder != 0`, `founderRevenue.owner == vesting.founder` | Founder vest + revenue skim (**PORT-ONLY**, no Rust counterpart) is wired coherently and auto-expires exactly 4y after vest start (`FOUNDER_VEST_DURATION_S`). |

### 3.4 How CI runs the gate — as sims

CI runs each script as a **simulation** (no `--broadcast`, no `--rpc-url`), which
still executes every `require`. `forge script` exits non-zero when a `require`
reverts, so a bad wire fails the PR:

```bash
forge script script/DeployLiquidationCore.s.sol --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
forge script script/DeployFullSystem.s.sol      --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
```

The `--sender` is the canonical Foundry default. **Any fresh sender works** — the
CDP prediction is nonce-relative, not address-absolute. This step has its own
`timeout-minutes: 5`.

> **THE RULE — re-run the gate after ANY wiring change.** If you touch a
> constructor argument, an `initialize(...)` call, a role grant, or the deploy
> ordering, re-run BOTH sims. This is checklist item **J** and it is
> non-negotiable change control (see `membrane-change-control`). A green
> `forge test` does NOT cover the deploy graph.

---

## 4. Local live-chain flow

### 4.1 `script/anvil-test.sh` walkthrough

`bash script/anvil-test.sh` runs a full boot→scenario→teardown:

1. **`set -euo pipefail`** + a `trap cleanup EXIT` that `kill`s anvil — so a
   failed assertion never leaks a background anvil process.
2. **Boot:** `anvil --silent --port 8545 --host 127.0.0.1 --code-size-limit 49152`.
   The `--code-size-limit 49152` (48 KiB) lifts EIP-170 so the oversized CDP can
   deploy locally. (`PORT` env overrides the port.)
3. **RPC-readiness poll:** loops `cast block-number` up to 10× with `sleep 0.5`
   before proceeding — do not assume anvil is instant.
4. **Run the scenario** as account #0 (`DEPLOYER_PK=0xac09...ff80`):
   `forge script test/anvil/CdpFixedRatePegDebt.s.sol:CdpFixedRatePegDebtScript
   --rpc-url ... --broadcast --skip-simulation --slow --disable-code-size-limit -vv`.
   `--disable-code-size-limit` is the forge-side counterpart to anvil's flag;
   `--slow` sends txs one-at-a-time; `--skip-simulation` broadcasts directly.
5. Prints `==> all scenarios passed` on exit-0.

> **⚠️ Size-limit watch (as of 2026-07-08):** `--code-size-limit 49152` (48 KiB)
> assumes CDP fits under 48 KiB. If CDP's current runtime size exceeds 49,152
> bytes, the local scenario will revert at CDP deploy with a code-size error
> **before the EIP-170 reduction lands**. The inline comment in the script that
> says "~36KB" is **stale** — do not trust it; confirm the real size with
> `forge build --sizes` and raise `--code-size-limit` if the deploy reverts.
> [Flag, don't route around — this is the EIP-170 problem surfacing locally.]

### 4.2 `DeployLocalExtras.s.sol` — Multicall3 etch

Bare anvil nodes (not started with the default genesis predeploys) lack the
canonical Multicall3 at `0xcA11bde05977b3631167028862bE2a173976CA11`, which the
frontend needs for viem/wagmi read-batching. `DeployLocalExtras.run()` →
`etchMulticall3()` `vm.etch`es the canonical runtime bytecode there.

- **Idempotent:** guarded by `if (MULTICALL3.code.length != 0) return false;` — a
  **no-op on every real chain and testnet** (Multicall3 is predeployed on 250+
  chains identically), and safe to run repeatedly locally.
- It etches the **runtime bytecode** rather than deploying the 0.8.12 source,
  which can't compile under this repo's solc 0.8.28 / post-Paris EVM
  (`block.difficulty` is a hard error).
- PORT-ONLY tooling — excluded from parity audits. Tested by
  `test/DeployLocalExtras.t.sol` (etches into `forge test`'s empty canonical
  address and drives a live `aggregate3` batch).

---

## 5. Artifact conventions — never ground truth

| Path | What it holds |
|---|---|
| `broadcast/<Script>.s.sol/<chainId>/run-<ts>.json`, `run-latest.json` | Per-run tx log from `forge script --broadcast`. `chainId 31337` = local anvil. These are **last-local-run artifacts**, checked into git but representing a throwaway local sim — **NOT** a canonical mainnet deployment record. |
| `cache/` | Forge's build/script cache. Local, disposable. |
| `out/` | Compiled artifacts (ABIs, bytecode). Rebuilt by `forge build`. |

**Rule:** treat `broadcast/**/31337/*` and `run-latest.json` as evidence a script
*ran locally once*, never as the source of deployed addresses. A real deployment's
addresses come from the `console2.log` output (`_log()` in `DeployFullSystem`) of
the broadcast run against the real chain, recorded in your deployment log — not
inferred from a committed 31337 artifact.

---

## 6. MAINNET OPERATIONAL CHECKLIST (A–J)

Reproduced faithfully from the header of `script/DeployFullSystem.s.sol`. The
script is launch-faithful for the cross-organ **wiring** and sims clean, but it
deploys a representative, oracle-less, single-collateral system with **mock
tokens**. The steps below are chain-specific and CANNOT be encoded in the script.
**Items A–D are REQUIRED for the system to function; E–J are launch hygiene.**
`membrane-launch-campaign` executes this list as a decision-gated campaign.

- **A. REAL TOKENS** — every token the script deploys is a PLACEHOLDER mock.
  (The canonical EVM token model is TBD — revisit before launch.) Replace each
  `new MembraneToken(...)` collateral with the REAL ERC20 at its canonical
  address. Do NOT assume the ad-hoc CDT/MBRN mint here is the launch model — wire
  CDT/MBRN per the canonical EVM token deployment, THEN grant protocol roles (§7)
  to the live organs. Set `GOVERNANCE` to the real multisig (default `0xBEEF`).
- **B. FULL COLLATERAL BASKET** — the script onboards ONE representative asset (a
  WETH mock) to prove the wiring sims. Define the REAL basket + risk-modeled LTVs
  (e.g. WETH/WBTC/USDC/wstETH). *(The Osmosis basket ATOM/OSMO/allBTC/NobleUSDC
  is NOT the EVM target and is not a source of truth for LTVs.)* Per asset:
  `collateral.addAssetAtInstantiate(AssetParams{...})` (onlyOwner);
  `cdp.registerSupplyCap(denom, cap)`; `cdp.setAssetToken(denom, token)`;
  `liqQueue.addQueue(denom, maxPremium, bidThreshold, token)`;
  `engine.setCollateralToken(denom, token)`.
- **C. ORACLE PRICE SOURCES** — without these EVERY `getPrice()` fails, so
  liquidations, the solvency gate, and the sell wall do NOT function. For EACH
  collateral AND for CDT itself: `oracle.addAsset(asset, OracleSource{uniswapPool,
  twapSecs≥MIN_TWAP_SECS, uniswapInverted, decimals, isUsdPar})` (onlyOwner).
  Optionally seed `oracle.setFallbackPrice(asset, price)` (onlyGovernance).
  Median-route V3 sets install via `oracle.setRouteOracle(...)` (onlyLtvDisco).
- **D. SELL-WALL ADAPTER** — set `UNISWAP_V3_SWAP_ROUTER` to the ORIGINAL
  deadline-bearing V3 SwapRouter (mainnet
  `0xE592427A0AEce92De3Edee1F18E0157C05861564`), **NOT** SwapRouter02
  `0x68b3…Fc45` (it dropped `deadline`; the adapter's `ISwapRouter` targets v1 —
  see the L0 pinned-selector test). Per collateral:
  `sellWall.setSwapConfig(token, denom, abi.encodePacked(token, fee, [mid, fee,]
  cdt))` (onlyOwner). Review `maxSlippage` (default 90%) per asset.
- **E. AUCTION → STAKING** — kept deferred (`sendToStakers=false`,
  `stakingContract=0`) to avoid the Auction↔Staking ctor cycle. If staker fee
  revenue is wanted, redeploy Auction with `stakingContract` set (predict
  Staking's address) and `sendToStakers=true`; document the prediction.
- **F. OWNERSHIP HANDOFF** — transfer owner from the deployer EOA to the
  governance timelock/multisig for **every** organ, and revoke the deployer's
  token MINTER/BURNER admin once protocol roles are granted. (See §7 for the
  mechanism.)
- **G. TIMELOCKED CONFIG** — post-launch tuning of splits/rates/windows and any
  cross-organ field reachable only via `_applyConfigChange` goes through
  `requestConfigChange → 14d + 2d → executeConfigChange`. Deploy-time links are
  set at construction or via the immediate setters.
- **H. ECONOMIC PARAMETERS** — RE-EVALUATE every constant (LTVs, liq fee,
  interest, dispersal window, acquisition rates, governance quorum/threshold)
  against the launch risk model before broadcasting. The script's constants
  mirror `osmosis_deploy.sh` / launch-sane values and are **placeholders**.
- **I. SEEDING** — initial MBRN supply/distribution, Vesting allocations (bounded
  by the `totalAllocationCap` passed to Vesting — `10_000_000e18` in the script),
  and bootstrap liquidity.
- **J. RE-RUN THE GATE** — after ANY wiring change, re-run the deploy sim; the
  `_assertConformance()` block + the CI `Deploy conformance (sim)` step must stay
  green. (This is §3.4's rule.)

---

## 7. Ownership & SET-ONCE wiring runbook

### 7.1 The two-role model (every organ)

Every organ inherits `MembraneAccessControl` (`contracts/lib/AccessControl.sol`)
and is constructed with `(owner, governance)`:

- **`owner`** — holds `onlyOwner` setters and `requestConfigChange`. Starts as the
  **deployer EOA**. Two-step transfer: deployer calls `proposeOwnerTransfer(new)`,
  then `new` calls `acceptOwnerTransfer()` (checklist **F**). `renounceOwnership()`
  exists but is terminal.
- **`governance`** — holds `onlyGovernance` paths + timelocked config. Baked at
  construction from the `GOVERNANCE` env. Rotate via `updateGovernance(new)`
  (`onlyGovernance`).

### 7.2 SET-ONCE sinks — get them right the first time

These setters revert on second call. There is no fix-up after mainnet except
redeploying the organ:

| Setter | Guard | Consequence of wrong value |
|---|---|---|
| `revdist.setTransmuter(addr)` | `SinkAlreadyWired` (`RevenueDistributor.sol`) | Wrong Transmuter permanently receives flushed junior/senior tranche revenue. Also flushes all currently-held assets on the wiring call. |
| `revdist.setDiscoExcessYield(addr)` | `SinkAlreadyWired` (`RevenueDistributor.sol`) | Wrong Disco permanently receives the disco excess-yield portion. Flushes held disco assets on call. |
| Every organ's `initialize(...)` | `AlreadyInitialized` (e.g. `Cdp.sol`) | The **entire cross-organ wiring is one-shot per organ** — you cannot re-`initialize` to correct a bad peer address. Rerun the deploy. |

**Operational consequence:** the wiring in `_wire()` is not idempotent. On a real
chain you get exactly one broadcast to wire each organ correctly. This is *why*
the conformance gate exists — run the sim, read the gate green, THEN broadcast.

### 7.3 Token roles handed to organs (from the deploy scripts)

`DeployFullSystem` grants (revoke/hand-off deployer admin per checklist F once
live):

```
CDT.MINTER_ROLE  → Debt
CDT.BURNER_ROLE  → CDP, Debt, LiqQueue, RevenueDistributor
MBRN.MINTER_ROLE → Auction, Acquisition, Staking
```

`DeployLiquidationCore` grants only `CDT.MINTER_ROLE→Debt` and
`CDT.BURNER_ROLE→{CDP, Debt}` — it **omits** the LiqQueue + RevDist burner grants
(the latent gap the full deploy closes and the gate asserts). If you deploy the
core slice standalone, grant those two before any liquidation or reserve absorb.

---

## Provenance and maintenance

Re-verify each volatile claim group with the command shown. Ground truth is the
**working tree**, dirty as of 2026-07-08.

| Claim group | Re-verification command |
|---|---|
| CI commands, test budget, coverage thresholds, deploy-sim step + `--sender` | `cat .github/workflows/foundry.yml` |
| Deploy ordering, `Sys` organ list, the A–J checklist text, `_assertConformance` requires | `sed -n '30,140p;168,192p;520,600p' script/DeployFullSystem.s.sol` |
| Core-slice constants, role grants, core require block | `cat script/DeployLiquidationCore.s.sol` |
| anvil boot flags, `--code-size-limit 49152`, scenario path | `cat script/anvil-test.sh` |
| Multicall3 etch idempotency / PORT-ONLY status | `sed -n '25,47p' script/DeployLocalExtras.s.sol` |
| SET-ONCE sink guards (`SinkAlreadyWired`) | `grep -n "SinkAlreadyWired\|function setTransmuter\|function setDiscoExcessYield" contracts/RevenueDistributor.sol` |
| Two-step ownership + governance model | `grep -n "proposeOwnerTransfer\|acceptOwnerTransfer\|updateGovernance\|_initAccessControl" contracts/lib/AccessControl.sol` |
| EIP-170 size failure (Cdp/LtvDisco/Transmuter over 24,576B) + anvil 48 KiB adequacy | `forge build --sizes` (slow; via_ir) — then compare Cdp runtime vs `49152` |
| Test-suite topology (suites, no `redteam/` dir) | `ls test/ test/invariants test/differential test/regression test/Stream1 test/Stream3 test/Stream4 test/DeploymentVault` |
| `--no-match-test anvil` convention | `grep -n "no-match-test anvil" scripts/mutation-sandbox.sh` |
| Broadcast artifacts are local (31337) sims | `ls broadcast/*/31337/` |
| drift.yml checks stale membrane-core `main` (KNOWN OPEN — flag, don't route around) | `grep -n "repository:\|ref:" .github/workflows/drift.yml` (no `ref:` ⇒ default branch) |
