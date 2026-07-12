---
name: membrane-diagnostics-and-tooling
description: >-
  How to MEASURE verification health in membrane-solidity instead of eyeballing
  it: coverage (scripts/coverage.sh + the 95/90 CI gate), mutation testing (the
  slither-mutate sandbox campaigns AND the undocumented targeted-mut scripts),
  the Foundry invariant harness, and differential trace replay. Load this when
  you need to run or interpret coverage, run or read a mutation campaign, judge
  "how well is X tested," add to the invariant/differential suites, or when a
  status doc's numbers look off. Trigger phrases: "coverage", "lcov",
  "--ir-minimum", "mutation testing", "slither-mutate", "kill rate", "survivor",
  "invariant harness", "handler/ghost variable", "differential replay",
  "gen_traces", "is this file mutation-tested", "why is lcov stale", "gas
  regression / forge snapshot". Also loads scripts/check-staleness.sh to flag
  stale measurement artifacts. Scope note: "invariant harness" here means BUILDING
  or MEASURING the suite's health — a FAILING invariant / a counterexample to
  diagnose (decode the `InvariantId` enum, find the broken organ) belongs to
  **membrane-debugging-playbook**, not this skill.
---

# Membrane diagnostics and tooling

Measure, don't eyeball. This skill is the operator's manual for every
measurement surface in `membrane-solidity`: coverage, mutation survival, the
invariant harness, and differential replay. It tells you the exact commands,
the gate numbers, and — critically — **which status files and artifacts lie to
you** so you don't over- or under-report verification health.

All commands run from the repo root `/Users/EBmic/membrane-solidity` unless
stated. Facts are dated `as of 2026-07-08`; the working tree is dirty (**244 tracked
changes vs HEAD `04ba404`** — the canonical bad-debt-waterfall WIP figure — plus
~229 untracked, ~473 total), so numbers below are re-verified with the
commands in **Provenance and maintenance** at the end.

## When NOT to use this skill

- Deciding *what counts as sufficient evidence* / the "verified enough" bar, or
  the test-suite topology and golden inventory → **membrane-validation-and-qa**.
- The theory/method behind the L0–L8 stack, the mutation *methodology* doc, or
  the bug-to-hardening protocol → the existing **formal-verification** skill
  (its `references/mutation-method.md` is the authoritative campaign recipe;
  this skill is the runbook that *uses* it).
- Recreating the build env / EIP-170 / via_ir traps → **membrane-build-and-env**.
- Deploy scripts, conformance gates, anvil flow → **membrane-run-and-operate**.
- Authoring new Quint/Lean/Certora/Halmos artifacts → **membrane-proof-and-analysis-toolkit**.
- Security-finding hunting → the existing **evm-defi-audit** skill.

This skill measures; it does not set the standard for what the measurements
must prove.

## The one-liner you run first

Before trusting any checked-in measurement artifact, run the staleness probe
that ships with this skill:

```
bash .claude/skills/membrane-diagnostics-and-tooling/scripts/check-staleness.sh
```

It reports (informational, exit 0 always): age of root `lcov.info`, which
`mutation_campaign/` dirs are missing from `stack-status.md`'s L7 table,
`cache/test-failures` age + contents, and leftover `specs/quint/**/*.bak`
files. `as of 2026-07-08` it correctly flags a 59-day-stale `lcov.info`, two
unlisted campaigns, three cached test failures, and six `.bak` files.

---

## 1. Coverage

### Run it

```
bash scripts/coverage.sh              # writes fresh lcov.info to repo root
bash scripts/coverage.sh --report summary   # human table, no lcov file
```

`scripts/coverage.sh` is `forge clean && forge coverage --ir-minimum
--no-match-coverage 'test/|script/'` (`scripts/coverage.sh:16-17`).

### Why `--ir-minimum` (and what it costs)

The project builds with `via_ir = true` (`foundry.toml:9`). Coverage
instrumentation adds source-map slots that push the wide state structs in
Acquisition / Auction / Vesting **over the EVM stack limit** under plain IR.
`--ir-minimum` enables viaIR at minimum optimization, which compiles.
**Cost:** source maps are slightly less precise, but **line and branch counts
remain accurate** (`scripts/coverage.sh:4-13`). Do not run bare `forge
coverage` on this repo — it stack-overflows. Always go through the script.

### The CI gate (separate from lcov.info)

`.github/workflows/foundry.yml` runs `forge coverage --ir-minimum
--no-match-coverage 'test/|script/' --report summary` (`foundry.yml:59`), pipes
the `| Total` row to a Python parser, and **fails the PR** if:

| Metric | Minimum | Env var (`foundry.yml:64-65`) |
|---|---|---|
| Line coverage | **95%** | `MIN_LINE` |
| Branch coverage | **90%** | `MIN_BRANCH` |

A malformed/missing Total row also hard-fails (`exit 2`). The summary is
uploaded as a transient GH Actions artifact (`coverage-summary`), **not** lcov
and **never committed**.

### TRAP: root `lcov.info` is a stale artifact

`lcov.info` at the repo root is dated **2026-05-09** (`as of 2026-07-08`, ~59
days stale — see `check-staleness.sh` output). **Nothing in CI regenerates or
commits it.** It predates the founder-vest work, `contracts/lens/FrontendLens.sol`,
and all five mutation campaigns (the earliest is dated 2026-06-09, still after the
May 9 lcov). Any dashboard, agent, or human reading
`lcov.info` directly is looking at a two-month-old codebase.

> Rule: never quote coverage from the checked-in `lcov.info`. Regenerate with
> `scripts/coverage.sh` (or read the current CI summary artifact) first.

---

## 2. Mutation testing — TWO methodologies, very different safety

There are two coexisting ways mutation testing happens here. Only the first is
documented in `formal-verification`'s `references/mutation-method.md`. **Do not
conflate "a script exists for X" with "X has been mutation-tested."**

### 2a. slither-mutate sandbox campaigns (the supported path)

**Tool:** `slither-mutate` in a dedicated venv at
`~/.venvs/slither/bin/slither-mutate` (not part of the repo toolchain; the
runner errors with install instructions if absent —
`scripts/mutation-sandbox.sh:35-39`).

**Runner + why it's safe:** `scripts/mutation-sandbox.sh` copies
`contracts/ test/ lib/ script/` (+ config + `halmos/ certora/`) into a
throwaway sandbox at `${MUTATION_SANDBOX:-/tmp/membrane-mut-sandbox-<name>}`,
runs a **baseline-green sanity check** and aborts if the sandbox suite isn't
green (`mutation-sandbox.sh:98-102`), then runs the mutator inside the sandbox.
**The canonical tree is never mutated** (`mutation-sandbox.sh:1-8`) — this is
the whole point, because slither-mutate rewrites the target file in place per
mutant and a mid-run Ctrl-C/OOM would otherwise leave canonical source
corrupted.

```
bash scripts/mutation-sandbox.sh <target.sol> '<test-match-glob>' <name> \
     --mutators-to-run AOR,ROR,LOR,UOR --timeout 120 -v
```

Example (from the script header, `mutation-sandbox.sh:13-18`):

```
bash scripts/mutation-sandbox.sh \
  contracts/lib/CdpFixedRate.sol \
  'test/Stream3/CdpFixedRate*.t.sol' \
  CdpFixedRate \
  --mutators-to-run AOR,ROR,LOR,UOR --timeout 120 -v
```

Results are copied back to `mutation_campaign/<name>/` in the canonical tree;
the sandbox is left on disk for inspection (`mutation-sandbox.sh:114-123`). For
lib-only targets you can set `MUTATION_DISABLE_VIA_IR=1` to speed builds, but
most organs stack-too-deep without via_ir, so it's off by default
(`mutation-sandbox.sh:74-90`).

**Gate thresholds** (from `mutation-method.md:149-158`, post-triage):

| Target | Mutators | Kill-rate gate |
|---|---|---|
| `contracts/lib/*` (math, constants, access) | AOR+ROR+LOR+UOR | **≥ 90%** |
| `contracts/<Organ>.sol` (top-level organs) | AOR+ROR+LOR | **≥ 80%** |
| `contracts/invariants/*` (predicate libs) | AOR+ROR+LOR+UOR | **≥ 90%** |

**Survivor triage classes** (`mutation-method.md:111-118`): *Real gap* (write a
kill test), *Equivalent mutant* (document + counts as killed), *Untestable
defensive code* (upstream-invariant-protected + counts as killed),
*Time-oracle-dependency* (needs `vm.warp`/mock). Every claimed kill must be
re-verified by applying the mutant and observing the suite fail — the campaign
REPORTs state they did this.

**The five campaigns to date** (`as of 2026-07-08`; dir mtimes):

| Campaign dir | Target | Mutators | Raw → post-triage | In stack-status L7? |
|---|---|---|---|---|
| `CdpFixedRate` (2026-06-09) | `lib/CdpFixedRate.sol` | AOR | 63/64 = 98.4% → 100% | ✅ |
| `CreditPriceController` (2026-06-23) | `CreditPriceController.sol` | AOR,ROR,LOR | 61/70 = 87.1% → 100% killable | ✅ |
| `CdtOracle` (2026-06-23) | `CdtOracle.sol` | AOR,ROR,LOR | 92/133 = 69.2% → 100% killable | ✅ |
| `RevenueDistributorFounder` (2026-07-04) | `RevenueDistributor.sol` | AOR,ROR,LOR | 189/252 = 75.0% → 204/252 = 81.0% | ❌ MISSING |
| `VestingFounder` (2026-07-04) | `Vesting.sol` | AOR,ROR,LOR | 216/247 = 87.4% → 218/247 = 88.3% | ❌ MISSING |

Verify numbers from each `mutation_campaign/<name>/REPORT.md:6-7`.

### ARTIFACT REALITY: the prescribed layout was never followed

`mutation-method.md:124-127` prescribes a per-campaign layout of `REPORT.md` +
`equivalents.md` + `untestable.md` + `kill-tests/`. **No campaign has ever
produced it.** Every campaign folds everything into a single `REPORT.md`. The
one `kill-tests/` directory on disk (`mutation_campaign/CdpFixedRate/kill-tests/`)
is **empty**. Kill tests landed in three inconsistent places:

| Campaign | Where its kill tests actually live |
|---|---|
| CdtOracle | dedicated `test/CdtOracleKill.t.sol` |
| CreditPriceController | dedicated `test/CreditPriceControllerKill.t.sol` |
| CdpFixedRate | appended to `test/Stream3/CdpFixedRate.t.sol` |
| RevenueDistributorFounder | appended inline to `test/RevenueDistributor.t.sol` |
| VestingFounder | appended inline to `test/Vesting.t.sol` |

> Rule: to find the kill tests for a target, **grep the campaign's `REPORT.md`
> prose for the `test_*` names** (they are listed in the survivor table, e.g.
> `RevenueDistributorFounder/REPORT.md:13-19`), then grep the tree for those
> names. Do not assume a single convention or a `kill-tests/` folder.

**Not in CI.** No workflow runs slither-mutate. Campaigns are run manually,
target-by-target, as files become release-ready (`stack-status.md:122`). A
single 561-line lib took ~2h wall-clock (`CdpFixedRate.log`). Treat mutation
coverage as a **point-in-time snapshot per target file**, not a live gate.

### 2b. The `targeted-mut-*.sh` scripts — UNDOCUMENTED, lower safety

Three scripts implement a completely different, lighter method that is **not
mentioned in any status or method doc**:

| Script | Covers | Mutations |
|---|---|---|
| `scripts/targeted-mut-deployvault.sh` | DeploymentVault §11.8 assertions (clamps, delta delivery, donation inertness, P-19 escrow bound, upgrade gate) | 12 hand-picked |
| `scripts/targeted-mut-quotegov.sh` | LtvDisco §14 quote-governance thresholds | 4 hand-picked |
| `scripts/targeted-mut-routehealth.sh` | Oracle / V3PoolSelector §4/5 route-health | 6 hand-picked |

**How they differ — state this bluntly:** each script `cp`s the canonical
target files to `/tmp`, then **edits the canonical `contracts/` file IN PLACE**
via a Python `str.replace`, runs one `forge test --match-test`, prints
`KILLED`/`SURVIVED`, and `restore`s the original after every mutation
(`targeted-mut-deployvault.sh:17-35`). This is a **materially lower safety
model** than 2a: there is no sandbox — a crash between mutate and restore
leaves canonical source edited. `set -u` (not `-e`) means a failing step does
not abort.

**No persisted evidence any of these has ever been run.** Output is ephemeral
stdout plus `/tmp/mdv_*.log` / `/tmp/mq_*.log` / `/tmp/mt_*.log` — nothing lands
in `mutation_campaign/`, no committed REPORT, no log. So:

> Rule: "`targeted-mut-<x>.sh` exists" ≠ "<x> has been mutation-tested." If you
> need the evidence, re-run the script yourself and capture the output. Prefer
> the 2a sandbox path for anything you intend to cite as verified.

---

## 3. Invariant harness anatomy

Two tiers, mirrored from the Quint spec (canonical Quint lives in sibling
`membrane-core`; see §5 and the **membrane-port-semantics** skill).

### Tier 1 — `contracts/invariants/*.sol` (predicate libraries)

16 per-organ predicate libraries (Acquisition, Auction, CapController, Cdp,
Collateral, Debt, Governance, LiqQueue, LiquidationEngine, LtvDisco, Oracle,
PointsSystem, RevenueDistributor, Staking, Transmuter, Vesting) plus the
aggregator `contracts/invariants/Invariants.sol`.

The aggregator defines a single **`InvariantId` enum** (`Invariants.sol:36`)
terminated by **`_SENTINEL_END`** (`Invariants.sol:215`), which
`invariantCount()` reads as the count (`Invariants.sol:220-221`). The enum is
**append-only**: `_SENTINEL_END` must stay last, and IDs are never renumbered —
adding an invariant means appending a new enum member before the sentinel.
Treat these IDs as stable identifiers.

### Tier 2 — `test/invariants/*.t.sol` (Foundry stateful invariants)

One `<Organ>Invariants.t.sol` per organ, each with an `XxxHandler` (one method
per Quint action) driving state, plus ghost variables tracking properties
across arbitrary call sequences, and `invariant_*()` assertions as the oracle.

> **TRAP: `test/invariants/README.md` undersells the harness.** The README
> describes these files as empty TODO scaffolds. They are NOT — `grep -c TODO`
> returns 0 for all sampled files (`CdpInvariants.t.sol`, `VestingInvariants.t.sol`,
> etc.), and they carry real handlers with ghost variables. An agent trusting
> the README would badly under-report the suite's maturity.

Run:

```
forge test --match-path 'test/invariants/*'
```

Config (`foundry.toml:20-27`): `[invariant] runs=256 depth=50
fail_on_revert=false call_override=false dictionary_weight=80
include_storage=true include_push_bytes=true`. This approximates the Quint
runner's bounded-model exploration (per the README's rationale); it is a
sampling fuzz, not exhaustive model checking — for exhaustive claims you need
the Quint/differential layers, not this.

---

## 4. Differential replay (L6)

The strongest "port matches spec" evidence: replay Quint-generated ITF-JSON
traces through the Solidity organs and assert state-hash equality.
`test/differential/` = `TraceReplay.t.sol` (abstract base) + one concrete
subclass per organ (`CdpTraceReplay.t.sol`, `LtvDiscoTraceReplay.t.sol`).

### Regenerate fixtures — and the SOLIDITY_ROOT trap

Trace fixtures under `test/differential/traces/` are **gitignored and
regenerated manually**. The generator lives in the **sibling repo**, not here:
`membrane-core/specs/scripts/gen_traces.sh`. It writes into this repo via:

```
SOLIDITY_ROOT="${SOLIDITY_ROOT:-/Users/EBmic/membrane-solidity}"   # gen_traces.sh:27
```

> **TRAP:** that default is one developer's home path. On any other machine or
> in CI, `gen_traces.sh` silently writes to the wrong (or nonexistent)
> location unless you **export `SOLIDITY_ROOT`** first. No CI workflow runs it.

```
SOLIDITY_ROOT=$PWD bash /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh
forge test --match-path 'test/differential/*.t.sol' -vv
```

### TRAP: silent skip on missing fixture

If a trace file is absent, the concrete replays do `try vm.readFile(path) ... catch`
and `emit log_named_string("differential trace missing (skipped)", path)` — then
**pass** (`CdpTraceReplay.t.sol:87-92`, `LtvDiscoTraceReplay.t.sol:108-111`). So
an upstream Quint-generation failure does **not** fail this suite; it goes green
on zero fixtures.

> Detect it: grep the `-vv` output for `differential trace missing` before
> claiming differential coverage. Green here means nothing if the traces
> weren't generated.

---

## 5. Status-doc staleness (do not trust these blindly)

`.claude/skills/formal-verification/references/stack-status.md` is the
designated "read at session start" status doc — and it is stale in several ways
`as of 2026-07-08`:

| Claim in stack-status.md | Reality |
|---|---|
| L7 table (`:97-99`) lists 3 campaigns | 5 exist on disk; `RevenueDistributorFounder` + `VestingFounder` are missing |
| "1585 / 1585 tests passing" (`:67`) | Dated 2026-06-09 snapshot; predates all 2026-07 work. A dated historical figure, not a live count |
| "Halmos + Certora are not in CI" (`:123`) | **`.github/workflows/certora.yml` DOES run Certora** on every push to `main` (secret-gated on `CERTORA_KEY`). Only Halmos is genuinely CI-absent (its properties are mirrored as Foundry fuzz in `test/Stream3/CdpFixedRateSymbolic.t.sol`) |

Do not route around these by editing the status doc casually — refreshing
stack-status.md is a docs-of-record change; follow **membrane-change-control**
and **membrane-docs-and-writing**. This skill's job is to *detect* the drift
(run `check-staleness.sh`), not to silently paper over it.

Related, adjacent to CI: `.github/workflows/drift.yml` checks out
`${{ github.repository_owner }}/membrane-core` with **no `ref:`**
(`drift.yml:23-28`), so it pulls that repo's **default branch**. Per protocol
ruling `as of 2026-07-08`, membrane-core's default branch is ~11 months stale
relative to the canonical `new-age-cdp` parity branch. **Flag this to CI
ownership; do not route around it** by hand-editing the workflow without change
control.

---

## 6. Honest gaps (do not claim these exist)

| Gap | Evidence | Consequence |
|---|---|---|
| **No gas-regression tooling** | No `.gas-snapshot` file; no `forge snapshot` in any script or workflow (grep is clean) | A gas regression on any function nobody explicitly bounded is undetectable. The only gas checks are ad-hoc in-test bounds (e.g. LiqQueue ≤600k/liquidate). A "gas diagnostics" claim would be aspirational. |
| **No CI mutation gate** | No workflow runs slither-mutate or the targeted scripts | Mutation kill-rate is a manual point-in-time snapshot per file, not enforced on PRs |
| **L8 seeded-vuln corpus covers 1 contract** | `audit/seed-corpus/manifest.jsonl` = 10 seeds, all `"contract":"contracts/Cdp.sol"` (vs 22 top-level contracts in `contracts/`) | The self-hardening audit recall/precision corpus exercises only Cdp today; do not present it as broad coverage |

If you propose closing any of these (nightly mutation job, `forge snapshot`
baseline, corpus expansion), that's a change-control item — see
**membrane-change-control** and the launch campaign in **membrane-launch-campaign**.

---

## 7. Quick command index

| Goal | Command |
|---|---|
| Staleness probe | `bash .claude/skills/membrane-diagnostics-and-tooling/scripts/check-staleness.sh` |
| Fresh coverage (lcov) | `bash scripts/coverage.sh` |
| Coverage summary table | `bash scripts/coverage.sh --report summary` |
| Mutation campaign (sandboxed) | `bash scripts/mutation-sandbox.sh <target.sol> '<glob>' <name> --mutators-to-run AOR,ROR,LOR,UOR --timeout 120 -v` |
| Targeted mutation (in-place, lower safety) | `bash scripts/targeted-mut-{deployvault,quotegov,routehealth}.sh` |
| Invariant suite | `forge test --match-path 'test/invariants/*'` |
| Differential replay | `SOLIDITY_ROOT=$PWD bash /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh && forge test --match-path 'test/differential/*.t.sol' -vv` |

---

## Provenance and maintenance

Re-verify each volatile claim group with the command shown. All facts dated
`as of 2026-07-08` against HEAD `04ba404` (dirty tree). Prefer the stable
anchors (function names, doc §, enum members) over raw line numbers in the
dirty organ files.

| Claim group | Re-verify command |
|---|---|
| lcov staleness, campaign-vs-status drift, cached failures, .bak residue | `bash .claude/skills/membrane-diagnostics-and-tooling/scripts/check-staleness.sh` |
| Coverage gate thresholds (95/90) | `grep -n 'MIN_LINE\|MIN_BRANCH\|--report summary' .github/workflows/foundry.yml` |
| `--ir-minimum` rationale | `sed -n '1,17p' scripts/coverage.sh` |
| Mutation gate thresholds + triage classes | `grep -n 'Gate thresholds\|≥ 90%\|≥ 80%\|Equivalent mutant' .claude/skills/formal-verification/references/mutation-method.md` |
| Sandbox safety model + slither bin path | `sed -n '1,40p' scripts/mutation-sandbox.sh` |
| Campaigns on disk + their numbers | `ls mutation_campaign/ && grep -n 'Campaign result\|Post-' mutation_campaign/*/REPORT.md` |
| Kill-test placement (empty kill-tests/, scattered) | `ls mutation_campaign/CdpFixedRate/kill-tests/ ; ls test/*Kill*.t.sol` |
| targeted-mut in-place-edit safety model | `sed -n '1,35p' scripts/targeted-mut-deployvault.sh` |
| Invariant enum append-only + count | `grep -n '_SENTINEL_END\|enum InvariantId\|invariantCount' contracts/invariants/Invariants.sol` |
| Invariant README understatement | `grep -c TODO test/invariants/CdpInvariants.t.sol` (expect 0) |
| Invariant fuzz config | `sed -n '20,27p' foundry.toml` (the full 7-key `[invariant]` block) |
| Differential silent-skip + SOLIDITY_ROOT trap | `grep -n 'trace missing (skipped)' test/differential/*.t.sol ; grep -n SOLIDITY_ROOT /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh` |
| stack-status vs certora.yml contradiction | `grep -n 'not in CI' .claude/skills/formal-verification/references/stack-status.md ; grep -n 'push:\|branches' .github/workflows/certora.yml` |
| drift.yml uses membrane-core default branch | `sed -n '22,30p' .github/workflows/drift.yml` (no `ref:` line) |
| No gas tooling | `ls .gas-snapshot 2>&1 ; grep -rn 'forge snapshot' scripts/ .github/` (both empty) |
| L8 corpus = Cdp only | `grep -o '"contract":"[^"]*"' audit/seed-corpus/manifest.jsonl | sort -u` (bare shell `|`; copy from raw markdown, not a rendered table) |
