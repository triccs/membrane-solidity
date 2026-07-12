---
name: membrane-research-methodology
description: >-
  The evidence bar for turning a hunch into an accepted result in membrane-solidity.
  Load this when you are about to CLAIM something is true, fixed, safe, or done — a
  bug is real, a mechanism explains a failure, a mitigation works, a design is
  feasible, a number is met. Concrete triggers: "I think the bug is X", "this
  proves the fix", "the PoC confirms it", "coverage looks good", "let's mark this
  known-by-design", "should we build this?", "is this idea worth it?", writing a
  design memo, adjudicating a Critical finding, deciding whether to keep or kill an
  idea, or reviewing another agent's "confirmed" claim. Enforces: one mechanism must
  explain ALL observations (including negatives); state the pass/fail number BEFORE
  running; a PoC must pass-on-broken AND fail-on-fixed; default-to-refuted for
  Criticals; retirement is a first-class result (write the memo). Use for the
  DISCIPLINE of evidence, not for choosing what to work on or how to debug.
---

# Membrane Research Methodology

The rules that decide whether a claim is a *result* or a *narrative* in this repo.
A hunch is free. An accepted result costs: a mechanism that explains every
observation, a number stated before the run, and an adversary who tried to refute
it and failed. This skill is the standard those must clear.

## When NOT to use this skill

- **Choosing WHICH problem to attack / where this project can advance SOTA** → `membrane-research-frontier`.
- **Day-to-day "why is this test red" debugging** → `membrane-debugging-playbook`.
- **Recording a dead end you already killed** (the chronicle itself) → `membrane-failure-archaeology`. This skill tells you *when* an idea is dead; that skill is *where the corpse is filed*.
- **The mechanics of a specific tool** (mutation, coverage, invariants) → `membrane-diagnostics-and-tooling`. This skill sets the bar; that one runs the meters.
- **How a change is classified/gated/merged** → `membrane-change-control`. This skill produces the evidence; that one is the gate the evidence must pass.
- **The evidence STANDARD / test topology / canonical confidence-tier table** → `membrane-validation-and-qa` (what output has to prove, per code tier). This skill governs the epistemic discipline of *earning* a claim; that one owns the tier vocabulary.

Use THIS skill for the epistemics: is the claim earned yet?

---

## 1. The evidence bar: one mechanism explains ALL observations, including the negatives

A finding is not "the code looks wrong." A finding is a **single mechanism that
accounts for every observation you have — the ones that fire and the ones that
don't.** A green test that *should* be red is data. An explanation that ignores it
is incomplete.

**The canonical worked example — the disco double-transfer (evm-defi-audit
`## Debug finds` #27; git `edccc10`, 2026-06-20):**

Two observations that look contradictory:
1. `RevenueDistributor` unit tests were **green**.
2. The same code path would have **reverted in production**.

A weak claim explains only one ("tests pass, so it's fine" / "it reverts, so
tests must be broken"). The accepted claim is one mechanism that explains **both**:

> `RevenueDistributor.distribute()` did `cdt.safeTransfer(disco, x)` **and then**
> called `disco.addExcessYield(x)`. But `LtvDisco.addExcessYield` **pulls** via
> `cdt.safeTransferFrom(msg.sender, address(this), amount)` (verify:
> `LtvDisco.sol` fn `addExcessYield`; anchor `safeTransferFrom` inside it). So value
> moves **twice**, and since the distributor never `approve`d, the pull **reverts
> in production**. The unit test was green **only because `MockDisco.addExcessYield`
> recorded `totalReceived += amount` and never pulled** — a mock tautology. One
> mechanism, both observations: the double-move explains the would-be revert; the
> non-pulling mock explains the green tests.

The fix (`_creditDisco`, verify: `RevenueDistributor.sol` fn `_creditDisco` — uses
`forceApprove`-then-pull, mirroring the correct sibling Transmuter path) is only
trustworthy *because the mechanism predicted the mock was lying.* If your
explanation cannot say why the negative evidence (the green test) looked the way
it did, you have half a finding — keep digging.

**Checklist — is the mechanism complete?**

- [ ] It names the exact state mutation and the exact missing/duplicated/mis-bounded transfer (`file` + stable fn/anchor, not a raw line).
- [ ] It explains every green result that *should* have been red (usually: a mock or fixture that doesn't mirror production semantics).
- [ ] It explains every red result that *should* have been green (usually: an over-eager assertion or a fixture that over-constrains).
- [ ] It predicts a *new* observation you haven't made yet — then you make it and check.

---

## 2. Adversarial refutation: a "confirmation" that can't fail is worthless

The most trustworthy signal in this repo is **not** "my PoC passed." It is: **my
PoC passes on the broken code AND fails on the fixed code.** A test that passes on
both is a tautology — it doesn't depend on the bug and confirms nothing.

This is mechanized in `.claude/workflows/audit-redteam.js` (framing R of the L8
loop). For each Critical seed it sandboxes, re-injects the bug, writes a Foundry
PoC extending the real `CdpTest` harness, and:

| Signal | Meaning | Verify |
|---|---|---|
| `runs_on_mutant` | PoC passes (loss demonstrated) against the **broken** code | `audit-redteam.js` schema `runs_on_mutant` |
| `blocked_on_fixed` | Same PoC **fails/reverts** against the fixed code — proves it targets the bug, not a tautology | `audit-redteam.js` schema `blocked_on_fixed` |
| `confirmed` | `runs_on_mutant && blocked_on_fixed` — **the only metric that matters** | `audit-redteam.js` schema `confirmed` |
| `suspect_tautologies` | passes on mutant **and** on fixed → flagged, not counted as a confirmation | `audit-redteam.js` `passOnlyMutant` filter |

> `confirmed = passes-on-mutant AND fails-on-fixed` (verbatim, `audit-redteam.js`).

**Apply this by hand to every load-bearing claim, not just Critical seeds:**

1. Write the check that should catch the bug.
2. Run it against the **broken** state (or a re-injected mutant in a sandbox copy — see §mutation safety below). It must **fail loudly**.
3. Run it against the **fixed** state. It must **pass**.
4. If step 2 didn't fail, your check is a tautology. It confirms nothing. Discard it and start over.

**Default-to-refuted for Criticals.** For any Critical-severity claim, the burden
is on the claim. The 2026-07 audit process encodes this as a two-role split:
cheap agents *propose* findings; then **"Re-verify every Critical + top High
against source directly before recording"** (verify:
`audit/artifacts-2026-07/04-REVIEW-CHECKLIST.md`, step 4) — the one expensive-model
step, whose job is to *refute*. Assign the refutation to an independent skeptic
(a separate agent, or yourself in a deliberately hostile pass) whose success
condition is "I broke the claim," not "I agree." If nobody tried to refute it, a
Critical is unproven regardless of how obvious it looks.

**Confidence tiers — say which one you're at, never blur them** (verify:
`audit/artifacts-2026-07/05-VERIFICATION-STATUS.md:3-6`):

| Tier | Definition | Trust |
|---|---|---|
| **✔verified** | The synthesizer re-read the cited source directly and confirmed the mechanism | Highest — required for Criticals |
| **CONFIRMED** | An agent confirmed by direct code reading; not re-opened by the synthesizer | Spot re-read (1–3 lines) before ticketing |
| **PLAUSIBLE** | Mechanism confirmed, but exploitability depends on an external precondition (deploy config, prior event) | Model the precondition before rating |

The **canonical home** for this tier vocabulary (full definitions + the "never launder
a tier" rule) is `membrane-validation-and-qa` §1; this table is the working summary for
the epistemic-discipline angle. If they ever diverge, validation-and-qa §1 wins.

---

## 3. Hypothesis-predicts-numbers — BEFORE the run

**A claim without a pre-stated number is a narrative, not a result.** State the
threshold that would count as pass or fail *before* you look at the output.
Post-hoc thresholds ("90% seems fine") are how you launder a miss into a success.

The repo already fixes its numbers up front. Adopt the same discipline for any new
campaign:

| Gate | Pre-stated number | Verify |
|---|---|---|
| L8 audit-recall — Critical | recall = **100%** (a missed Critical blocks the loop from closing) | `audit/seed-corpus/README.md` ("Critical recall = 100%") |
| L8 audit-recall — Major | recall **≥ 90%** | `audit/seed-corpus/README.md` |
| L8 precision | **≥ 0.7** on clean controls | `audit/seed-corpus/README.md` |
| L8 calibration | Brier score of stated confidence vs. ground truth (each finding emits `confidence` 0–1) | `audit/seed-corpus/README.md` |
| Coverage (CI, blocking) | line **≥ 95%**, branch **≥ 90%** | `.github/workflows/foundry.yml` (`MIN_LINE: "95"`, `MIN_BRANCH: "90"`) |
| Mutation kill (lib tier) | **≥ 90%** on AOR+ROR+LOR+UOR | `.claude/skills/formal-verification/SKILL.md` (bug-to-hardening "verified enough" gates) |

**How to run a campaign as a result, not a story:**

1. **Predict the kill classes before triage.** Before running mutation/recall, write down which mutants you expect to survive and *why* (e.g. "I expect `missing-asset-transfer` omissions to survive; blind auditors catch *added* bad inputs, not *removed* transfers"). This exact prediction was borne out — the 2026-06-09 campaign **caught `CDP-C-3`** (caller-supplied prices, an *addition*) but **missed every `missing-asset-transfer` mutant** (`CDP-C-1/C-2/C-5/C-6`, `CDP-M-5/M-7`) (verify: evm-defi-audit `## Debug finds` #22). Because the miss class was *predicted*, it became a specific fix (push omission-detection into the scan prompt), not a shrug.
2. **State the gate.** Write the number. Commit to it in the PR description or campaign REPORT.
3. **Run.** Record raw output.
4. **Compare to the pre-stated number.** Under → the loop is *not closed*; the miss must become a new detector/pattern before you may claim the gate holds. This is not negotiable for Criticals.

Never let the number that was met retroactively become the number you were aiming
for.

---

## 4. The idea lifecycle — from flag to adoption or documented retirement

Every idea in this repo travels the same pipeline. Knowing which stage you're at
tells you what evidence you owe.

| Stage | What it is | Evidence owed | Real instance |
|---|---|---|---|
| **1. Hunch** | "This might be possible / broken / better" | None yet — but write it down | "Could a periphery router do `depositAndBorrow` atomically?" |
| **2. Dated design memo** | Feasibility, blockers, proposed minimal diff, security surface — **written before code** | Cite the exact gates that block it (`file:line`) | `docs/CDPROUTER-DESIGN.md` (2026-07-06): "**This is a memo only. No `CdpRouter.sol` was written**" because `increaseDebt`/`withdraw` hard-gate `p.owner == msg.sender` (verify: `docs/CDPROUTER-DESIGN.md` lines 7, 24–25) |
| **3. Owner ruling** | Protocol owner adjudicates: build / reject / defer | A dated decision line | Position-operator design owner-approved 2026-07-06 |
| **4. Implementation behind the gates** | Code lands via `membrane-change-control` (branch → tests → conformance → merge) | The full "verified enough" bar for its tier | `Cdp.positionOperator` + `setPositionOperator` + `_authorizedFor`, consumed by `contracts/periphery/CdpRouter.sol` |
| **5a. Register entry (accepted)** | Recorded so nobody re-flags it | A KNOWN-BY-DESIGN entry with rationale + PORT-ONLY tag | `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` item on position operators (verify: lines 83–88) |
| **5b. Documented retirement (killed)** | The idea is dropped — **and that's a result too** | The memo/revert message IS the research note | Volatility tracker; USDC auction-flag (below) |

The point of the table: **you cannot skip stages.** A hunch that jumps to
implementation without a memo-or-ruling is how the USDC auction-flag got built and
immediately reverted (§5). A memo that never gets an owner ruling is a parked
idea, not an approved one.

---

## 5. Retirement is a first-class outcome — the revert message IS the research note

Dead ends are not failures to hide. In this repo they are *written down with their
reasoning* so nobody re-fights them. Three canonical retirements, three formats:

**A. SUSPENDED with explicit fencing — the volatility tracker.**
A realized-volatility tracker for dynamic LTV was proposed, then **suspended** with
a rationale AND a hard fence on what the spec MUST NOT do (verify:
`specs/OPEN_QUESTIONS.md` §3 "Volatility tracker — SUSPENDED", lines ~82–102):

> "**Suspended.** Do not implement the volatility tracker at this time." …
> "### What the spec MUST NOT do" — do not add `var volatility_for` / `VOLATILITY_BUFFER`
> storage; do not reference a volatility metric from any organ's invariant or action.

The fence matters more than the "no": it converts a soft "not now" into a
checkable rule an auditor or a future agent can enforce. Rationale given: unproven
risk benefit vs. a new param surface that expands the access-control review burden.

**B. Same-day revert with the verdict in the merge message — the USDC auction-flag.**
`hasGoneThroughUSDCAuction` (a bot-runnable bad-debt route for frozen USDC) was
added (`0afb7d9`) and **fully reverted within ~25 minutes** (`5ede667` →
`5ff6517`). The merge message is the research note (verify: `git show 5ff6517`):

> "Bots chase profitable liquidations (the caller fee); a value-less frozen
> position wouldn't attract them via liquidate any more than via conclude, so the
> flag + reset + extra liquidate branch added a 2-call flow and state with no real
> incentive gain. Restore the simpler direct conclude -> routeFrozenToBadDebt."

Lesson embedded in the retirement: the idea was implemented *before* checking
whether its own incentive model motivated the actor it targeted. It didn't. The
revert is clean, dated, and reasoned — so this exact idea won't be re-attempted
blind.

**C. Memo-then-approved — CdpRouter (the same pipeline, opposite verdict).**
The CdpRouter memo (§4 stage 2) *looked* like a retirement ("❌ not possible
today") but was really a blocked-pending-decision that the owner then unblocked by
approving the minimal `positionOperator` diff. The discipline is identical: write
the memo, get the ruling, *then* code. The memo is not wasted work even when the
answer is "yes."

**Rule:** if you kill an idea, the kill must be findable. A dead end with no memo,
revert message, or register entry will be re-fought — that is exactly the waste
`membrane-failure-archaeology` exists to prevent. Cross-reference the retirement
there.

---

## 6. Where good ideas come from here: instrument failures, don't brainstorm in a vacuum

The honest history of this repo is that **every hardening layer was born from a
specific bug**, not from a whiteboard. This is the single most important
methodological lesson: the highest-yield research is *instrumenting your own
failures into detectors*, not inventing controls speculatively.

| Layer / control | Born from | Verify |
|---|---|---|
| **L0 external-boundary conformance** (every hand-declared interface needs a fork/pinned-selector test) | The SwapRouter ABI bug — `ExactInputParams` had a `deadline` field matching Uniswap V3 `SwapRouter` (v1) while the deploy pointed at `SwapRouter02`, which dropped it; a mock encoded the wrong ABI → 15+3 green tests against broken production code | git `af8aa90` (fix+edge tests) → `4ca7b0d` (layer); `formal-verification/SKILL.md` L0 provenance |
| **Deploy-script `require()` conformance gate** (asserts cross-organ wiring in the deploy sim) | Wiring bugs invisible to single-organ unit tests: `liqQueue.initialize(cdp)` wired the wrong caller; two missing CDT `BURNER_ROLE` grants | git `eb6b349`, `eba2123`; `formal-verification/SKILL.md` bug-to-hardening routing |
| **Omission-detection mandate** (build a parity table: every accounting mutation needs a matching bounded transfer/mint/burn) | The L8 campaign proving blind auditors catch *added* bad inputs but miss *removed* transfers | evm-defi-audit `## Debug finds` #22; `04-REVIEW-CHECKLIST.md` step 0/§0 |
| **L8 seed corpus** (measure whether the AUDIT AGENT catches real historical bugs) | Auditor blind spots — the realization that a green mock-based suite says nothing about whether the auditor would catch the bug | `audit/seed-corpus/README.md` |
| **Port-parity drift gate repair** | The gate had been silently doing nothing (`xargs` choked on an apostrophe under `set -e`) | git `735a890` |

**Method:** when a bug slips through, do not just fix the instance. Ask *what class
is this, and what detector would have caught it* — then wire that detector into the
suite. This is the **bug-to-hardening protocol** (verify:
`formal-verification/SKILL.md` §"The bug-to-hardening protocol"): every bug must
produce (1) an instance regression test, (2) a *class* detector, (3) that detector
**wired into `forge test`/CI** — "A class that is documented but not enforced still
bypasses the suite and is INCOMPLETE." This skill sets the epistemic bar;
`formal-verification` owns the protocol's mechanics — do not route around it.

---

## 7. Negative-result hygiene

- Every dead end gets a memo, revert message, or `specs/OPEN_QUESTIONS.md` /
  KNOWN-BY-DESIGN entry — dated, reasoned, findable.
- Never re-open a documented retirement without new evidence that the *reason* it
  was retired has changed. If the volatility tracker is un-suspended, the process
  is written down in the fence itself ("append a fourth question section … and
  write the spec module before adding state").
- Distinguish **de-scoped** (owner ruled a contract not deployed — Staking,
  Governance; findings recorded as live-if-deployed, gate re-opens on
  redeployment) from **fixed** and from **open**. Blurring these re-litigates
  settled questions.
- File the corpse in `membrane-failure-archaeology`; file the "don't re-flag this"
  reason in `03-KNOWN-BY-DESIGN.md`. Two different registers, two different jobs.

---

## Quick reference — is my claim earned?

- [ ] One mechanism explains **all** observations, including every green-that-should-be-red and red-that-should-be-green (§1).
- [ ] For a fix/bug claim: a check that **fails on broken, passes on fixed** — not a tautology that passes on both (§2).
- [ ] For a Critical: an **independent refutation attempt ran and failed** to break it; default-to-refuted until then (§2).
- [ ] I stated my **confidence tier** (✔verified / CONFIRMED / PLAUSIBLE) explicitly (§2).
- [ ] For a campaign: the **pass/fail number was written down BEFORE the run**, and I predicted the survivor classes (§3).
- [ ] For a new idea: it went **hunch → memo → ruling → gated impl**, no stage skipped (§4).
- [ ] For a killed idea: the **retirement is written down and findable**, with its reasoning (§5).
- [ ] For a slipped bug: a **class detector is wired into the suite**, not just an instance fix (§6, defer to `formal-verification` bug-to-hardening).

---

## Provenance and maintenance

Volatile facts are dated **as of 2026-07-08**, verified against the current
(dirty) working tree. The repo is under active change (bad-debt waterfall rework
in flight); prefer the stable anchors below (fn names, doc section titles) over raw
line numbers, which drift. Re-verify per group:

| Claim group | Re-verify command (from repo root `/Users/EBmic/membrane-solidity`) |
|---|---|
| Disco double-transfer mechanism (§1) | `grep -n "function _creditDisco" contracts/RevenueDistributor.sol; grep -n "function addExcessYield" contracts/LtvDisco.sol` |
| Red-team `confirmed = pass-on-mutant ∧ fail-on-fixed`, tautology flag (§2) | `grep -n "confirmed\|blocked_on_fixed\|suspect_tautolog" .claude/workflows/audit-redteam.js` |
| Confidence tiers ✔verified/CONFIRMED/PLAUSIBLE (§2) | `sed -n '1,10p' audit/artifacts-2026-07/05-VERIFICATION-STATUS.md` |
| Critical re-verify pass (§2) | `grep -n "Re-verify every Critical" audit/artifacts-2026-07/04-REVIEW-CHECKLIST.md` |
| L8 gates 100%/90%/0.7/Brier (§3) | `grep -n "100%\|≥ 90\|0.7\|Brier" audit/seed-corpus/README.md` |
| Coverage gate 95/90 (§3) | `grep -n "MIN_LINE\|MIN_BRANCH" .github/workflows/foundry.yml` |
| Omission-detection provenance, disco #27 (§1,§3,§6) | `grep -n "omission\|double-transfer" .claude/skills/evm-defi-audit/SKILL.md` |
| Idea-lifecycle instances: CdpRouter memo, position operators (§4) | `head -8 docs/CDPROUTER-DESIGN.md; grep -n "Position operators" audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` |
| Volatility tracker SUSPENDED + MUST NOT fence (§5) | `grep -n "SUSPENDED\|MUST NOT" specs/OPEN_QUESTIONS.md` |
| USDC auction-flag revert verdict (§5) | `git show 5ff6517 --no-patch --format=%B` |
| Hardening-layer provenance (§6) | `grep -n "bug-to-hardening\|INCOMPLETE" .claude/skills/formal-verification/SKILL.md` |

**Known open issues to flag, not route around** (as of 2026-07-08):
- `.github/workflows/drift.yml` checks out `membrane-core` with **no `ref:`** (verify: `grep -n "membrane-core" .github/workflows/drift.yml`), so the parity/drift gate compares against `membrane-core`'s default branch (`main`, ~11 months stale) — **not** the `new-age-cdp` tip (`c87c2ff…`) that `specs/SPEC_MAP.md` anchors to. Any Rust `file:line` citation should be treated as unverified against the intended source until this is reconciled. Do not silently work around it; escalate.
- Do **not** treat `membrane-core`'s dirty uncommitted working tree as canonical.
- L8 recall is measured on **`Cdp.sol` only** (10 seeds); 12 of 13 contracts' seeds are pending (`audit/seed-corpus/SCALING.md`). A passing L8 gate today is a competence floor on Cdp, not a whole-protocol safety claim — state that scope when you cite it.
