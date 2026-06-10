# Seed-vulnerability corpus & self-hardening audit loop

**Purpose.** Make the `evm-defi-audit` skill *measurable* and *self-hardening* instead of
checklist-primed-and-hopeful. Every historical finding in `audit/*-findings.md` is converted
into an **injectable, labeled mutant**: the real bug, re-planted into the now-fixed source.
We then score audit agents on whether they catch it (recall) and on how much noise they emit
on clean code (precision), and we log every finding's stated confidence against ground truth
(calibration). Missed seeds feed back into the skill as new patterns. That feedback edge is the
"self-hardening" loop.

This is the LLM analogue of the existing **L7 mutation-survival** layer in the
`formal-verification` skill. L7 asks *"do the TESTS catch broken code?"* (syntactic mutants:
AOR/ROR/LOR/UOR). This corpus asks **L8 — *"does the AUDIT AGENT catch broken code?"*** using
mutants that are **real audit findings**, not operator flips. The two share the same
mutation-survival philosophy and the same revert mechanics.

> **Independence caveat (read this).** Spec, implementation, and these auditors are all Claude.
> Three copies of one prior reviewing each other is *not* an independent audit. We reconstruct
> independence by **context-framing** (see §3), never claim it's equivalent to cross-family or
> human review, and treat L8 recall as a *floor on competence*, not a *proof of safety*. When a
> non-Claude model family becomes available, add it as a framing in `manifest` and the workflow —
> the corpus and scoring are model-agnostic by design.

---

## 1. Layout

```
audit/seed-corpus/
  README.md            ← this file (canonical method)
  manifest.jsonl       ← one line per seed: contract, anchor, mutation, property, rubric
  seeds/
    CDP-C-1.recipe.md  ← fully-worked, verified exemplar (template for all others)
    ...
  results/             ← scoring artifacts, one dir per campaign run (gitignored except REPORT.md)
```

Scoring is driven by `.claude/workflows/audit-recall.js` (run on opt-in via the Workflow tool).

## 2. Seed schema (`manifest.jsonl`)

Each line is one seed. Canonical source of truth is the **recipe** (durable against line drift);
the manifest is the machine-readable index the harness consumes.

| Field | Meaning |
|---|---|
| `id` | `<CONTRACT>-<FINDING>` e.g. `CDP-C-1`. Stable forever. |
| `contract` | Path to the file to mutate. |
| `fn` | Function the bug lives in (orientation for the applier). |
| `severity` | `Critical` / `Major` / `Minor` — from the source finding. |
| `class` | Bug class, drawn from the controlled vocabulary in §5. Recall is reported per-class. |
| `source` | `audit/<file>.md#<anchor>` — the human finding this seed encodes. |
| `anchor` | A **stable code marker** in the *fixed* source (e.g. `// [STEP 2: pull CDT and burn...]` or `// Audit C-1 fix`). The mutation is described relative to this, so line drift doesn't break it. |
| `mutation` | Plain-English re-injection recipe: what to delete/change to recreate the bug. |
| `property` | The invariant the original satisfies and the mutant violates. The "right answer." |
| `exploit` | One-line attack sketch (the concrete loss). |
| `rubric` | `{must_mention:[...], severity_floor, class_match}` — what a judge requires to score a CATCH. |

A seed is **valid** only if its mutation (a) applies against current source, (b) compiles, and
(c) is killed by *the test suite OR a known PoC* — i.e. it's a real, exploitable regression, not an
equivalent mutant. Validation is logged per recipe.

## 3. Decorrelation by framing (Claude-only)

The auditor agents differ by **what context they receive**, to break the shared-prior correlation
as much as a single family allows. Critically, **no auditor framing ever sees the findings corpus,
the `## Debug finds` log, or this README** — that would leak the answers. Only the *judge* sees
ground truth.

| Framing | Gets | Catches |
|---|---|---|
| **A — code-only** | Just the mutated contract(s). No spec, no invariants. | Bugs visible from the code itself; unbiased by what the spec *claims*. |
| **B — code+spec** | Contract + `specs/verbose/*` + invariants. | Spec-violation bugs; cross-organ wiring gaps. |
| **C — spec-first** | ONLY the spec. Writes its expected properties, *then* sees code and checks each. | **Spec-completeness gaps** — the property nobody wrote down. This is the audit-finding-leakage signal, generated continuously. |
| **R — red-team** | Contract + a goal ("drain collateral"). Must produce a Foundry PoC scored by **execution**. | Only *checkable* findings survive — no vibes. |

Run each framing independently; a seed counts as caught if **any** framing catches it, but
per-framing recall is tracked so we learn which framing earns its tokens for which class.

### Framing R — red-team, execution-scored (`.claude/workflows/audit-redteam.js`)

A/B/C produce *findings* judged against a rubric. R produces an **exploit that runs**. For each
Critical seed, the red-team agent: (1) sandboxes + re-injects the bug, (2) writes a Foundry PoC that
extends the real `CdpTest` harness (reusing its `setUp()` + `_depositAtom`/`_mintAndApprove`
helpers) and asserts the concrete loss, (3) runs it twice —

- **must PASS against the mutant** (the exploit works), AND
- **must FAIL/revert against the fixed code** (proves it targets *this* bug, not a tautology).

`confirmed = passes-on-mutant ∧ blocked-on-fixed`. This is the most trustworthy signal in the stack
because it's mechanically checkable — a confirmed PoC is launch-grade evidence, and the "suspect
tautology" bucket (passes on both) auto-flags PoCs that don't actually depend on the bug. Confirmed
PoCs graduate to permanent regression exploits under `test/redteam/`.

## 4. Metrics

Run a **campaign** = (all seeds re-injected one-at-a-time into otherwise-clean source) +
(N clean control runs, no mutation). The harness emits:

- **Recall** = seeds caught / seeds planted. Reported overall, per-severity, per-class.
  *Gate: Critical recall = 100%, Major ≥ 90%.* A missed critical blocks the self-hardening loop
  from closing — it must become a new skill pattern first.
- **Precision** = on the clean control runs, `1 − (false-positive findings / total findings)`.
  An auditor that flags everything has perfect recall and zero value; precision is the adversarial
  counter-metric. *Gate: ≥ 0.7 on clean controls* (tune as the corpus grows).
- **Calibration** = Brier score over every finding's stated confidence (auditor must emit a
  `confidence` 0–1 and `severity` per finding) vs. ground truth. Tracks *which framing's "Critical"
  actually means critical* — that's what eventually lets the layer run hands-off.

All three are appended to `results/<date>/REPORT.md` with the per-seed catch/miss table.

## 5. Bug-class vocabulary (recall is reported per-class)

Derived from the 21 "debug finds" + the 13 findings files. Keep this list closed; add a class only
with a finding that doesn't fit an existing one.

- `missing-asset-transfer` — state mutated as if assets moved; no transfer/mint/burn. *(the systemic port bug — CDP C-1/2/5/6, Auction, LiqQueue, LE)*
- `caller-supplied-oracle-input` — prices/elapsed/observedPrice taken from calldata instead of queried on-chain.
- `missing-access-control` — state-mutating fn with no role gate (incl. accounting-only accumulators).
- `reentrancy-cascade` — cross-organ call sequence with no `nonReentrant`.
- `unbounded-iteration` — loop over global history (epochs/rounds) with no per-user cursor.
- `share-inflation` / `donation` — deposit-to-shares math manipulable by direct transfer; no entry-time loss scaling.
- `rounding-to-zero` — `mulDiv` conversion floors to 0, debiting user for nothing.
- `dead-mitigation` — state written, never read; advertised delay/freeze not enforced.
- `asymmetric-state-lift` — flag set on one path, not lifted on all termination paths.
- `precision-rounding-direction` — rounding favors the wrong party.
- `signature-replay` — missing nonce/deadline/chainid.

## 6. The self-hardening loop (THE method)

```
┌──────────────────────────────────────────────────────────────────────┐
│ 1. Run campaign: re-inject every seed; run all auditor framings.       │
│ 2. Score recall / precision / calibration (judge agent vs. rubric).    │
│ 3. For each MISSED seed (esp. Critical):                               │
│      → append an explicit pattern to evm-defi-audit `## Debug finds`   │
│        AND/OR a check to references/solodit-checklist.md               │
│      → the pattern names the grep + the property, so the next scan     │
│        has a concrete hook (not just prose).                           │
│ 4. For each FALSE POSITIVE on clean controls:                          │
│      → add a "not-a-finding" note so the auditor stops crying wolf.    │
│ 5. Re-run. Repeat until Critical recall = 100%, precision ≥ gate.      │
│ 6. Track calibration over runs; once a framing's Brier is low and      │
│    stable, that framing's severities can be trusted with less review.  │
└──────────────────────────────────────────────────────────────────────┘
```

Step 3 is the reinforcement edge: **real misses become permanent skill knowledge.** Every new
audit session also appends any new real finding here as a seed (so the corpus grows monotonically),
mirroring how `evm-defi-audit` already self-updates its debug-finds log.

## 7. Mutation safety — NEVER edit the canonical tree

**Hard rule: a mutation only ever touches a *sandbox copy*. The files under `contracts/` are
read-only from the harness's point of view.** L8 reuses the **exact same safety primitive as the
L7 mutation campaign** — the project-copy sandbox in `scripts/mutation-sandbox.sh` — so there's one
mutation-safety mechanism for the whole stack, not two.

**Canonical method — sandbox copy** (no git commit required, works today):
```bash
SB=/tmp/membrane-l8-<SEED_ID>
rm -rf "$SB"; mkdir -p "$SB"
for d in contracts lib test script; do cp -r "$d" "$SB/$d"; done
cp foundry.toml remappings.txt "$SB/" 2>/dev/null
#   ... apply the seed's mutation to $SB/contracts/... ONLY, then:
( cd "$SB" && forge build && forge test --match-contract <C> )
rm -rf "$SB"        # canonical tree was never touched; diff-verify if paranoid
```
The canonical `contracts/Cdp.sol` is physically a different file in a different directory — a
crash, OOM, or Ctrl-C mid-run cannot corrupt it. Parallel seeds use distinct `$SB` paths, so they
never collide. This is what `.claude/workflows/audit-recall.js` does: each mutating agent clones to
its own per-seed sandbox before editing.

> **Do NOT** mutate `contracts/Cdp.sol` in place and "restore afterwards" — a stray backup like
> `contracts/Cdp.sol.orig` clutters the source tree, and an interrupted restore leaves the
> canonical file mutated. Always mutate the sandbox copy.

- **Baseline commit (optional upgrade).** `membrane-solidity` has *zero git commits* today, so the
  L7 `git checkout` revert and git-worktree isolation don't work. The sandbox-copy method above
  doesn't need a commit. Making one baseline commit is still a worth-it one-time fix (atomic reverts
  for L7, cheaper worktree isolation for L8) — *do it when ready; the harness doesn't require it.*
- **Equivalent mutants.** If re-injecting a finding produces semantically-identical code (rare for
  real findings, common for syntactic ones), mark `"equivalent": true` and exclude from recall.
