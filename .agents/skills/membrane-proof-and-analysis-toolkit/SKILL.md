---
name: membrane-proof-and-analysis-toolkit
description: >-
  How to AUTHOR a formal/analytical proof artifact for the membrane-solidity
  repo — a Quint invariant + action, a Lean arithmetic theorem, a Certora rule,
  a Halmos property with its Foundry-fuzz twin, an equivalent-mutant argument, a
  conservation-law ledger analysis, or an incentive-model sanity check. Load this
  when you are about to WRITE one of those (e.g. "add a Quint invariant", "prove
  this bound in Lean", "write a Certora rule for X", "is this surviving mutant
  equivalent?", "does value conserve across this flow?", "will a bot actually
  call this?"). Each recipe is a copy-pasteable runbook with a worked example
  from this repo's own history. NOT for learning the verification-stack STATUS or
  the "verified enough" bar (that is the formal-verification skill), and NOT for
  MEASURING coverage/mutation kill-rate numbers (that is
  membrane-diagnostics-and-tooling).
---

# Membrane proof & analysis toolkit

Imperative recipes for **authoring** proof artifacts. The rule of the house:
**prove it, don't just install it.** A mechanism you added "because it's safe"
or "for the bots" is not safe until you can point at a theorem, a model-checked
invariant, a written equivalent-mutant argument, or an incentive calculation
that says so.

Run every command from the repo root `/Users/EBmic/membrane-solidity` unless
noted. All facts below are dated **as of 2026-07-08** against a dirty working
tree (~244 files modified vs HEAD `04ba404`, the bad-debt waterfall rework in
flight). Prefer the stable anchors in each recipe (function names, doc §
numbers, invariant names) over raw line numbers.

## When NOT to use this skill

| You want… | Go to |
|---|---|
| The L0–L8 stack status / the "verified enough" merge bar / mutation *method* | **formal-verification** (repo-local) |
| To MEASURE — run coverage, run a mutation campaign, read kill-rate numbers | **membrane-diagnostics-and-tooling** |
| The *chronicle* of an investigation/revert (the story, not the recipe) | **membrane-failure-archaeology** |
| To keep `specs/verbose/0[0-4]-*.md` in sync after a contract edit | **sync-verbose-specs** (repo-local) |
| Port-parity / coverage-gap audit (did the Solidity drop something Rust had?) | **port-parity-audit** (global) |
| EVM security-audit method + the "Debug finds" log | **evm-defi-audit** (repo-local) |

This skill is strictly **how to write the artifact**. It never overrides the
change-control gates, the PR checklist (`specs/PR_CHECKLIST.md`), the
CAPITAL_LOSS_SURFACE row-before-handler rule, or the bug-to-hardening protocol
(owned by **formal-verification** / **membrane-change-control**).

## Toolchain reality (verify before you rely on it)

| Tool | On this machine as of 2026-07-08 | Runs in CI? |
|---|---|---|
| `quint` | ✅ installed, `v0.32.0` | `drift.yml` (parity + typecheck) |
| `lake` (Lean 4) | ✅ installed; toolchain `leanprover/lean4:v4.13.0` | `lean.yml` runs `lake build` in `specs/lean` |
| `forge` | ✅ installed (`~/.foundry/bin/forge`) | `foundry.yml` (`forge build --sizes`, `forge test`) |
| `apalache-mc` | ❌ NOT installed — `quint verify` will fail until you add it | no |
| `halmos` | ❌ NOT installed — symbolic path unavailable; the Foundry twin covers it | no (only the fuzz twin runs under `forge test`) |
| `certoraRun` | ❌ NOT installed; needs the Certora cloud + `CERTORA_KEY` | `certora.yml`, but **skips** if `CERTORA_KEY` secret is unset |

Re-verify this table with the one-liners in **Provenance and maintenance** before
quoting it.

---

## Recipe 1 — Author a Quint invariant + action

**When to reach for it.** You changed (or are designing) a state machine with a
safety property that must hold across *all* interleavings — governance windows,
auctions, routing sets, waterfall accounting. Fuzzing samples paths; Quint's
model checker searches them. Reach for Quint when "I can't think of a path that
breaks it" is not good enough.

**Cost.** `quint typecheck` ≈ seconds. `quint run` (randomized simulator) ≈
sub-second to a couple of minutes depending on `--max-samples`/`--max-steps`.
`quint verify` (symbolic, Apalache) ≈ minutes to unbounded — and needs Apalache
installed (see the table).

**Where the modules live.**

| Dir | What |
|---|---|
| `specs/quint/organs/` | one module per Rust contract (`cdp.qnt`, `auction.qnt`, …) |
| `specs/quint/solidity_lift/` | Solidity-port-specific behavior (quote governance, bad-debt waterfall, onboarding, rate induction) |
| `specs/quint/shared/`, `specs/quint/lib/` | oracle, TWAL, money/types/access-control primitives |
| `specs/quint/tests/` | scenario/regression harnesses |

**The five-step shape** (mirror an existing `solidity_lift` module — they are the
cleanest templates):

1. **State shape** — `var` declarations + `type` records. Keep it *minimal*:
   model only what the invariant reads. `bad_debt_waterfall.qnt` models absorption
   buckets and nothing else.
2. **One `action` per external function**, guarded by `all { <precondition>, …,
   <var>' = <next> }`. Encode **one precondition per require-branch** of the
   Solidity function so the model can only take transitions the contract allows.
   Cite the mirrored function in a header comment (e.g. quote-governance mirrors
   `LtvDisco.{_maybeOpenQuoteWindow,voteQuoteSwitch,resolveQuoteWindow,_adoptQuote}`).
3. **`val inv_*` predicates** — one named invariant per property, each with a `//
   §N` cite back to the spec doc it enforces. Combine them into a single
   `val safety: bool = inv_a and inv_b and …`.
4. **A randomized stepper** — `pure val` domains (`ASSETS`, `VOTERS`, `WEIGHTS`),
   a `stepX` per action wrapping `nondet … oneOf()`, and `action step = any {
   stepPrice, stepStake, … }`. This is what `quint run` drives.
5. **Run it:**
   ```bash
   quint typecheck specs/quint/solidity_lift/onboarding_quote_governance.qnt
   quint run       specs/quint/solidity_lift/onboarding_quote_governance.qnt \
       --invariant=safety --max-steps=20 --max-samples=20000
   # symbolic (needs apalache-mc on PATH):
   quint verify    specs/quint/solidity_lift/onboarding_quote_governance.qnt \
       --invariant=safety
   ```
   `quint run` prints `[ok] No violation found` on success and dumps a
   counterexample trace + a `--seed=… --backend=rust` reproduce line on failure.

**Worked example — the bug model-checking caught (`inv_pending_quote_not_active`).**
Module `specs/quint/solidity_lift/onboarding_quote_governance.qnt` encodes §14
quote-asset-switch governance. The invariant (its own `§14.2`):

```
val inv_pending_quote_not_active: bool =
  active_quotes.keys().forall(a =>
    get_active(active_quotes, a).subseteq(get_allowed(allowed_quotes, a)))
```

Model-checking **failed** this: `resolveQuoteWindow` changed the allowed-quote set
without re-filtering the active set, so a SWITCH left routes priced in the
now-disallowed *old* quote active until the next vote. The fix re-runs
`_recomputeActiveSet` on adoption — see the `FORMAL-MODEL FIX` marker in
`resolveQuoteWindow` and the story in `specs/ORACLE_ROUTE_HEALTH.md` §14 (the
"caught a real bug" paragraph). The model now encodes the fix in the `Resolve`
action: `active_quotes' = … .intersect(newAllowed)`.

**You are done when:** `quint typecheck` exits 0, `quint run --invariant=safety`
prints `[ok] No violation found` at your target sample budget, every `inv_*`
carries a `// §N` cite to the doc it enforces, and each `action` precondition
maps to a real require-branch of the mirrored Solidity function. If you can, also
land a *deliberately broken* variant once to confirm the invariant actually bites
(the quote-governance invariant did).

---

## Recipe 2 — Author a Lean arithmetic theorem

**When to reach for it.** A math primitive has a bound that must hold for **all**
inputs, not just fuzzed ones — a fee cap, a rate clamp, a `mulRatio`
monotonicity, a waterfall split. Lean gives a machine-checked `∀`. Use it for the
arithmetic core in `contracts/lib/` (Math, CdpFixedRate, CdpInternal).

**Cost.** First `lake build` downloads the Mathlib cache (several minutes);
incremental builds are seconds. Writing a new Nat-level proof: hours if you are
not fluent in Lean/Mathlib tactics.

**Where.** `specs/lean/MembraneSpec/Arithmetic/*.lean` (theorems) and
`specs/lean/MembraneSpec/Bridge/RustEncoding.lean` (the `Decimal`/`DECIMAL_FRACTIONAL`
Rust-encoding bridge every arithmetic proof imports). As of 2026-07-08 there are
7 arithmetic theorem files (plus the `RustEncoding.lean` bridge, which is not a
theorem); `specs/LEAN_STATUS.md` reports all passing — its header "ALL 7 PASS" is
the correct theorem count, and the table's **first** row (`RustEncoding.lean`) is
the bridge, not a theorem (the 8th row is `VTRate.lean`, a real theorem).

**The pattern.**

1. **State the bound as a `theorem`** over `Nat` (work at the raw-integer level;
   `Decimal` is a `⟨raw : Nat⟩` wrapper via the Bridge module). Put the Rust
   source and doc cite in the file header — every file does, e.g. LiqFeeCap.lean
   cites `contracts/liquidation-engine/src/reply.rs:362-388`.
2. **Factor Nat-level lemmas first** as `private theorem`s (division-multiply
   bounds like `Nat.div_mul_le_self`, `Nat.mul_div_cancel`, `Nat.div_le_div_right`,
   `min_le_right`), then assemble the main theorem from them. Case-split the
   `min`/`if` with `by_cases`.
3. **Build:**
   ```bash
   cd specs/lean
   lake exe cache get   # fetch Mathlib build cache
   lake build
   ```
   (On this machine `lake`/`elan` are installed via homebrew at `/opt/homebrew/bin`
   and are already on PATH — no prefix needed. CI instead uses a `$HOME/.elan/bin`
   prefix after an `elan-init` install (`.github/workflows/lean.yml:34`); that dir
   does NOT exist here, so don't copy the CI PATH prefix into a local run.)
   Expect `Build completed successfully.` (benign unused-variable lints are OK).
   CI does exactly this via `.github/workflows/lean.yml` (`working-directory:
   specs/lean`, `lake build`).

**Worked example — `LiqFeeCap.liq_fee_cap_safe`.** In
`specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean`, theorem `liq_fee_cap_safe`
proves: for `repayValue > 0`, with `capped = min(onePct, collRatio)` and
`collRatio = (collateralValue · D)/repayValue`,
`capped.mulUint repayValue ≤ collateralValue`. **What it guarantees:** after the
liquidation fee cap fires, the caller fee valued in collateral can never exceed
the collateral itself — the liquidator can always be paid in full from the
position. The proof factors two private lemmas (`collRatio_mul_repay_le`,
`onePct_capped_mul_repay_le`) and `by_cases` on the `min` arm. Certora's
`LiqFeeCap.spec` mirrors this same theorem on the Solidity side (Recipe 3).

**Maintenance reality — pin discipline (this is not optional).** A Mathlib bump
once broke **4 of the 7** original proofs (closers like `omega`/`linarith` stopped
discharging). They were repaired by replacing those closers with explicit
`Nat.le_trans` chains — logged in `specs/LEAN_STATUS.md` §"Mathlib drift fixes
applied". The lakefile therefore pins Mathlib hard:
`specs/lean/lakefile.lean:17-18` → `require mathlib … @ "v4.13.0"`. **Do not
`lake update mathlib` casually.** If you must bump, follow the recorded procedure
(the lakefile header spells it out) and re-run every proof; a green build on a
different Mathlib proves nothing about the pinned one.

> Discrepancy to flag, not route around (as of 2026-07-08): `LEAN_STATUS.md`'s
> "Reproducing" block says `cd /Users/EBmic/membrane-core/specs/lean` (the sibling
> Rust repo), but CI and the live proofs are in **this** repo's `specs/lean`. Its
> line-level fix notes (e.g. "LiqFeeCap:46 → `exact h3 ▸ h2`") also do not match
> the current working-tree file, which still uses `linarith` at those lines. The
> working tree is the ground truth; the doc's cross-repo notes are stale. Fixing
> `LEAN_STATUS.md` is a docs task for **membrane-docs-and-writing** — do not
> silently "correct" the proofs to match a stale note.

**You are done when:** `lake build` in `specs/lean` prints `Build completed
successfully.`, the theorem states a bound you can read in one line, the file
header cites the Rust source + doc, and there is no `sorry` anywhere in the file
(grep it).

---

## Recipe 3 — Author a Certora rule

**When to reach for it.** You want the **Solidity implementation itself**
(not a Lean model of it) symbolically proven against a property — ideally the
Solidity twin of a Lean theorem you already hold, so you have belt-and-suspenders
across the model↔code gap.

**Cost.** Needs the Certora **cloud** prover + a `CERTORA_KEY`. `certoraRun` is
**not installed on this machine as of 2026-07-08**, so you author and review
locally but cannot execute here. A cloud run is minutes.

**Where.** `certora/*.spec` (rules), `certora/conf/*.conf` (one per spec),
`certora/harnesses/MathHarness.sol` (thin external wrappers around
`MembraneMath`/`CdpFixedRate` so the prover sees `envfree` pure functions).

**The pattern — mirror a Lean theorem.**

1. **Header comment names the Lean theorem it lifts** and the Solidity function it
   targets. `certora/LiqFeeCap.spec` opens with `Lifts:
   specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean … theorem liq_fee_cap_safe`
   and targets `contracts/lib/Math.sol :: MembraneMath.liqFeeCap`.
2. **`methods { … envfree }`** declares the harness functions the rule calls
   (`liqFeeCap`, `mulRatio`, `DECIMAL_FRACTIONAL`). Add a wrapper to
   `MathHarness.sol` if the function you need isn't already exposed (it follows a
   flat `function foo(...) external pure returns(...) { return MembraneMath.foo(...); }`
   pattern).
3. **Write the `rule`**: `require` the domain preconditions (mirror the Lean
   hypotheses, e.g. `require repay > 0;`), `require` input bounds only to protect
   *harness* arithmetic from overflow (note in a comment that the library uses
   512-bit math so the bound is not a correctness assumption), call the harness,
   then `assert` the bound. Rebuild the RHS with the harness's own `mulRatio` so
   the SMT solver never has to reason about mulDiv internals — see the note in
   `LiqFeeCap.spec`. Add companion rules for the flag/edge behavior
   (`liq_fee_cap_non_expansive`, `liq_fee_cap_clipped_iff`,
   `liq_fee_cap_zero_repay_passthrough` are the template).
4. **The conf** pins `solc`, `solc_via_ir`, `solc_optimize`, and
   `rule_sanity: advanced` (matches `LiqFeeCap.conf`). CI (`certora.yml`) discovers
   every `certora/**.spec` and runs `certoraRun <spec> --rule_sanity advanced`.

**Honesty note — a rule without a run log proves nothing yet.** As of 2026-07-08
`certora/` contains only `.spec` + `.conf` + harnesses — **no run artifacts, no
`emv-*` output, no verification report** is checked in, and `certoraRun` isn't
installed here. So the Certora layer is *authored but not evidenced in-repo*. Do
not cite a Certora rule as "proven" until you have a cloud run log to point at.
Treat these specs as candidate proofs (the Lean theorem in Recipe 2 is the one
with actual local build evidence).

**You are done when:** the spec header names the Lean theorem it mirrors and the
Solidity function it targets, every `methods` entry has a matching harness
wrapper, the `require`s split cleanly into "domain precondition" vs "harness
overflow guard" (commented), and a conf exists. Mark it **candidate / unrun**
until a cloud log exists.

---

## Recipe 4 — Author a Halmos property + its Foundry-fuzz twin

**When to reach for it.** You want symbolic coverage of a Solidity function's
*property* (all inputs), but you also need CI to keep exercising it even though
`halmos` isn't installed. The answer is the **twin pattern**: one test file, `check_`
prefix, runs symbolically under Halmos *and* as a fuzz test under `forge`.

**Cost.** `halmos` is **not installed as of 2026-07-08** — symbolic runs are
unavailable on this machine and not in CI. The Foundry fuzz mirror runs in seconds
under `forge test` (and is what `foundry.yml` actually executes).

**Where.** `halmos/CdpFixedRate.t.sol`, contract `CdpFixedRateSymbolic` — the
canonical template. A behavioral twin lives at `test/Stream3/CdpFixedRate.t.sol`.

**The pattern.**

1. **Name every property test `check_*`** — Halmos discovers `check_`; Foundry
   also runs `check_` tests (as fuzz when they take args, as plain tests when they
   don't). `CdpFixedRateSymbolic` has 6 of them
   (`check_recalculateFixedRate_clampMonotone`, `check_applyDeltaToCaps_inverse`,
   `check_capPredicate_correctness`, `check_segmentSplit_sumsConserved`,
   `check_rolloverBit_packing`, `check_emptyFixedRate_isVariable`).
2. **Restrict the domain with `vm.assume`/`bound`** to the valid input space
   (e.g. `vm.assume(durationMonths == 1 || == 3 || == 6)`), then `assert*` the
   property. Keep each property one-line-statable in a header comment.
3. **Run it both ways** (the file's own header documents these):
   ```bash
   # symbolic (needs halmos on PATH — not installed here):
   halmos --match-contract CdpFixedRate
   # fuzz mirror (always available; this is the CI path):
   forge test --match-path 'halmos/CdpFixedRate.t.sol' --fuzz-runs 1000
   ```
   `foundry.yml` runs plain `forge test`, so the twin's fuzz form keeps coverage
   green with zero Halmos dependency.

**Worked example — `check_segmentSplit_sumsConserved`.** For any split whose
fractions sum to `1e18`, the four output segment amounts must sum to exactly
`totalDelta`. Under Halmos this is a symbolic `∀`; under `forge` it's 1000 fuzz
samples. Same source, two engines — that is the whole point of the twin: you get
the symbolic guarantee where the tool is available without letting CI coverage
depend on it.

**You are done when:** every property is a `check_` function with a one-line
property comment, `forge test --match-path 'halmos/CdpFixedRate.t.sol'` passes,
and (if you have Halmos) `halmos --match-contract <X>` also passes. If you add a
symbolic property, add or point at its behavioral twin under `test/` so the
mirror survives even when nobody runs Halmos.

---

## Recipe 5 — The equivalent-mutant mathematical argument

**When to reach for it.** A mutation campaign left a **survivor** (a mutated
contract that no test kills) and you suspect it's *equivalent* — the mutation
cannot change any observable output. An equivalent mutant is a real category, but
it is a **claim you must prove in writing**, never a shrug. (This recipe is about
writing the *argument*; to run a campaign and read kill rates, use
**membrane-diagnostics-and-tooling**; for the mutation *method*, use
**formal-verification**'s `references/mutation-method.md`.)

**Cost.** Minutes-to-an-hour of reasoning per survivor cluster. The payoff is you
stop chasing kill-tests for mutants that are unkillable by construction.

**The discipline.** For each survivor, write a short argument that answers: *what
does this operator change, and why can that change never propagate to an
observable output (return value, event, storage, revert)?* Land the argument in
two places: (a) the campaign `REPORT.md` under an "Equivalent / unreachable
mutants" section, and (b) as NatSpec on the affected function, so a future reader
doesn't re-open the "why didn't a test catch this" investigation.

**Worked example — CdtOracle ±4% inter-source clamp (12 equivalent mutants).**
`mutation_campaign/CdtOracle/REPORT.md` documents the largest survivor cluster:
the `getPrice` clamp (the `±4%`-of-source-median dispersion cap). The argument,
now also in `contracts/CdtOracle.sol` NatSpec:

> Clamping is order-preserving, and every reading is mapped into a window
> `[median·0.96, median·1.04]` that **contains** the median, so the middle element
> never moves. Therefore `median(clamped) == median(raw)` for **all** inputs — the
> clamp cannot change the price. The **median itself** is the manipulation
> resistance; the clamp's only live effect is shaping `getClampedReadings()` for
> off-chain raw-vs-clamped monitoring.

Because the clamp is provably output-inert on the price, the 12 mutation operators
on those lines are **equivalent mutants** — counted as killed, with the argument
recorded (design decision 2026-06-23, "keep as monitoring-only"). Contrast with
the *real* survivors in the same report (e.g. the insertion-sort `arr[j-1]` →
`arr[j*1]` no-op that survived only because prior tests fed pre-sorted inputs):
those got kill-tests, not an equivalence argument. The skill is telling the two
apart honestly.

**Two other equivalence shapes the CdtOracle report legitimately used** (reach for
these carefully — over-use is how a real bug hides): **boundary-inert** (mutating a
strict-vs-non-strict comparison at a value the domain never hits) and
**unreachable** (mutating a guard downstream of an earlier early-return that makes
the branch dead, e.g. the `_median` `n == 0` guard behind the `m == 0` early
returns).

**You are done when:** each surviving mutant is *either* killed by a new test *or*
carries a written argument (in `REPORT.md` **and** in code NatSpec) that shows the
mutation is output-inert / boundary-inert / unreachable — with the specific
mechanism named, not "seems fine". A survivor with no kill-test and no written
argument is an **open gap**, not an equivalent mutant.

---

## Recipe 6 — Conservation-law analysis for value flows

**When to reach for it.** Value moves through a multi-step flow with several sinks
(a liquidation cascade, the bad-debt waterfall, a fee split) and you need to prove
**nothing is created or destroyed** — every token in is accounted for in exactly
one bucket out. This is the strongest single check on a value-routing change.

**Cost.** The reasoning is an afternoon; encoding it as a Quint invariant reuses
Recipe 1's machinery (minutes to run once the model exists).

**The method — enumerate, equate, witness.**

1. **Enumerate every source and every sink.** For the bad-debt waterfall the
   sinks are: reserve drain, disco revenue drain, disco CDT fulfilled, junior
   revenue drain, junior slashed, senior revenue drain, senior slashed, senior
   haircut claim. Miss one and the ledger silently leaks.
2. **Write the ledger equation** — `initial == Σ(sinks)` — and state it for **both**
   the terminal and the mid-flight case (mid-auction, the not-yet-realized portion
   lives in a reservation bucket that rebalances at termination).
3. **Find the invariant witness** and encode it. In
   `specs/quint/solidity_lift/bad_debt_waterfall.qnt`, `inv_bad_debt_conservation`
   is exactly this equation:
   ```
   if (not(s.auction_active))
     s.initial_amount ==
       s.reserve_drained + s.disco_rev_drained + s.disco_cdt_fulfilled +
       s.junior_rev_drained + s.junior_slashed +
       s.senior_rev_drained + s.senior_slashed + s.senior_haircut_claim
   else
     s.initial_amount == …disco_reserved… (auction-still-running form)
   ```
   Companion invariants pin the hard cap (`inv_mbrn_sold_bounded_by_deposits`:
   `mbrn_used ≤ mbrn_allocated ≤ snapshot`) and non-negativity of the outstanding
   hole (`inv_total_hole_matches`).
4. **Cross-check against the canonical doc.** `specs/BAD_DEBT_WATERFALL.md` §"Conservation
   invariant" states the 1:1 burn law ("every CDT drained burns 1:1 against
   `CDP.pending_bad_debt`", "amount slashed burns 1:1 against `pending_bad_debt`")
   and names the Quint invariants (`inv_bad_debt_conservation`,
   `inv_disco_auction_eventually_fills_or_carries`, …) as the runtime-invariant
   model. The doc equation and the Quint equation must agree; if they diverge, the
   doc is the design intent and the amendment discipline in `specs/SPEC_MAP.md`
   applies (spec wins over stale Rust — see **Provenance**).

**Caveat before you `quint run` it (as of 2026-07-11):** `bad_debt_waterfall.qnt`
currently has 10 named actions (`SeedReserve`, `TriggerCascade`, `AuctionFill`, …)
but **no `action step = any {…}` stepper** (and no `nondet`/`run`). `quint run`
defaults to the action named `step`, so the bare command
`quint run specs/quint/solidity_lift/bad_debt_waterfall.qnt --invariant=safety`
**errors `[QNT404] Name 'step' not found`** — it is NOT clean out of the box.
Before randomized `quint run` can drive it you must first add a `step` stepper
(Recipe 1 step 4) wrapping those actions. You CAN still check the module today via
`quint typecheck` (passes) or Apalache `quint verify` (also needs a step). Contrast
`onboarding_quote_governance.qnt`, which has `action step = any {…}` at :284 and
runs clean.

**You are done when:** you can name every sink, the `initial == Σ(sinks)` equation
is written for both mid-flight and terminal states, it is encoded as a `quint`
invariant that **either** `quint typecheck`s **or** (once you add a `step` stepper)
`quint run`s clean, and it matches the 1:1-burn conservation statement in
`specs/BAD_DEBT_WATERFALL.md`. A conservation claim with an unlisted sink is not a
proof — it is a leak you haven't found yet.

---

## Recipe 7 — The incentive-model sanity check

**When to reach for it.** *Before* you add a mechanism whose safety depends on
**someone choosing to call it** — a permissionless keeper hook, a "bot-runnable"
liquidation path, an arbitrage incentive. Code proves what happens *if* called;
this recipe proves someone is actually *paid enough to call it*. Skipping it is
how you ship dead mechanisms.

**Cost.** Fifteen minutes of payoff arithmetic — reliably cheaper than building,
merging, and reverting the mechanism.

**The method.** For the actor you are relying on, compute the payoff of taking the
action vs. not:

1. **Name the caller and their objective.** Bots chase profit: their objective is
   `caller_fee − gas`, and they will not call at a loss.
2. **Compute the actual payoff on the target state**, not the happy path. What is
   the *residual value* of the position/asset the caller acts on? If it's zero,
   the caller fee is (a fraction of) zero.
3. **Compare against the do-nothing / simpler alternative.** If the payoff doesn't
   beat "don't call" (or a permissioned `conclude`/crank the protocol already
   runs), the mechanism adds state and code for **zero real incentive gain** —
   delete it or change the incentive, don't ship it.

**Worked example — the USDC auction-flag that was added then reverted the same
session (chronicled as FA-06 in membrane-failure-archaeology).** A
`hasGoneThroughUSDCAuction` per-position flag + `markUsdcAuctionEnded` + a new
`liquidate()` step were built to make bad-debt routing of frozen (blacklisted)
USDC "bot-runnable" — then fully reverted ~25 minutes later. **Root cause: the
mechanism was built without first running this check.** A frozen USDC position has
**no residual value**, so a bot's `caller_fee` on it is zero — a bot won't call
`liquidate` on it any more than it would call the permissioned `conclude`. The
extra flag + reset + branch bought a 2-call flow and new state for no incentive
gain. The revert restored the simpler direct `conclude → routeFrozenToBadDebt`.
**Settled: do not re-propose a bot-incentive flag for frozen-USDC routing unless
you first change the incentive model so a value-less position actually pays a
caller.** For the full arc and the "do not re-fight" ruling, read FA-06 in
**membrane-failure-archaeology** — do not rebuild what was measured and thrown
away.

**You are done when:** for every "someone will call this" assumption in your
change, you have written the caller's payoff on the *actual* target state and
shown it beats their do-nothing alternative. If it doesn't, the finding is
"mechanism has no incentive" — and the correct output is to not add it (or to fix
the incentive first), exactly as FA-06 concluded.

---

## Provenance and maintenance

Dated facts above are **as of 2026-07-08** against a dirty working tree. The
canonical Rust source of truth is the sibling repo `../membrane-core` on branch
`new-age-cdp`; **where `specs/SPEC_MAP.md` amendments or `specs/quint` modules
deliberately diverge from the Rust, the SPEC wins** (the Quint work amended some
behavior on purpose). Known open issue — flag it, do not route around it:
`.github/workflows/drift.yml` checks out `membrane-core` with **no `ref:`**
(`.github/workflows/drift.yml`, the "Checkout (Core)" step), so it compares
against that repo's default branch (`main`, ~11 months stale), not `new-age-cdp`.
This is a change-control matter for **membrane-change-control** / the drift gate.

Re-verify each volatile claim group with the matching command (all read-only):

| Claim group | Re-verify command (from repo root) |
|---|---|
| Toolchain availability table | `which quint halmos apalache-mc certoraRun; quint --version; forge --version` |
| Quint module runs clean | `quint typecheck specs/quint/solidity_lift/onboarding_quote_governance.qnt && quint run specs/quint/solidity_lift/onboarding_quote_governance.qnt --invariant=safety --max-steps=15 --max-samples=200` |
| Quint module inventory | `ls specs/quint/organs specs/quint/solidity_lift specs/quint/tests` |
| Lean proofs build / count / no `sorry` | `cd specs/lean && lake build; grep -rn sorry MembraneSpec` |
| Lean/Mathlib pin | `grep -n 'mathlib' specs/lean/lakefile.lean; cat specs/lean/lean-toolchain` |
| Lean status vs. reality | `cat specs/LEAN_STATUS.md` (watch the cross-repo `Reproducing` path + stale line-fix notes) |
| Certora authored-but-unrun | `ls certora certora/conf certora/harnesses; find certora -name 'emv-*' -o -name '*.log'` (expect none) |
| Halmos twin + fuzz mirror | `grep -c 'function check_' halmos/CdpFixedRate.t.sol; ls test/Stream3/CdpFixedRate.t.sol` |
| Equivalent-mutant argument | `sed -n '1,70p' mutation_campaign/CdtOracle/REPORT.md; grep -n 'median(clamped)' contracts/CdtOracle.sol` |
| Bad-debt conservation invariant | `grep -n 'inv_bad_debt_conservation' specs/quint/solidity_lift/bad_debt_waterfall.qnt; grep -n 'Conservation invariant' specs/BAD_DEBT_WATERFALL.md` |
| CI wiring (what actually runs) | `ls .github/workflows; grep -n 'lake build\|forge test\|certoraRun\|quint' .github/workflows/*.yml` — copy from the RAW markdown (the `\|` is BRE alternation; a GFM-rendered table strips the backslash and the bare `|` then matches nothing) |
