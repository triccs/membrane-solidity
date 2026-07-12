---
name: membrane-launch-campaign
description: >
  The executable, decision-gated campaign for membrane-solidity's hardest live
  problem — mainnet launch readiness — with the EIP-170 contract-size violations
  (Cdp, LtvDisco, Transmuter all exceed the 24,576-byte runtime limit) as its
  core workstream. Load this skill when the task is any of: "get us to mainnet",
  "launch readiness", "contract too large", "EIP-170", "exceeds the runtime size
  limit", "reduce contract size", "code size limit",
  "land the bad-debt-waterfall WIP", "mainnet checklist", "are we ready to
  deploy", or when CI's `forge build --sizes` step is red. It sequences the
  work: stabilize the dirty working tree, measure the size baseline, execute the
  ranked size-reduction menu, run the A–J operational checklist, and clear the
  residual-findings gate — every phase with exact commands, expected numbers,
  and branch-on-mismatch arrows.
---

# Membrane Launch Campaign

**Mission**: take `/Users/EBmic/membrane-solidity` from its current state (dirty
working tree, three contracts violating EIP-170, structurally red CI) to a
mainnet-launchable state.

**Success is measurable, never judged by eye.** The campaign is DONE when all of
the following hold simultaneously, with evidence links in the closing PR:

| # | Exit criterion | Command | Pass condition |
|---|---|---|---|
| S1 | Size gate | `forge build --sizes` | exit 0; runtime AND initcode margin ≥ 0 for every deployable contract |
| S2 | Test suite | `forge test` | exit 0, zero failures; test count recorded |
| S3 | Conformance sims | the two `forge script` sims (Phase 3) | exit 0 |
| S4 | Coverage gate | `scripts/coverage.sh` | line ≥ 95%, branch ≥ 90% (CI thresholds, `.github/workflows/foundry.yml` env `MIN_LINE`/`MIN_BRANCH`) |
| S5 | Checklist A–J | Phase 3 table | every row checked with evidence link |
| S6 | Residual findings | Phase 4 table | each item fixed OR carries a dated accepted-risk ruling in `audit/artifacts-2026-07/06-REMEDIATION.md` |

**When NOT to use this skill**: build environment breakage or from-scratch setup
→ `membrane-build-and-env`. Deploy-script anatomy, anvil flow, broadcast
conventions → `membrane-run-and-operate`. How change gating works in general
(what the drift gate is, why the conformance sim exists) →
`membrane-change-control`. Measuring coverage/mutation/invariants →
`membrane-diagnostics-and-tooling`. What the organs do and why →
`membrane-architecture-contract`. The post-launch peg→float research agenda →
`membrane-research-frontier`.

**Definitions (once, for zero-context readers)**:
- **EIP-170**: Ethereum mainnet rejects deployment of any contract whose
  *runtime* bytecode exceeds 24,576 bytes. **EIP-3860** separately caps
  *initcode* at 49,152 bytes. Both are hard chain rules — no flag, no override
  on mainnet.
- **Organ**: this repo's term for one production contract.
  `script/DeployFullSystem.s.sol` instantiates **21 distinct production contract
  types** (Acquisition, Auction, CapController, Cdp, Collateral, Debt,
  FounderRevenue, Governance, LiqQueue, LiquidationEngine, LtvDisco,
  MembraneToken ×2 = CDT+MBRN, Oracle, PointsSystem, RevenueDistributor, Staking,
  SystemDiscounts, Transmuter, TwalOracle, UniswapV3SellWallRouter, Vesting) —
  plus mock collateral tokens the sim substitutes for real assets. Count organs
  against the deploy script, not the round "20".
- **CDT / MBRN**: the protocol's debt token (CDT, a CDP-minted stablecoin that
  is pegged at launch and designed to float later — see Phase 4.3) and its
  governance/equity token (MBRN).
- **Frozen-core doctrine**: core organs are deployed immutable — no proxies, no
  admin upgrade path (`specs/AUTONOMOUS_COLLATERAL.md` §9.4: "No upgradeable
  proxies"). This constrains which size fixes are legal (Phase 2).
- **WIP**: as of 2026-07-08 the working tree carries a large uncommitted
  bad-debt-waterfall rework (~244 tracked files changed vs HEAD `04ba404`).

---

## Standing known issues (flag, do not route around)

| ID | Issue | Evidence | Campaign handling |
|---|---|---|---|
| K1 | CI's `forge build --sizes` step (`.github/workflows/foundry.yml:34`) exits 1 at committed HEAD — the whole `foundry.yml` job fails at step 3, so the test/sim/coverage steps behind it never run in CI | Reproduced locally 2026-07-08 against both the dirty tree and a clean HEAD clone. UNVERIFIED whether GitHub Actions history is actually red (no Actions API access at authoring time) | Until Phase 2 lands, run S2–S4 gates **locally** for every PR. Do NOT delete or weaken the `--sizes` step (fenced, Phase 2) |
| K2 | `.github/workflows/drift.yml` checks out the sibling Rust repo `membrane-core` with no `ref:` (drift.yml, "Checkout membrane-core baseline" step) — it resolves to the remote default branch `main`, which is ~11 months stale. The canonical parity ref is branch `new-age-cdp`, tip `c87c2ff7` — the exact commit hash `specs/SPEC_MAP.md` rows are anchored to | `drift.yml` checkout block; `specs/SPEC_MAP.md:7`; `membrane-core` is checked out on `new-age-cdp` at `c87c2ff70` locally (verified 2026-07-08) | FLAG in every parity-touching PR. Re-pointing the checkout is an owner/change-control decision (`membrane-change-control`), not something this campaign does unilaterally. Never treat membrane-core's dirty uncommitted working tree as canonical |
| K3 | Spec-over-Rust precedence: where `specs/SPEC_MAP.md` amendments or `specs/quint/` modules deliberately diverge from the Rust, the SPEC wins | Owner ruling 2026-07-08; precedence rule stated inline at `Transmuter.sol` ("Quint primary, Rust where Quint doesn't model") | Any parity claim raised during this campaign is judged spec-first — see `membrane-port-semantics` |

---

## Phase 0 — Stabilize the working tree

**Why first**: every size number in Phase 1 moves when the WIP lands (measured
delta at 2026-07-08: Cdp +3,171 B runtime dirty-vs-HEAD). Size work on top of an
unlanded 244-file rework is wasted twice.

### 0.1 Inventory the WIP

```bash
cd /Users/EBmic/membrane-solidity
git status --porcelain | awk '{print $1}' | sort | uniq -c
git diff --stat HEAD | tail -1
```

**Expected (2026-07-08; re-verified unchanged 2026-07-11)**: 241 `M`, 2 `D`, 1
`AM` (the `openzeppelin-contracts-upgradeable` submodule pointer), 229 `??`
(473 total porcelain lines; 244 tracked vs HEAD); `git diff --stat` tail ≈
"244 files changed, 6109 insertions(+), 755 deletions(-)".

→ If the tree is already clean: skip to 0.4, then Phase 1.
→ If the diff is materially larger/different: the WIP has moved since this
skill was written — re-derive the split plan below from the live diff, don't
trust this section's counts.

### 0.2 Decide: land whole, or split

The WIP is the bad-debt-waterfall rework (reserve → disco → junior → senior
cascade; canonical spec `specs/BAD_DEBT_WATERFALL.md`). Decision rule:

| Condition | Action |
|---|---|
| Full suite green on the dirty tree (0.3) | Land as ONE reviewed PR through change control — do not fragment a semantically coupled rework |
| Suite red only in WIP-touched areas | Fix forward inside the WIP branch; do not land red |
| Untracked files (`??`) unrelated to the waterfall (scratch, notes) | Split OUT of the landing PR — they are not part of the rework |
| Any change to `contracts/lib/` math primitives | Triggers the `formal-verification` skill's merge gate BEFORE landing |

Landing goes through the full `membrane-change-control` gate set: PR +
conformance sims + coverage + drift + the CAPITAL_LOSS_SURFACE rule (any new
governance-tunable param needs its row in `specs/CAPITAL_LOSS_SURFACE.md`
BEFORE the execute handler — `specs/CAPITAL_LOSS_SURFACE.md:129`). Spec-sync:
contract edits of this size will trip `.claude/hooks/check-spec-sync.sh` — run
the `sync-verbose-specs` skill as part of the landing PR.

### 0.3 Gate: full local green

```bash
forge test 2>&1 | tail -5          # full suite; CI budget for this is 5 min
```

**Expected**: exit 0. Last dated full-suite snapshot: 1585/1585 passing
(`.claude/skills/formal-verification/references/stack-status.md`, snapshot
2026-06-09 — stale; the live count is higher). **Record the live count** — it
is the Phase-0 baseline for S2.

→ If failures: check `cache/test-failures` first. As of 2026-07-08 (cache mtime
Jul 6) it lists 3 failures tied to the dirty tree:
`test_Liquidate_BadDebt_RoutesToCascade`,
`test_ProjectedStartingLtv_ThreePeers_NewBeatsAll`,
`test_ProjectedStartingLtv_ThreePeers_NewIsMedian`. These are WIP-state
failures — triage them as part of landing the WIP (see
`membrane-debugging-playbook`), not as pre-existing regressions, unless they
also reproduce on a clean HEAD checkout.

### 0.4 Gate: conformance sims green

```bash
forge script script/DeployLiquidationCore.s.sol \
  --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
forge script script/DeployFullSystem.s.sol \
  --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38
```

(Exact CI commands from `.github/workflows/foundry.yml`, "Deploy conformance
(sim)" step. The sender is the canonical Foundry default; address prediction is
nonce-relative so any fresh sender works.)

**Expected**: both exit 0. Each script ends in a conformance `require()` block
asserting the real cross-organ wiring graph — `DeployFullSystem.s.sol` via an
`_assertConformance()` function (def :532, called :389); `DeployLiquidationCore.s.sol`
via an inline `require()` block in `run()` (:242-246, under its "Deploy-conformance
gate" comment). `DeployLiquidationCore` has no `_assertConformance` function.

→ If a sim reverts: the WIP changed cross-organ wiring. Fix the deploy script
in the SAME PR as the wiring change (`membrane-run-and-operate` has the script
anatomy). Never mark Phase 0 done with a red sim.

**PHASE 0 EXIT**: WIP landed (or explicitly split with an owner-visible note),
`git status` clean-enough (submodule pointer noise aside), S2 + S3 green
locally, baseline test count recorded.

---

## Phase 1 — Baseline measurement

### 1.1 Measure

```bash
cd /Users/EBmic/membrane-solidity
forge build --sizes 2>&1 | grep -E '^\| (Cdp|LtvDisco|Transmuter) '
forge build --sizes > /dev/null 2>&1; echo "exit=$?"
```

Both commands verified working 2026-07-08. A warm-cache run takes seconds; a
cold build (via_ir, 187 source files) took ~9m40s on the authoring machine —
see `membrane-build-and-env` before concluding the build hangs.

### 1.2 Expected numbers

**Measured by this skill's author, 2026-07-08, dirty working tree; LtvDisco row
refreshed 2026-07-11 (see note)** (the load-bearing gate data — re-measure after
Phase 0 lands and update this table via a skill-maintenance PR):

| Contract | Runtime (B) | Runtime margin | Initcode (B) | Initcode margin | Must shed (runtime) |
|---|---:|---:|---:|---:|---:|
| Cdp | 49,802 | **−25,226** | 51,069 | **−1,917** | ≥ 25,226 B (50.7% of itself) |
| LtvDisco | 48,144 | **−23,568** | 49,062 | +90 | ≥ 23,568 B (48.9%) |
| Transmuter | 37,910 | **−13,334** | 39,425 | +9,727 | ≥ 13,334 B (35.2%) |

**2026-07-11 refresh note**: a fresh `forge build --sizes` (runs=200, dirty
tree) reproduced Cdp and Transmuter byte-for-byte, but LtvDisco grew +1,076 B
runtime since 2026-07-08 (was 47,068 / −22,492 / 47,986 / +1,166). Its initcode
margin has collapsed to **only +90 B** (was +1,166) — LtvDisco is now one small
edit away from breaching EIP-3860's 49,152-byte initcode cap. No fourth
production violator appeared.

Limits: runtime 24,576 B (EIP-170), initcode 49,152 B (EIP-3860). Note Cdp
violates BOTH. These three are the only production violators — every other
deployable contract has positive margins, but the tightest headroom is NOT
LiquidationEngine (+5,740). The tightest deployable non-violators are the
DeploymentVault UUPS-implementation family (out/ cache, 2026-07-08 WIP tree,
volatile): DeploymentVaultUSDe 23,801 B runtime / **+775 B** margin — under 1 KB
— then DeploymentVaultYearnV2 +2,158, DeploymentVault4626 +2,410,
DeploymentVaultAaveV3 +2,720, Oracle +4,407, all ahead of LiquidationEngine
(18,836 B, +5,740). These implementations are still EIP-170-bound.

**At committed HEAD `04ba404`** (measured 2026-07-08 by a separate clean-clone
build during the discovery pass — reproduced independently, but not by this
author's own clone; re-verify if HEAD-vs-WIP deltas become load-bearing):
Cdp 46,631 (−22,055), LtvDisco 42,288 (−17,712), Transmuter 34,907 (−10,331).

→ If your numbers differ by more than ~1 KB from whichever state you're in
(HEAD vs post-Phase-0): the tree moved since 2026-07-08 — your fresh numbers
win; update this table.
→ If a FOURTH contract shows a negative margin: new code was added since this
was written; add it to the campaign scope and to this table.
→ If `forge build --sizes` exits 0 already: Phase 2 is done or someone weakened
the gate — check `git log -p .github/workflows/foundry.yml` and `foundry.toml`
for tampering BEFORE celebrating.

**PHASE 1 EXIT**: fresh post-Phase-0 deficit table recorded in the campaign PR
description. This is the denominator for every Phase 2 decision.

---

## Phase 2 — Size reduction (the ranked solution menu)

**The honest arithmetic first**: Cdp must shed >50% of its own runtime bytes.
No single menu item below plausibly yields that. Plan Cdp as (a)+(b)+(e)
measured first, with (f) as the pre-authorized fallback *if and only if* the
measured sum falls short. Transmuter (−13.3 KB) is the most likely to close on
(a)+(b) alone. Work order: **Transmuter → LtvDisco → Cdp** (cheapest win first
proves the method; Cdp is the hardest and benefits from the learned playbook).

**Measurement loop after every single change**:

```bash
forge build --sizes 2>&1 | grep -E '^\| (Cdp|LtvDisco|Transmuter) '
forge test 2>&1 | tail -3
```

Record (bytes shed, tests green) per change in the PR. A change that sheds
bytes but breaks a test is not a win — revert or fix before the next change.

**Compiler-wide change caveat**: any menu item that touches every contract's
codegen (menu (d) `optimizer_runs`; a solc/config bump) must be re-checked
against the FULL `forge build --sizes` table, not just the 3-violator grep
above. S1 gates on *every* deployable contract, and the tightest non-violator
margin is under 1 KB (DeploymentVaultUSDe, +775 B — §1.2). A compiler-wide
change that pushes a DeploymentVault implementation past 24,576 B would be
invisible to the grep yet fail S1.

### The menu, ranked

#### (a) Deployed-library extraction — RANK 1 (highest yield per risk)

**Mechanism**: `contracts/lib/CdpInternal.sol` (`library CdpInternal`, 811
lines, 11 internal/private functions as of 2026-07-08) and
`contracts/lib/CdpFixedRate.sol` (`library CdpFixedRate`, 561 lines, 6
functions) are `internal`-visibility libraries — the compiler INLINES their
code into Cdp's bytecode (their own deployed stubs measure 57 B in the sizes
table). Changing selected functions to `external`/`public` makes them live in a
separately deployed library that the contract calls via `DELEGATECALL`,
removing those bytes from Cdp's runtime. ~150 call sites in Cdp reference these
two libraries (grep count, 2026-07-08). LtvDisco and Transmuter have no
existing helper libraries — extraction there means first carving pure/
structural helpers out into new libraries (same pattern; more design work).

**Expected yield**: ESTIMATE — the two libraries are ~1,372 source lines vs
Cdp's 4,384; if bytecode scales roughly with source, order 5–10 KB off Cdp.
Measure per-function: flip one function's visibility, rebuild, record. Do not
trust this estimate; trust the loop.

**Theory obligations** (write these into the PR description):
1. **Delegatecall semantics**: an external library function executes in the
   caller's storage context with the caller's `msg.sender`/`msg.value`
   preserved. Functions that only take value-type/memory args (the
   "pure/structural helpers" CdpInternal was explicitly created to hold) are
   safe by construction. Functions taking `storage` pointers still work but
   must be re-reviewed for reentrancy assumptions — the call now leaves the
   contract's code.
2. **Frozen-core compatibility**: a linked library address is baked into the
   contract bytecode at deploy time and immutable forever — this does NOT
   violate `specs/AUTONOMOUS_COLLATERAL.md` §9.4 (it is not an upgradeable
   proxy). State this explicitly in the PR to preempt the doctrine objection.
3. **Deploy-script impact**: linked libraries must be deployed and linked in
   `script/Deploy*.s.sol`; the conformance sims (Phase 0.4) are the gate.

**Verification**: full suite + both sims + the measurement loop. If any
extracted function is in a liquidation hot path, also re-run the gas canary
(see (d) obligations).

#### (b) Prune the view/lens surface out of core contracts — RANK 2

**Mechanism**: frontend-only view functions cost runtime bytes in the core
organ. `contracts/lens/FrontendLens.sol` already exists for exactly this
(read-only aggregator, 4,280 B runtime, +20,296 margin — room to grow). Move
frontend-only views there; tag the move PORT-ONLY (no Rust counterpart —
`membrane-port-semantics` has the tagging convention).

**Rough surface (regex counts, 2026-07-08 — treat as leads, not gospel)**:
~31 view functions in Cdp, ~32 in LtvDisco, ~12 in Transmuter.

**Expected yield**: ESTIMATE — a few KB per contract; each pruned view also
removes its selector-dispatch and ABI-coder bytes.

**Theory obligations**:
1. **Cross-organ views are NOT prunable**: other organs consume views via
   interfaces (e.g. the LiquidationEngine reads position state from Cdp via
   `ILiquidationPositionView`; Collateral reads `IDiscoOracle.queryAverageLTV`
   from LtvDisco). Before pruning any view, grep `contracts/` and `script/`
   for callers: `grep -rn "<fnName>" contracts/ script/`. Only views whose
   sole consumers are tests/frontends may move.
2. **Test rewiring**: tests that consumed the pruned view must point at the
   lens; coverage gate (S4) must stay ≥ 95/90.
3. **KNOWN-BY-DESIGN note**: record the moved surface in the PR so parity
   audits don't flag "missing handler" (spec-first precedence, K3).

#### (c) Custom-errors / revert-string sweep — RANK 3, measured ≈ ZERO here

**Measured 2026-07-08**: `grep -Ec 'require\([^;]*"' contracts/Cdp.sol
contracts/LtvDisco.sol contracts/Transmuter.sol` → **0, 0, 0**. The big three
already use custom errors throughout (Cdp alone has 93 `revert CustomError`
statements). **Yield on the three violators: ~zero. Do not spend time here.**
Kept on the menu only because it is the standard first move in generic
size-reduction advice — here it is already done. If a future contract joins
the violator list, run the grep before assuming the same.

#### (d) `optimizer_runs` tuning — RANK 4 (measure, then decide)

**Mechanism**: `foundry.toml` sets `optimizer_runs = 200` (with `via_ir =
true`, solc 0.8.28). LOWER runs values bias the optimizer toward smaller code
at the cost of higher runtime gas; higher values do the opposite.

**Yield of this knob — MEASURED 2026-07-11 (dirty tree).**
`FOUNDRY_OPTIMIZER_RUNS=1 forge build --sizes` (the floor — the most this knob
can give) vs the runs=200 §1.2 baseline:

| Contract | Runtime runs=200 | Runtime runs=1 | Δ runtime | Still over EIP-170 by |
|---|---:|---:|---:|---:|
| Cdp | 49,802 | 49,350 | −452 B | 24,774 |
| LtvDisco | 48,144 | 47,773 | −371 B | 23,197 |
| Transmuter | 37,910 | 37,792 | −118 B | 13,216 |

(Initcode Δ is identical: Cdp −452, LtvDisco −371, Transmuter −118.) **Verdict:
even the maximum-compression floor closes <1% of each contract's runtime
deficit** and does not clear a single violator, while costing runtime gas
compiler-wide. This knob is a rounding error against the ≥13–25 KB deficits —
do NOT rely on it; the real work is (a)+(b)+(e)/(f).

**Theory obligations**:
1. **Gas regression on hot paths**: quantify before/after. The repo's natural
   canary is the in-test per-call `liquidate` gas assertion (≤ 600k) inside
   `test_StressUltra_10000Iters_1MBids_TightAlt` (`test/LiqQueue.t.sol`). There
   is no committed `.gas-snapshot` (verified 2026-07-08) — create one on the
   pre-change tree with `forge snapshot`, then `forge snapshot --diff` after.
2. This knob applies compiler-wide (single profile) — it changes EVERY
   contract's gas profile, not just the violators'. The PR must say so.

#### (e) Dead / de-scoped surface removal — RANK 5 (small, cheap, legitimate)

**Known dead surface inside the violators (as of 2026-07-08)**:

| Surface | Evidence | Note |
|---|---|---|
| `Cdp.freezeTimer` + its read path | `grep -n freezeTimer contracts/Cdp.sol` (storage decl + one read); registered dead as L4 in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md:71` (the verbatim "dead `freezeTimer` read (fails open, harmless)" phrasing is at `06-REMEDIATION.md:200`) | Removal = bytes + closes L4 |

**Theory obligations**:
1. **KNOWN-BY-DESIGN cross-check is mandatory**: a surface is only removable if
   `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` (read it FIRST) or an owner
   ruling says it's dead. "Looks unused to me" is not evidence — some surfaces
   are deliberately present-but-unwired by design (e.g. the LiquidationEngine's
   `debtAuction` sink).
2. Update the KNOWN-BY-DESIGN entry (removed, date, PR) — stable IDs are never
   renumbered (`membrane-docs-and-writing` has the entry template).

**Expected yield**: ESTIMATE — sub-KB to low-KB. Take it anyway; it is free
correctness hygiene.

#### (f) Contract split / static facets — LAST RESORT, heavy obligations

**Only after (a)–(e) are measured and the deficit table still shows red.** The
PR MUST open with the measured-yield table proving (a)–(e) were insufficient.

**Mechanism**: carve a subsystem (e.g. Cdp's bad-debt-cascade orchestration or
the fixed-rate subsystem) into a separate, immutable, constructor-wired
contract. This is architecturally identical to how the system already splits
Debt/Collateral/LiquidationEngine out of the Rust monolith.

**Hard constraints**:
1. **No proxies, no diamonds, ever, on core organs** —
   `specs/AUTONOMOUS_COLLATERAL.md` §9.4 is doctrine: "No upgradeable proxies.
   ... The implementation a user signed up for is the implementation they keep,
   byte-for-byte, forever." A STATIC split into two immutable contracts is
   compatible with the doctrine; any delegatecall-facade/diamond/UUPS pattern
   is not. (The DeploymentVault periphery's delayed-UUPS is the documented
   exception for the EXTENSION surface, not the core.)
2. **Auth graph**: the new contract joins the wiring graph — every new
   privileged edge needs its `_assertConformance` assertion in
   `script/DeployFullSystem.s.sol`, and `membrane-architecture-contract`'s
   auth-graph section must be updated. New cross-organ calls need interface
   entries (the repo centralizes these in `contracts/interfaces/IPhaseD.sol` /
   `IPhaseO.sol` precisely to prevent signature drift).
3. **Parity**: a split changes the port's shape vs the Rust/Quint spec — it
   needs a SPEC_MAP note and a parity-audit pass (`port-parity-audit` skill).
4. **Full formal re-verification** of the moved subsystem per the
   `formal-verification` skill's standard — a split is exactly the kind of
   change mutation testing and the invariant suites exist to check.

### FENCED WRONG PATHS — do not do these

| Fence | Why |
|---|---|
| Do NOT delete or weaken the CI `forge build --sizes` step (`foundry.yml:34`) | It is the only automated EIP-170 gate. Deleting it converts a red CI into a mainnet deploy revert |
| Do NOT introduce UUPS/diamond/any delegatecall-upgrade proxy on core organs | Doctrine: `specs/AUTONOMOUS_COLLATERAL.md` §9.4. This is load-bearing for the protocol's autonomy claim, not a style preference |
| Do NOT strip runtime invariant hooks to save bytes without an owner ruling | The inline post-op invariant checks (e.g. Cdp imports `CdpInvariants` and runs post-op invariant steps in production paths) are defense-in-depth; they are also the on-chain half of the Foundry invariant suites. Bytes saved here are bought with the exact safety margin the launch depends on |
| Do NOT RAISE `optimizer_runs` hoping it helps size | Higher runs optimizes for runtime gas and GROWS code. Direction matters: lower = smaller |
| Do NOT "fix" anything by testing only with `--disable-code-size-limit` / anvil `--code-size-limit 49152` | Those flags exist in `script/anvil-test.sh` as documented DEV-TIME accommodations. Mainnet has no such flag. A green anvil run proves nothing about S1 |

**PHASE 2 EXIT**: `forge build --sizes` exit 0, all margins ≥ 0 (S1), full
suite + sims green, per-change yield ledger in the PR. Each menu item that
shipped went through change control individually (see Promotion protocol).

---

## Phase 3 — Mainnet operational checklist A–J

Source of record: the `MAINNET OPERATIONAL CHECKLIST` comment block at the top
of `script/DeployFullSystem.s.sol` (stable anchor: grep for that phrase). The
script itself deploys a representative, oracle-less, single-collateral system
with mock tokens — items A–D are REQUIRED for the system to function on
mainnet; E–J are launch hygiene. Each row below is a gated task; none may be
checked without its verification evidence.

| Item | Task (condensed from the script's own text) | Verification | Status flag |
|---|---|---|---|
| A | REAL TOKENS — replace every placeholder mock; CDT/MBRN deployment, mint/burn authority, supply, ownership per the canonical EVM token model; set `GOVERNANCE` env to the real multisig | Post-deploy assert script comparing on-chain token addresses + role grants against a launch manifest | **TBD — the script itself says the canonical EVM token model is not settled; owner decision required** |
| B | FULL COLLATERAL BASKET — real EVM collateral set with risk-modeled LTVs (the Osmosis basket is explicitly NOT the EVM source of truth); per asset: `addAssetAtInstantiate`, `registerSupplyCap`, `setAssetToken`, `addQueue`, `setCollateralToken` | Per-asset conformance asserts appended to the deploy run | **TBD-needs-risk-model** |
| C | ORACLE PRICE SOURCES — per collateral AND for CDT itself: `oracle.addAsset(...)` with real V3 pools; without this EVERY `getPrice()` fails and liquidations/solvency/sell-wall do not function | A read-back script calling `getPrice()` for every basket asset + CDT, all succeeding | REQUIRED |
| D | SELL-WALL ADAPTER — `UNISWAP_V3_SWAP_ROUTER` env must be the ORIGINAL deadline-bearing V3 SwapRouter (`0xE592427A0AEce92De3Edee1F18E0157C05861564`), NOT SwapRouter02 (dropped `deadline`; the adapter's interface targets v1); review `maxSlippage` per asset | The L0 pinned-selector conformance test + per-asset `setSwapConfig` read-back | REQUIRED |
| E | AUCTION → STAKING — deliberately deferred (`sendToStakers=false, stakingContract=0`) to avoid the constructor cycle; redeploy Auction with address prediction only if staker fee revenue is wanted | If deferred: a dated note in the launch PR. If done: sims re-run | Hygiene — note Staking.sol is registered NOT-IN-USE (`03-KNOWN-BY-DESIGN.md`); wiring it is a design decision, not a checkbox |
| F | OWNERSHIP HANDOFF — transfer owner from deployer EOA to governance timelock/multisig for EVERY organ; revoke deployer's token MINTER/BURNER admin | A loop-over-organs assert script: `owner() == multisig` for every production organ (the 21 types in Definitions, not a round "20"); deployer role checks all false | REQUIRED before announcing launch |
| G | TIMELOCKED CONFIG — post-launch tuning goes through `requestConfigChange` → 14d + 2d → `executeConfigChange` | Procedural — confirm no launch task depends on a same-day config change | Hygiene |
| H | ECONOMIC PARAMETERS — re-evaluate every constant (LTVs, liq fee, interest, dispersal window, acquisition rates, governance quorum/threshold) against the launch risk model | Signed-off parameter sheet linked in the launch PR | **TBD-needs-risk-model** |
| I | SEEDING — initial MBRN supply/distribution, Vesting allocations (bounded by `totalAllocationCap`), bootstrap liquidity | Balance/allocation read-back script | REQUIRED |
| J | RE-RUN THE GATE — after ANY wiring change, re-run both deploy sims; the `_assertConformance()` block + CI "Deploy conformance (sim)" step must stay green | The two `forge script` commands from Phase 0.4, exit 0 | REQUIRED, repeats after every A–I change |

**Governance caveat for F**: `Governance.sol` is an interim stand-in —
`castVote` takes caller-supplied voting power and the `stakingVotingPower`
address is set but never read (registered as C7 in
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`, with the explicit caveat to
gate deployment on wiring real stake reads). Handing ownership to an on-chain
Governance in this state would hand it to a bypass primitive. The safe F
target at launch is a multisig/timelock, with on-chain governance a post-launch
migration — get an owner ruling either way and record it.

**PHASE 3 EXIT**: table above fully checked in the launch PR, every REQUIRED
row with a command-output evidence link, every TBD row with a dated owner
ruling.

---

## Phase 4 — Residual findings gate

### 4.1 Deferred high-severity findings (H6 / H8)

Source of record: `audit/artifacts-2026-07/06-REMEDIATION.md` (sections "H8 —
Transmuter post-wipeout share resurrection" and "H6 — LiqQueue `liqPremium`
confers no payout benefit"). Status as of 2026-07-08:

| Finding | Status in the register | What closing it takes | Launch disposition required |
|---|---|---|---|
| H8 — Transmuter post-wipeout share resurrection | ATTEMPTED, REVERTED, DEFERRED — the share-"generation" fix corrupted the senior-refill epoch accounting (`test_seniorHaircut_stackedFifoRefill` caught it); reverted cleanly | A design pass reconciling share-generation invalidation with the senior-refill epochs (likely per-generation supply tracking) + formal re-verification | Fix, OR a dated accepted-risk ruling appended to `06-REMEDIATION.md` |
| H6 — LiqQueue `liqPremium` confers no payout benefit (dead code) | DEFERRED with analysis — the Rust prices bids at `oracle × (1 − premium)`; the port's fixed-pool pro-rata distribution has no per-bid price, so every rational bidder bids MIN_PREMIUM | Model-level re-architecture of the LiqQueue↔LiquidationEngine interface (pass oracle price, per-bid pricing, refund logic); parity-sensitive | Same: fix or dated ruling |
| H13–H15 + Medium/Low set | Listed "Still open (not started)" in `06-REMEDIATION.md` | Per-finding | Triage each: fix, accepted-risk ruling, or explicit post-launch deferral with rationale |

Do not silently ship a deferred High. The gate is: every row has either a merged
fix PR or a dated ruling. (An accepted-risk ruling is a legitimate outcome — the
register exists precisely so that acceptance is explicit, not accidental.)

### 4.2 L8 self-hardening audit gate (seed corpus)

What `audit/seed-corpus/README.md` actually defines (verified 2026-07-08): a
corpus of deliberately re-injected historical bugs ("seeds") that audit agents
are scored against —
- **Recall** gate: *Critical recall = 100%, Major ≥ 90%* — "a missed critical
  blocks the self-hardening loop from closing".
- **Precision** gate: *≥ 0.7 on clean control runs*.
- **Calibration**: Brier score of stated confidence vs ground truth, tracked
  per framing (no hard threshold stated — a trend metric).

The README frames these as loop-closure gates and calls a confirmed PoC
"launch-grade evidence"; treating the full recall/precision/calibration run as
a LAUNCH gate is the owner's stated intent (ruling 2026-07-08). **Current
status (per `audit/seed-corpus/SCALING.md`, 2026-07-08): only Cdp is seeded (10
seeds, 7 Critical/3 Major); the other 12 findings files are a pending backlog.**
So the launch-gate reading is: at minimum, run the Cdp campaign
(`.claude/workflows/audit-recall.js` is the scoring harness) and pass its
gates; the honest full gate needs the backlog converted first — scope that with
the owner (the corpus README and `membrane-validation-and-qa` cover method).

### 4.3 Monetary end-state statement (context every launch decision inherits)

Launch is the **pegged bootstrap phase**, not the end state. The protocol's
defining ambition is an AUTONOMOUS transition to a floating sovereign currency:

- `CapController` tracks CDT's external ratio (TWAP machinery activates only
  after a 10% external-ratio threshold — `MIN_EXTERNAL_THRESHOLD = 1e17` in
  `contracts/CapController.sol` — plus a minimum protocol age).
- `CreditPriceController` stays dormant until the baseline external-ratio TWAP
  crosses **30%**, then latches `activated = true` permanently (stable anchors
  in `contracts/CreditPriceController.sol`: the `activated` state var and the
  "Latch activation if the baseline TWAP has crossed 30%" function comment).
- After activation, RAI-style asymmetric redemption-price bands apply and the
  contract's own header says it plainly: "NO FIXED PEG / NO TARGET after
  activation". No governance trigger exists anywhere in this path.

**Launch obligation**: launch parameters must not block this transition. Any
Phase 3 item-H parameter choice that would permanently pin the external ratio
below the activation thresholds, and any Phase 2 change touching
CapController/CreditPriceController wiring, must be checked against this
end-state (deep dive: `membrane-defi-reference` for the mechanism,
`membrane-research-frontier` for the open questions).

**PHASE 4 EXIT**: 4.1 table fully dispositioned, 4.2 gate run with results
linked, 4.3 statement acknowledged in the launch PR.

---

## Promotion protocol (applies to EVERY phase)

No phase exits by assertion. Every change ships as a PR through the
`membrane-change-control` gates:

1. PR with the phase's evidence table (numbers, not adjectives).
2. `forge build --sizes` — until Phase 2 lands this is expected red in CI (K1);
   state the local numbers in the PR instead. After Phase 2: must be green.
3. `forge test` green (locally while K1 holds; in CI after).
4. Both conformance sims green (Phase 0.4 commands).
5. Coverage ≥ 95 line / 90 branch (`scripts/coverage.sh`).
6. Drift gate: `specs/scripts/check_drift.sh` + Quint-tree parity (with the K2
   caveat flagged, not routed around).
7. Spec sync: `sync-verbose-specs` if contract surfaces changed;
   CAPITAL_LOSS_SURFACE row BEFORE any new config handler.
8. Math-primitive changes additionally gate through the `formal-verification`
   skill's standard.

Success at each gate is a command exit code and a number in a table — never
"looks done".

---

## Provenance and maintenance

All volatile facts date-stamped 2026-07-08 (dirty working tree, HEAD `04ba404`,
branch `master`), except the §1.2 LtvDisco size row, the §2(d) optimizer_runs=1
yield table, and the Phase 0.1 diff-stat, which were re-measured 2026-07-11 (tree
otherwise unchanged). Re-verification one-liners per claim group:

| Claim group | Re-verify with |
|---|---|
| Size table (Phase 1) | `forge build --sizes 2>&1 \| grep -E '^\| (Cdp|LtvDisco|Transmuter) '` (the alternation pipes must be bare `\|`→`|` when copied; only the leading `^\|` is a literal) |
| Sizes gate exit code / K1 | `forge build --sizes > /dev/null 2>&1; echo $?` and `grep -n "forge build --sizes" .github/workflows/foundry.yml` |
| WIP shape (Phase 0) | `git status --porcelain \| awk '{print $1}' \| sort \| uniq -c; git diff --stat HEAD \| tail -1` |
| Stale-failure cache | `cat cache/test-failures` |
| Optimizer settings | `sed -n '1,10p' foundry.toml` |
| Zero revert-strings in the big three | `grep -Ec 'require\([^;]*"' contracts/Cdp.sol contracts/LtvDisco.sol contracts/Transmuter.sol` |
| CdpInternal/CdpFixedRate are internal libraries | `grep -n "^library" contracts/lib/CdpInternal.sol contracts/lib/CdpFixedRate.sol` |
| freezeTimer dead surface | `grep -n freezeTimer contracts/Cdp.sol` + L4 entry in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` |
| Checklist A–J text | `grep -n "MAINNET OPERATIONAL CHECKLIST" script/DeployFullSystem.s.sol` (read the block below it) |
| Conformance-sim commands | `grep -n -A6 "Deploy conformance" .github/workflows/foundry.yml` |
| Coverage thresholds | `grep -n "MIN_LINE\|MIN_BRANCH" .github/workflows/foundry.yml` |
| H6/H8 status | `grep -n "H8 —\|H6 —" audit/artifacts-2026-07/06-REMEDIATION.md` |
| Seed-corpus gates + backlog | `grep -n "Gate:" audit/seed-corpus/README.md; grep -n 'remaining .* findings files' audit/seed-corpus/SCALING.md` (the "12 findings files" claim; a bare `grep -c pending` returns 10 rows because the `M1-*-reaudit` row expands to 3 files) |
| 30% activation latch | `grep -n "activated\|30%" contracts/CreditPriceController.sol \| head` |
| No-proxy doctrine | `grep -n "No upgradeable proxies" specs/AUTONOMOUS_COLLATERAL.md` |
| K2 drift-branch issue | `grep -n -A4 "membrane-core" .github/workflows/drift.yml` and `git -C /Users/EBmic/membrane-core log -1 --format='%h %d'` |

When any re-verification diverges from this skill's stated numbers, the fresh
measurement wins — update this file in the same PR, and never renumber the
phase/fence/checklist IDs.
