---
name: membrane-research-frontier
description: >-
  Open problems where the membrane-solidity project can advance the state of the
  art, with a falsifiable milestone and the first three in-repo steps for each.
  Load this when the task is research-facing rather than ship-facing: framing what
  is NOVEL vs. known, deciding what must be PROVEN before an external claim, or
  scoping a research thread. Trigger phrases: "is this novel / publishable / SOTA",
  "autonomous peg to floating / sovereign currency transition", "CDT floats free of
  the peg", "CapController / CreditPriceController activation", "managed float",
  "L8 self-hardening audit", "seeded-vuln recall gate", "frozen-core / autonomous
  protocol", "what can we claim about the bad-debt waterfall / tranche PSM / LTV
  Disco", "reproducibility standard for a claim", "war-game the transition on a
  fork". If the request is to SHIP mainnet (size cuts, deploy) use the launch
  campaign; if it is to VALIDATE a diff use validation-and-qa. This skill is about
  frontier ambition and claim discipline, not day-to-day work.
---

# membrane-research-frontier

Where THIS repo can plant a flag, and the exact evidence bar for planting it.
Every item below is scoped to `/Users/EBmic/membrane-solidity`; run commands from
the repo root. Facts are dated **2026-07-08** against the current (dirty) working
tree — re-verify via `## Provenance and maintenance` before quoting a number.

## When NOT to use this skill

- **Shipping mainnet** (EIP-170 size cuts, deploy script, checklist A–J) →
  `membrane-launch-campaign`.
- **Day-to-day "is this diff good enough"** (coverage, mutation, invariant runs,
  the "verified enough" standard) → `membrane-validation-and-qa` and
  `membrane-diagnostics-and-tooling`.
- **The evidence-bar *process*** (hypothesis-predicts-numbers, idea lifecycle from
  flag to adoption/retirement) → `membrane-research-methodology`. This skill names
  the *problems*; that skill runs the *method*.
- **Authoring a Quint/Lean/Certora artifact** (worked recipes) →
  `membrane-proof-and-analysis-toolkit`.
- **The DeFi theory itself** (RAI redemption math, tranche/PSM, PD control) →
  `membrane-defi-reference`.

This skill is a *map of open frontiers plus the claim bar*. It does not replace the
change-control gates (`membrane-change-control`), and nothing here authorizes
routing around the drift gate, the PR checklist, the CAPITAL_LOSS_SURFACE
row-before-handler rule, or the bug-to-hardening protocol.

## The frontier map (owner-ranked, 2026-07-08)

| # | Frontier | Status of the asset in-repo | Formal-spec coverage | Flag ready? |
|---|---|---|---|---|
| 1 | **Autonomous peg → floating sovereign currency** (THE headline) | Implemented + dormant: `CapController.sol`, `CreditPriceController.sol` | **NONE** — no Quint module, no SPEC_MAP row | No — unspecced |
| 2 | **L8 self-hardening AI audit** | Corpus + 2-framing recall harness live for Cdp only | N/A (empirical) | No — 1 of 13 contracts |
| 3 | **Autonomous frozen-core protocol** | Spec'd + implemented (`AUTONOMOUS_COLLATERAL.md §9`) | Partial (onboarding lifts) | No — no fork war-game |
| 4 | **Novel DeFi mechanisms** (waterfall / tranche PSM / LTV Disco) | Implemented | Partial; some invariants are stubs | No — Certora unrun |

Read the row before you pitch the frontier. Every "flag ready? = No" has a concrete
blocker below; the milestone is what flips it to Yes.

## Standing rules (apply to ALL claims, no exceptions)

1. **Reproducibility standard** (full detail in the last section): every external
   claim needs an **exact command + pinned tool version + a saved log a stranger
   can re-run**. "Certora verifies the waterfall" is NOT a claim today — there is no
   run log (see Frontier 4). No log, no claim.
2. **Honesty / independence caveat.** The L8 loop is Claude specifying, Claude
   implementing, Claude auditing. Decorrelation is reconstructed only by
   context-framing; it is a **competence floor, not a safety proof**, and that
   sentence must accompany any external L8 claim (`audit/seed-corpus/README.md`).
3. **No oversell.** Anything unproven stays labeled `open` / `candidate` /
   `aspirational`. Nothing may contradict the repo's docs-of-record.
4. **NOT a frontier (owner ruling, 2026-07-08).** The *verified-port methodology*
   (CosmWasm→Solidity parity discipline) is useful internally but is **not** the
   flag this project plants. Do not pitch it as a contribution. (Port mechanics live
   in `membrane-port-semantics`.)

---

## Frontier 1 — Autonomous sovereign-currency float (THE defining ambition)

**The claim.** CDT launches as a pegged stablecoin (bootstrap phase). With **no
governance trigger**, once the protocol's own on-chain metric crosses a threshold,
the system graduates itself to a **free-floating sovereign currency** with no fixed
peg and no target. Treat pegged operation as scaffolding; the float is the point.

### Why current SOTA falls short

| System | Peg model | Autonomous transition? |
|---|---|---|
| USDC / USDT | Permanent hard peg, centralized redemption | No — never floats |
| DAI | Soft peg, governance-managed (PSM, DSR) | No — governance holds the peg |
| RAI / Reflexer | Floating redemption price (RAI-style) | **Launched floating**; governance-minimized, but never *transitioned* from a peg on an on-chain trigger |

Nothing in production **autonomously graduates** from a pegged bootstrap to a free
float on an on-chain condition. That specific transition is the open ground.

### This project's specific asset (verified 2026-07-08)

The full activation path is implemented and dormant by design:

1. **`Transmuter.transmute()`** calls `capController.updateOnSwap(cdtInTransmuter,
   totalCdtSupply)` best-effort (try/catch) after every swap
   (`Transmuter.sol`, `updateOnSwap` call site ~line 1668; wired in `initialize`
   ~line 2356; guard "a broken CapController must not block swaps").
2. **`CapController.updateOnSwap`** (`CapController.sol:109`, gated by an inline
   `msg.sender != transmuter` check reverting `NotTransmuter` at line 110 — not a
   modifier) writes an hourly TWAP ring buffer of the CDT *external ratio*
   `(totalSupply − cdtInTransmuter)/totalSupply` and runs a **PD control law**
   (`_evaluateControlLaw`, lines 216-262). Gates: `MIN_PROTOCOL_AGE = 180 days`,
   `MIN_EXTERNAL_THRESHOLD = 10%` (`1e17`). Cap is monotone non-decreasing.
   `getStateView()` returns `(currentCap, fastTWAP, baselineTWAP, lastUpdate,
   activated)`.
3. **`CreditPriceController._checkActivation`** (`CreditPriceController.sol:146`)
   reads `capController.getStateView()`'s `baselineTWAP` and **latches `activated =
   true` once it reaches `ACTIVATION_THRESHOLD = 30e16` (30%)** — the IMF ~30%
   currency-substitution threshold, sitting on top of CapController's own 10%/180d
   activation. No owner call; `syncActivation()` is permissionless.
4. Post-activation, **`poke()`** (line 162) moves **asymmetric RAI-style bands**:
   above ceiling → ceiling rises + redemption price falls; below floor → redemption
   price rises + floor frozen; within band → dead zone. Rate capped at
   `REDEMPTION_RATE_CAP = 15%/yr`. The redemption price is a **valuation source
   only** (Cdp reads it; it never mutates debt principal). One-way dependency: the
   controller reads the CDT oracle; the oracle never reads it back.

The contract documents the open sub-problem in its own header
(`CreditPriceController.sol:20-24`, verbatim): *"NO FIXED PEG / NO TARGET after
activation … the long-run target is intentionally open — flagged as future work
that does not block launch."*

### The open sub-problems (what "future work" actually means)

| Sub-problem | Where it bites |
|---|---|
| **Post-activation monetary policy is undefined** | With the floor frozen and redemption floating, *what stabilizes the float*? Band dynamics alone? A PID on the redemption rate? The contract says "intentionally open." |
| **Economics of the transition moment** | Reflexivity and front-running risk: `activated` latches irreversibly the first block `baselineTWAP ≥ 30%`. Who profits from being on the right side of that latch? |
| **ZERO formal spec of the activated regime** | Verified: **no** `specs/quint/organs/cap_controller.qnt` or `credit_price_controller.qnt` exists, and `grep -in 'creditprice\|capcontroller\|redemption\|float\|external ratio' specs/SPEC_MAP.md` returns **nothing**. The bootstrap (pegged) system is heavily spec'd; the end-state the whole project is named for is not modeled at all. |

What *does* exist: Solidity unit + kill tests — `test/CapController.t.sol`,
`test/CreditPriceController.t.sol`, `test/CreditPriceControllerKill.t.sol` (L7
mutation-kill set, 100% killable per the formal-verification stack as of 2026-06-23),
`test/invariants/CapControllerInvariants.t.sol`. Contract-level coverage is real;
**system-level transition coverage is absent.**

### First three concrete steps IN THIS REPO

1. **Verify the activation path end-to-end and write it down as a state machine.**
   Trace `Transmuter.transmute → CapController.updateOnSwap → getStateView →
   CreditPriceController.syncActivation/poke`. Enumerate every gate (180d age, 10%
   MIN_EXTERNAL_THRESHOLD, baseline-window slot count, 30% ACTIVATION_THRESHOLD) and
   every latch/monotone constraint. Deliverable: a diagram + a table of
   preconditions, checked into a design memo (template: `membrane-docs-and-writing`).
2. **Write the Quint module for the activated regime.** Add
   `specs/quint/solidity_lift/credit_price_float.qnt` (follow the `solidity_lift/`
   pattern — see `bad_debt_waterfall.qnt`). Model the asymmetric bands, the 15%
   rate cap, MIN/MAX rails, and the `activated` latch. State the invariants you
   expect to hold post-activation (e.g. `inv_redemption_within_rails`,
   `inv_ceiling_monotone`, `inv_activation_latches_once`). Register them in
   `specs/SPEC_MAP.md` (this closes the "no SPEC_MAP row" gap) and run
   `bash specs/scripts/run_quint_all.sh` then `run_apalache_all.sh`. Authoring recipe:
   `membrane-proof-and-analysis-toolkit`.
3. **War-game the transition on an anvil fork.** Drive `updateOnSwap` with adversarial
   swap flow that pushes `baselineTWAP` across 30%, then attack the newly-floating
   price (redemption front-running, oracle-capture attempts bounded by the 4%
   inter-source clamp and the 15% rate cap). **Pre-register numeric predictions
   BEFORE the run** (max redemption-price move per epoch under total oracle capture;
   whether any single actor can force activation cheaply). The aspirational
   five-layer harness for this is specced (not implemented) in
   `specs/SIMULATION_HARNESS_PROMPT.md` — label it aspirational.

### You have a result when…

A **model-checked Quint spec of the transition exists** (SPEC_MAP row + Apalache
pass, saved log) **AND** a fork simulation in which activation actually occurs and
the system holds its invariants under adversarial flow, **with the pre-registered
numeric predictions met (or the misses documented)**. Until both halves exist, the
float is an *implemented ambition*, not a *demonstrated result* — say exactly that.

---

## Frontier 2 — L8 self-hardening AI audit

**The claim.** An audit agent that *measures and hardens itself* against a corpus of
**real historical findings** (not syntactic mutants), gated on execution-scored
recall.

### Why current SOTA falls short

Public LLM-audit work is static benchmarks and one-shot eval harnesses. This repo's
L8 layer is different in three verified ways: (a) the corpus is **real findings**
re-injected as mutations, not operator flips; (b) **4 decorrelation framings** are
*designed* (A code-only, B method-equipped, C spec-first, R execution-scored
red-team); (c) framing R requires a Foundry PoC that **passes on the mutant AND
fails on the fixed code** — mechanically checkable, not vibes.

### This project's specific asset (verified 2026-07-08)

- Corpus: `audit/seed-corpus/` — `manifest.jsonl` (Cdp: 7 Critical + 3 Major),
  `README.md` (method), durable `seeds/*.recipe.md` anchored to stable code markers.
- Harness: `.claude/workflows/audit-recall.js`. **Reality check:** only **framings A
  and B are wired** — the `FRAMINGS` array (lines 90-104) has two entries; C and R
  are a code comment, *"added once the corpus stabilizes; see README §3."* (The
  `meta.phases` line still says "3 framings" — stale, ignore it.) The
  execution-scored red-team lives separately in `.claude/workflows/audit-redteam.js`.
- Gates (SCALING.md "definition of done"): **Critical recall = 100%, Major ≥ 90%,
  precision ≥ 0.7** on clean controls, plus a Brier calibration score.

### The blocker

Coverage is **~1 of 13 contracts.** `audit/seed-corpus/SCALING.md` lists 12 pending
findings files across **10 backlog rows** (the `M1-*-reaudit` row is a single `(×3)`
line = 3 files, so a `grep -c "⬜ pending"` returns 10, not 12) (Transmuter, LiqQueue, LiquidationEngine, LtvDisco,
RevenueDistributor, Auction, Oracle, TwalOracle, PointsSystem, M1-reaudit ×3) — all
`⬜ pending`. Several 2026-07 Criticals (C2, C6) live in contracts with **no seeds
yet**, so the loop currently cannot even measure recall where the real bugs were.

### First three concrete steps IN THIS REPO

1. **Extend the corpus past Cdp.** Follow `SCALING.md`'s per-finding recipe: confirm
   each Critical/Major is fixed in current source, find a stable anchor, write the
   re-injection mutation + property + exploit + rubric, append a `manifest.jsonl`
   line. Start with Transmuter and LiquidationEngine (where C6/C3 lived).
2. **Wire framings C and R into `audit-recall.js`.** Add the spec-first framing
   (writes expected properties before seeing code — surfaces spec-completeness gaps)
   and integrate the red-team pass; today they are documented but not executed by the
   recall script.
3. **Run the full gate across ≥5 contracts and publish per-framing recall.** Record
   which framing caught what; a missed Critical must produce a new `## Debug finds`
   pattern in `evm-defi-audit/SKILL.md` before the loop is considered closed
   (bug-to-hardening protocol; see `formal-verification` skill).

### You have a result when…

The gates (Critical 100% / Major ≥ 90% / precision ≥ 0.7) **hold across ≥ 5
contracts with published per-framing recall**, and every miss has become a durable
detector. The independence caveat (Claude auditing Claude — competence floor, not
safety proof) accompanies any external statement of the result.

---

## Frontier 3 — Autonomous frozen-core protocol

**The claim.** A CDP protocol whose core is **deployed once and frozen forever** — no
proxies, no kill switch, no migration — that still onboards new collateral and new
oracle routes **permissionlessly**, via stake-weighted voting, with every capital-loss
path enumerated in advance.

### Why current SOTA falls short

Production lending markets gate new-asset listing and oracle changes behind an admin
key or a DAO vote. The frontier is doing it with **no privileged party at all** while
still bounding capital loss.

### This project's specific asset (verified 2026-07-08)

- Frozen-core model spec'd in `specs/AUTONOMOUS_COLLATERAL.md §9` ("the core is
  deployed once and frozen forever … Bitcoin's L1" analogy, §9.1 guarantee / §9.2
  extension surface / §9.3 bug-fix path).
- Permissionless onboarding: `Collateral.maybeOnboard` (Disco-only, 90-day
  no-withdraw window), stake-weighted top-5 oracle-route voting
  (`LtvDisco`/`Oracle` via `IPhaseO.sol`).
- **Capital-loss surface is enumerated**: `specs/CAPITAL_LOSS_SURFACE.md` (Category A
  27 rows, B 10 rows, C operational) with a hard governing rule at line 129: *"append
  a row here BEFORE writing the corresponding execute handler."* This rule is
  change-control law, not a suggestion — do not route around it.

### The open sub-problems

| ID | Problem | Note |
|---|---|---|
| `OPEN_QUESTIONS.md #1` | New-collateral **starting LTV** without a Disco queue — candidates A–E, none formally chosen | Likely superseded by `AUTONOMOUS_COLLATERAL.md §1-§3` (Disco LTV + `temp_ltv` bootstrap + hard lock); **reconcile the two docs** |
| H6 / H8 | LiqQueue `liqPremium` interface + Transmuter post-wipeout share resurrection redesigns | Open/deferred per `audit/artifacts-2026-07/06-REMEDIATION.md`; not rushed |
| M6-class | Stale oracle-route vote after unstake | Real bug *inside* the autonomous model, not an objection to it |

### First three concrete steps IN THIS REPO

1. **Reconcile `OPEN_QUESTIONS.md #1` against `AUTONOMOUS_COLLATERAL.md §1-§3`** —
   resolve the starting-LTV question by moving it into the relevant `.qnt` module (the
   doc's own resolution instruction) or documenting why it stays open.
2. **Map every onboarding/voting action to a `CAPITAL_LOSS_SURFACE` row** and confirm
   each has its mitigation code (TL/GOV/CAP/WIN) and witnessing Quint invariant. Any
   action without a row is a change-control violation.
3. **Stand up an adversarial fork war-game** targeting the permissionless surface
   (malicious onboarding, stake-and-vote oracle capture, stale-vote exploitation),
   hunting for an **unpriced capital-loss path**. Tie it to
   `specs/SIMULATION_HARNESS_PROMPT.md` (label: aspirational, not implemented).

### You have a result when…

An adversarial war-game campaign on a fork finds **no unpriced capital-loss path**
across the permissionless onboarding + oracle-voting + frozen-core surface — every
loss the attacker can cause maps to an existing `CAPITAL_LOSS_SURFACE` row with its
mitigation active. Absence-of-finding is only a result if the search was adversarial
and its scope is written down.

---

## Frontier 4 — The novel DeFi mechanisms as the contribution

**The claim.** Three mechanisms are genuinely new and worth naming:

- **Bad-debt waterfall with revenue-stops + global largest-first recap** — a
  `reserve → disco → junior → senior` cascade (no MBRN debt-auction) that drains
  pending epoch revenue before capital at each tranche (revenue-stops), and refills
  the senior haircut **largest-first across all assets** from future revenue via a
  per-epoch claim ledger that excludes new entrants. Canonical:
  `specs/BAD_DEBT_WATERFALL.md`.
- **Tranche PSM** — Transmuter where the junior/senior **tranche capital IS the swap
  inventory** (only `seniorRefillEscrow` is reserved); composition is steered by
  deposit-gating, never by reserving stake (`03-KNOWN-BY-DESIGN.md` item 2).
- **LTV Disco** — depositor-funded discount/auction vault that also produces the
  dynamic per-asset LTV (`queryAverageLTV`) and hosts the oracle-route vote.

### What must be PROVEN before claiming (verified gaps, 2026-07-08)

| Requirement | Current state | Gap |
|---|---|---|
| Conservation invariants **model-checked** | `specs/quint/solidity_lift/bad_debt_waterfall.qnt` has `inv_bad_debt_conservation` (line 372), `inv_mbrn_sold_bounded_by_deposits` (401), `inv_total_hole_matches` (418) — real predicates | **BUT `inv_haircut_refill_monotone` (line 411) and `inv_recap_monotone` (line 427) are literally `= true` — stubs, not proven.** Do not cite monotonic-refill as verified. |
| Certora `Waterfall.spec` **actually run** | `certora/Waterfall.spec` + `certora/conf/Waterfall.conf` exist and are well-formed | **Zero execution evidence.** `certora/` contains only `.spec` + `.conf`; no run log, no results dir. `certoraRun` is not installed here. This is the **weakest-verified layer of the whole stack** — specs exist, execution does not. |
| Economic-attack analysis | Design docs + audit findings exist | No standalone attack-analysis writeup per mechanism |

### First three concrete steps IN THIS REPO

1. **Turn the stub invariants into real ones.** Replace `inv_haircut_refill_monotone`
   and `inv_recap_monotone` (`= true`) in `bad_debt_waterfall.qnt` with actual
   predicates over the model state, then `run_apalache_all.sh` and save the log.
2. **Actually run Certora `Waterfall.spec`** (needs the Certora CLI + API key, absent
   here) and **save the run log into the repo** — that log is the difference between
   "spec exists" and "verified." Do the same for the other 6 `.spec` files if you're
   claiming the L3 layer.
3. **Write one economic-attack memo per mechanism** (waterfall, tranche PSM, Disco):
   the assumed adversary, the value at stake, the bound that stops them, and the
   invariant/test that witnesses the bound.

### You have a result when…

**Each mechanism has: a spec + a machine-checked invariant (not a `= true` stub) + an
economic-attack analysis + (for any external claim) a reproducibility bundle** (exact
command, pinned version, saved log). Missing any of the four → the mechanism is
"implemented and plausibly sound," not "verified novel."

---

## Reproducibility standard (mandatory for any external claim)

A claim a stranger cannot re-run is not a claim. Every external statement ships with:

| Element | Requirement | Where the pins live |
|---|---|---|
| **Exact command** | The literal invocation, from repo root | e.g. `bash specs/scripts/run_apalache_all.sh` |
| **Pinned version** | The tool version that produced the result | Quint `0.32.0`; Lean `v4.13.0` (`specs/lean/lean-toolchain`) + Mathlib pinned by **git tag** `v4.13.0` in `specs/lean/lakefile.lean:18` (there is no committed `lake-manifest.json`, so no exact commit hash is pinned); Certora confs pin `solc8.28`, `solc_via_ir` |
| **Saved log** | A checked-in artifact of the passing run | The gap for Certora/Halmos today (see Frontier 4) |

Hard rules that back this up:

- **Sandbox-only mutation.** L8 mutations and L7 campaigns run on a `/tmp` sandbox
  copy (`scripts/mutation-sandbox.sh`), **never** editing `contracts/` in place.
- **Absence-of-finding is only a result if the search was adversarial and scoped.**
  "We found no capital-loss path" means nothing without the attacker model and the
  surface you covered written down.
- **Pre-register numeric predictions** before a simulation, not after. A war-game
  that confirms whatever it saw proves nothing.
- **Two status docs can disagree** — prefer the newer. Stack status lives in
  `.claude/skills/formal-verification/references/stack-status.md` (through 2026-06-23);
  `specs/LEAN_STATUS.md` / `TYPECHECK_STATUS.md` are older spec-layer snapshots.

Known caveats to state honestly when they apply: Lean is not runnable here without
`elan default stable`; Halmos is not in CI, and Certora runs only on push to `main`
(`.github/workflows/certora.yml`, `CERTORAKEY` from the `CERTORA_KEY` secret — so it
no-ops when the secret is unset) with **no run log committed in-repo** as of
2026-07-08; the L6 differential-replay `gen_traces.sh` referenced by stack-status
could not be located in `specs/scripts/`.

---

## Provenance and maintenance

Volatile facts above, each with a one-line re-verification command (run from
`/Users/EBmic/membrane-solidity`). Re-check before quoting any number externally.

| Claim group | Re-verify with |
|---|---|
| Activation path: 30% gate, transmuter-only guard, band asymmetry, "no fixed peg" | `grep -n "ACTIVATION_THRESHOLD\|REDEMPTION_RATE_CAP\|NO FIXED PEG\|_checkActivation" contracts/CreditPriceController.sol; grep -n "updateOnSwap\|NotTransmuter\|MIN_EXTERNAL_THRESHOLD\|getStateView" contracts/CapController.sol` |
| Transmuter → CapController wiring is best-effort | `grep -n "capController.updateOnSwap\|try capController" contracts/Transmuter.sol` |
| Float regime has NO Quint / SPEC_MAP coverage | `ls specs/quint/organs/ specs/quint/solidity_lift/ | grep -iE "cap_controller|credit_price|creditprice"; grep -in "creditprice\|capcontroller\|external ratio\|redemption\|float" specs/SPEC_MAP.md` (both should be empty of the float controllers — the tightened pattern deliberately excludes the unrelated `onboarding_borrow_cap.qnt`) |
| Float controllers have Solidity tests only | `ls test/ | grep -i "CapController\|CreditPrice"` |
| L8: only framings A+B wired | `grep -n "A-code-only\|B-method\|spec-first\|red-team\|FRAMINGS = \[" .claude/workflows/audit-recall.js` |
| L8 gates + 12-file backlog | `sed -n '60,70p' audit/seed-corpus/SCALING.md; grep -c "⬜ pending" audit/seed-corpus/SCALING.md` (returns **10 rows**, not 12 — the `M1-*-reaudit` row is one `(×3)` line = 3 files, so 10 backlog rows = 12 findings files) |
| Waterfall invariant stubs (`= true`) | `grep -n "inv_haircut_refill_monotone\|inv_recap_monotone\|inv_bad_debt_conservation" specs/quint/solidity_lift/bad_debt_waterfall.qnt` |
| Certora specs exist, no run log | `ls certora/*.spec certora/conf/; find certora -iname "*.log" -o -iname "*results*"` (find should return nothing) |
| Frozen-core + capital-loss row rule | `grep -n "frozen forever\|Frozen-core" specs/AUTONOMOUS_COLLATERAL.md; sed -n '129p' specs/CAPITAL_LOSS_SURFACE.md` |
| Sim harness is aspirational | `head -5 specs/SIMULATION_HARNESS_PROMPT.md` (design brief, no implementation) |
| Tool version pins | `quint --version; sed -n '1p' specs/lean/lean-toolchain 2>/dev/null; grep -rn "solc" certora/conf/*.conf` (7 conf files — no `\| head` needed; a literal `\|` here is not a shell pipe) |
