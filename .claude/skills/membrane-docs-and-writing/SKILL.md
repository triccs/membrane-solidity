---
name: membrane-docs-and-writing
description: >-
  Maintain the membrane-solidity docs of record and write in this repo's house
  style. Load this when you are about to CREATE OR EDIT any authoritative
  markdown here — a KNOWN-BY-DESIGN entry, a design/feasibility memo under
  docs/, an audit finding, a mutation-campaign REPORT, an OPEN_QUESTIONS entry,
  a CAPITAL_LOSS_SURFACE row, or a specs/README Amendment; when you need to know
  WHICH doc is authoritative for a fact ("where do I record that this is by
  design?", "is SPEC_MAP or the Rust source canonical?", "which doc owns the
  bad-debt waterfall?"); when you must resolve conflicting docs (precedence);
  when you write file:line citations, dated decision provenance, or assign a
  stable ID (V-N, INV-N, C-N, seed ID); or when a reviewer says "document this",
  "write it up", "record the decision", "add a memo", "flag as known-by-design".
  Also the reference for the known doc-drift backlog so you fix stale docs
  rather than propagate them.
---

# membrane-docs-and-writing

The repo's memory is its markdown. This skill tells you **which doc owns which
fact**, **which source wins when two disagree**, **the house style** every doc
follows, and gives you **copy-paste templates** for the five recurring doc
shapes. Everything below was verified against the working tree as of
2026-07-08 (dirty tree, ~244 tracked-modified files — the bad-debt-waterfall WIP — vs HEAD `04ba404`; ~473 incl. new/untracked).

Run every command from the repo root: `/Users/EBmic/membrane-solidity`.

## When NOT to use this skill

- **Syncing `specs/verbose/0[0-4]-*.md` after a contract or canonical-doc edit** →
  use the **sync-verbose-specs** skill. That skill owns the verbose-spec
  mechanics (the file→spec routing table, V-N obligation IDs, §N cross-refs).
  This skill covers every *other* doc of record.
- **Authoring a Quint/Lean/Certora/Halmos artifact** → **membrane-proof-and-analysis-toolkit**.
- **The classification/gating rules for a change** (what blocks, why) →
  **membrane-change-control**. This skill only covers how to *write* the docs
  those gates read.
- **How to run a mutation campaign or measure kill rate** →
  **membrane-diagnostics-and-tooling** and the **formal-verification** skill.
  This skill only covers the REPORT.md you write afterward.
- **The security-audit method itself** → **evm-defi-audit**. This skill covers
  the finding/register *format*, not the hunt.

---

## 1. Docs-of-record inventory

Each row: the doc, what it is the single authority for, and the trigger that
means you must update it. When you change protocol behavior, walk this table
and update every doc whose trigger you tripped — in the **same PR** (the
`sync-verbose-specs` and change-control gates assume this).

| Doc (path) | Authoritative for | Update trigger |
|---|---|---|
| `specs/SPEC_MAP.md` | The invariant → Rust-source index. Each row pins one Quint invariant / Lean theorem to a Rust `file:lines` + a `Last synced commit`. The `TRP.port.*` rows record intentional Solidity-vs-Rust divergences. | Any edit to Rust lines a row cites, OR a new invariant/handler/state var. Bump `Last synced commit` on the touched rows (`specs/SPEC_MAP.md:5`). |
| `specs/README.md` | Meta-authority for the whole `specs/` tree: scope (organs covered vs excluded), toolchain versions, the per-organ **Definition of done** (`:85`), and the **Amendment log** (Amendments 1–11 / Phases B–F) that is the spec's living changelog. | New organ specced, scope change, or a spec-coverage expansion → add an `Amendment N / Phase X` section. |
| `specs/BAD_DEBT_WATERFALL.md` | Canonical design of the 5-step bad-debt cascade (`reserve → disco → junior → senior`, senior refilled from future revenue via a per-epoch claim ledger). This doc — not the Rust MBRN-auction model — is canonical for the port. | Any change to the waterfall order, the refill ledger, or the revenue-stop logic. (Currently in flight — the HEAD-vs-worktree rework.) |
| `specs/AUTONOMOUS_COLLATERAL.md` | Canonical for the port's autonomous onboarding: two onboarding paths, the 90-day onboarding window, `temp_ltv` bootstrap → Disco-driven LTV. Header states "canonical for the Solidity port" (`:1-6`). | Onboarding path, window duration, or bootstrap-LTV change. |
| `specs/CAPITAL_LOSS_SURFACE.md` | Enumeration of every admin/governance action that can cause user capital loss, each with a required mitigation class (TL/GOV/CAP/WIN). **This is a design-review gate, not a log:** a new param gets a row here *before* the handler is written (`specs/README.md:233`). | Any new governance-controlled param or admin action. Add the row first; if no mitigation fits, the param is rejected. |
| `specs/ORACLE_ROUTE_HEALTH.md` | Canonical for oracle route selection / health (the stake-weighted route-voting model and its failure modes). | Oracle route logic, health checks, or the route-voting set change. |
| `specs/OPEN_QUESTIONS.md` | Unresolved design decisions that gate specific invariants. Numbered sections `## 1..## 7` (resolve by moving into the organ `.qnt`, not by deleting). | A design question opens (add a section) or closes (record the decision + move the invariant skeleton). |
| `specs/SOLIDITY_PORT_GUIDE.md` | The Rust→Solidity port playbook: primitive-mapping table, port workflow, per-organ notes, the "Translation Rule" bug-class taxonomy. | New port pattern, primitive mapping, or systemic bug class. (See **membrane-port-semantics** for using it.) |
| `specs/PR_CHECKLIST.md` | The literal paste-into-PR spec-impact checklist. | The spec-impact gate itself changes. |
| `specs/verbose/00–04-*.md` | Long-form per-cluster specs. **Owned by the `sync-verbose-specs` skill** — do not hand-edit here; invoke that skill. | Contract/canonical-doc change per that skill's routing table. |
| `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | The authoritative "**do NOT re-flag**" register for the 2026-07 audit generation. Read it before every audit pass (its own header, `:3`). | A finding is ruled by-design, or dead/PORT-ONLY surface is confirmed. Add an entry (§6 template). |
| `audit/artifacts-2026-07/01-FINDINGS.md`, `06-REMEDIATION.md`, `00-EXECUTIVE-SUMMARY.md` | The current (2026-07-05) security-findings set, remediation status, and summary. `01-FINDINGS.md` is the finding-format authority (`C-N`/`M-N`/`L-N`). | New finding, or a status/severity change on an existing one. |
| `audit/PARITY-README.md` + `audit/*-parity.md` | Rust↔Solidity **coverage/missing-logic** gaps — explicitly *not* security findings. **HISTORICAL:** the "four catastrophic gaps" it enumerates are from the 2026-05/06 generation; some (e.g. RevenueDistributor tranche routing) were addressed by later commits. Treat as a lead, re-verify against current source before citing. | A parity gap is opened or closed. |
| `docs/*.md` (e.g. `CDPROUTER-DESIGN.md`, `STAKING-REWARDS-PAYOUT-GAP.md`) | Dated design/feasibility memos, including memos that record a **deferred/negative** decision before any code exists. | A design is proposed, deferred, or a gap gets a full write-up. Use the §6 design-memo template. |
| `mutation_campaign/<Target>/REPORT.md` | The durable record of one mutation campaign: kill rate, real-gap survivors closed, and equivalent-mutant *arguments*. | A campaign is run or re-run on a target. |
| `.claude/skills/formal-verification/references/stack-status.md` | Snapshot of what passes at each L0–L8 layer. **Known-stale** (see §5 backlog). | A verification layer/target is added or a count materially changes. Do not let it drift further. |

**Quick lookup** ("where does X live?"): search the register + specs headers first.
```bash
grep -rniE "<term>" specs/*.md audit/artifacts-2026-07/*.md docs/*.md
```

---

## 2. Precedence rules — which source wins

Apply in order. Higher rules override lower.

1. **Source code is authoritative over docs.** `specs/README.md:22`: "Docs are
   supplementary; the source is authoritative." If a spec/doc describes behavior
   the contract does not have, the *doc* is wrong (or the code is a bug — decide
   which, then fix the loser; never leave them disagreeing).
2. **For deliberately-diverged behavior, the port-design doc wins over the Rust
   source.** The Rust repo (`membrane-core`, branch `new-age-cdp`, tip
   `c87c2ff70035603998fdb9d7d77d07b68339d8df`) is the parity source of truth —
   *except* where the Quint spec work / a canonical port doc explicitly amended
   the behavior. Example: `BAD_DEBT_WATERFALL.md` is canonical over the Rust
   MBRN-auction model (`03-KNOWN-BY-DESIGN.md:9-15`); `AUTONOMOUS_COLLATERAL.md`
   declares itself "canonical for the Solidity port" (`:1-6`). Where a
   `TRP.port.*` row exists in `SPEC_MAP.md`, the divergence is intentional —
   the doc adjudicates it, don't file it as drift. (Protocol-owner ruling
   2026-07-08.)
3. **Newest dated register wins over an older aggregate.** `03-KNOWN-BY-DESIGN.md`
   and `01-FINDINGS.md` (2026-07) supersede the 2026-05/06 `audit/README.md` and
   `PARITY-README.md` for anything they both cover. When two docs disagree, the
   later dated one is current; the older is history — mark it, don't silently
   trust it.
4. **`Last synced commit` is the ground truth for staleness, not prose.** A
   SPEC_MAP row still carrying `c87c2ff70035603998fdb9d7d77d07b68339d8df` was
   authored before its first sync pass (`SPEC_MAP.md:7`) — treat as unverified
   against current Rust until re-reviewed and re-stamped.

**Do not route around change control.** If a doc is a *gate*
(`CAPITAL_LOSS_SURFACE.md` row-before-handler, `PR_CHECKLIST.md`, the drift
gate), you satisfy it — you never edit the doc to make the gate pass. See
**membrane-change-control**.

---

## 3. House style guide

Match these exactly — the docs read as one voice and tools grep for these shapes.

**One name per thing.** `docs/GLOSSARY.md` is the canonical-term list (e.g.
`CuratorVault`, never "curator vault"; Transmuter, never "PSM"). Agent-facing
text — QA'd skills and the board's START HERE — is also held to ASD-STE100
structural rules by `scripts/check-ste.py` (CI); use the `asd-ste100` skill to
rewrite. Add a row to the glossary when you introduce a term.

| Convention | Rule | Real example (verified) |
|---|---|---|
| **file:line citations** | Every substantive claim, even in prose, carries a `file:line` or `file:line-range`. Prefer stable anchors (function name, doc §N) over raw line numbers in the churny files (`Cdp.sol`, `Transmuter.sol`, `LiquidationEngine.sol`, `LtvDisco.sol`, `RevenueDistributor.sol`). | "`Staking.sol:402-416` computes `claimed`, advances `lastIdx`, emits, but performs **no** transfer" (`01-FINDINGS.md:11-15`). |
| **Dated decision provenance** | Rulings stamp an explicit date and attributor: `(protocol owner decision YYYY-MM-DD)`, `(user-confirmed YYYY-MM-DD)`, `(owner-approved YYYY-MM-DD)`. | "Design intent (user-confirmed 2026-07-02)" (`SPEC_MAP.md`, Transmuter TRP block); "Staking contract is NOT IN USE (protocol owner, 2026-07-06)" (`03-KNOWN-BY-DESIGN.md:75`). |
| **Tables for enumerables** | State vars, invariants, variant counts, constants, severity aggregates, candidate options → markdown table. Prose is connective tissue only. | The candidate-resolution table in `OPEN_QUESTIONS.md:24-30`; the auth table in `docs/CDPROUTER-DESIGN.md:17-22`. |
| **Blunt severity, no euphemism** | Plain, quantified, concrete. "catastrophic gaps", "dead surface, not a bug", "hard-bricks minting at ~zero net debt", "silently zeroes the entitlement". No corporate audit-speak. | `01-FINDINGS.md` throughout; `03-KNOWN-BY-DESIGN.md:78` "computes/emits but transfers nothing". |
| **Stable IDs, never renumbered** | `V-N`, `INV-1..7`, seed IDs (`CDP-C-1`), finding codes (`C1`, `M6`, `B-2`, `P-19`, `L14`), amendment numbers. Once assigned they are permanent — **deprecate with `[deprecated]`, never reuse a number** (`sync-verbose-specs/SKILL.md:87`). | `03-KNOWN-BY-DESIGN.md` cites `B-2/P-19`, `M6`, `H12`, `C6`, `C7`, `L14/C3` — all cross-referenced across files. |
| **"looks-wrong → why-intentional → source" framing** | The KNOWN-BY-DESIGN sentence shape: what looks like a bug → why it's intentional → canonical source → explicit "don't flag X". | Every entry in `03-KNOWN-BY-DESIGN.md`; header states the shape at `:7`. |
| **PORT-ONLY tagging** | Solidity-only surfaces with no Rust counterpart (founder vest/skim, position operators, frontend views) are tagged **PORT-ONLY** at introduction (commit msg) AND in the durable register, so parity audits skip them. | "PORT-ONLY periphery enablement, no Rust counterpart" (`03-KNOWN-BY-DESIGN.md:83`); `docs/CDPROUTER-DESIGN.md:210`. |
| **Amendment-N changelog** | Spec-coverage expansions get an `## <Title> (Amendment N / Phase X)` section in `specs/README.md`, bullet-listing what's now covered with `file:line` grounding. | `specs/README.md:291` "CDP organ trio — full coverage (Amendment 7 / Phase B)". |
| **Epistemic-humility caveat (independence caveat)** | Self-hardening / recall metrics carry an explicit caveat that Claude auditing Claude-authored code is not independent review; metrics are "a competence floor, not a safety proof". Keep the by-design/real-bug *distinction* explicit (`03-KNOWN-BY-DESIGN.md:27` "⚠ Nuance … IS a real bug. Keep the distinction."). | Independence-caveat boxes in `evm-defi-audit/SKILL.md`; `seed-corpus/README.md`. |

---

## 4. Templates (literal fill-in blocks)

Copy the block, replace `<…>`, keep the structure. Each is modeled on a real
doc in the repo (cited).

### 4.1 KNOWN-BY-DESIGN entry
Add under the right `##` heading in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`.
Model: every entry in that file.
```markdown
## <Organ / mechanism>

- **<One-line what-looks-wrong>.** <Why it is intentional — the mechanism, in
  one or two sentences.> → <The explicit "don't flag X" instruction.>
  Source: `<canonical doc or file:line>` (<attributor + date if a ruling>).
- **⚠ Nuance (<this-pass id, e.g. C6>):** <if a nearby thing IS a real bug,
  state it and preserve the distinction so the by-design note doesn't shield
  the bug>.
```

### 4.2 Design / feasibility memo (`docs/<NAME>-DESIGN.md`)
For proposing, deferring, or recording a negative decision **before** code
exists. Model: `docs/CDPROUTER-DESIGN.md`.
```markdown
# <Feature> Feasibility — Design Memo (<Workstream tag if any>)

**Date:** YYYY-MM-DD · **Repo:** membrane-solidity (<branch/worktree>)
**Scope:** <the precise question this memo answers, one sentence>.

**This is a memo only. No `<File>.sol` was written**, because <the ship
condition> is/ isn't met. `<WIP file>` is user WIP and was NOT edited. Any diff
below is a PROPOSAL, not applied.

## Verdict
**<Possible today: YES / PARTIALLY / NO>** — <one-line why>.

| <Action> | <Auth gate> | <Fund direction> | <Delegatable / feasible today?> |
|---|---|---|---|
| … | … | … | … |

## Findings (contract:line evidence)
<Numbered findings, each grounded in `File.sol:line`. Blunt.>

## Proposed minimal diff (PROPOSAL ONLY — not applied)
<Storage / function / require-site changes, each pinned to a line. State
storage-layout risk. Tag PORT-ONLY additions and note the KNOWN-BY-DESIGN
entry they will need.>

## Security considerations
<Numbered. Each risk → mitigation.>

## Recommended sequencing
<Ordered steps. End with the single most important decision for the owner.>
```

### 4.3 Audit finding entry
Add to `audit/artifacts-2026-07/01-FINDINGS.md` under the severity heading.
Model: `01-FINDINGS.md:11` (C1). Status legend is defined at `01-FINDINGS.md:3-5`
(`✔verified` = re-read by synthesizer; `CONFIRMED` = agent-confirmed by direct
reading; `PLAUSIBLE` = mechanism confirmed, exploitability precondition-dependent).
```markdown
### <ID, e.g. C7> [<Critical|Major|Low|Info>] <Title> — <✔verified|CONFIRMED|PLAUSIBLE>
`<File.sol:line-range>`. <Mechanism: what the code does vs. what it should do,
concrete and quantified.> <Attack/failure path in one or two sentences.>
<Test-coverage note if relevant — e.g. "Untested — LE tests mock the queue".>
```
<the exact load-bearing lines, verbatim from source>
```
```
- IDs are permanent. If a finding is withdrawn, mark it `[withdrawn]`; never
  reuse the number.

### 4.4 Mutation-campaign REPORT (`mutation_campaign/<Target>/REPORT.md`)
Model: `mutation_campaign/CdtOracle/REPORT.md`.
```markdown
# Mutation campaign — <Target>.sol

- **Date:** YYYY-MM-DD
- **Mutators:** <AOR + ROR + LOR …>
- **Test scope:** `test/<Target>Kill.t.sol`
- **Runner:** `scripts/mutation-sandbox.sh` (canonical source never mutated)

## Result
| Metric | Value |
|---|---|
| Compiling mutants | <n> |
| Caught (raw, first pass) | <n> |
| **Raw kill rate (first pass)** | **<pct>** |
| Survivors | <n> → <real gaps> real gaps (closed) + <equivalents> equivalents |
| **Post-triage kill rate** | **<killed>/<killable> killable = <pct>** |

## Real-gap survivors — closed by kill tests
| Mutant | Why it survived | Kill test | Confirmed |
|---|---|---|---|
| … | … | … | <surgically confirmed: mutant applied to canonical source, test FAILED, source reverted> |

## Equivalent / unreachable mutants — counted as killed
<For EACH equivalent, give the ARGUMENT (a math/reachability property), not just
"equivalent". E.g. "clamp is order-preserving into a window containing the
median ⇒ median(clamped)==median(raw)".>

## Conclusion
<One paragraph: what depressed the raw rate, what was real, final killable rate,
where the kill tests live.>
```

### 4.5 OPEN_QUESTIONS entry (`specs/OPEN_QUESTIONS.md`)
Model: `OPEN_QUESTIONS.md` §1, §4.
```markdown
## <N>. <Question title — the decision that is unmade>

### Context
<Why this is open. What the current code/spec does. `file:line` grounding.>

### Candidate resolutions
| # | Approach | Pros | Cons |
|---|---|---|---|
| A | … | … | … |

### Decision needed  (or: ### Resolved spec position)
<What the spec assumes until decided — usually "mirrors the code". State it.>

### Decision owner / target
<Who decides, and by when — which invariant/organ-close it gates.>
```
Resolve by recording the decision + moving the invariant skeleton into the
organ `.qnt`; leave the numbered section in place (don't renumber later items).

### 4.6 specs/README Amendment section
```markdown
## <Cluster> — full coverage (Amendment <N> / Phase <X>)

<One-line what this amendment adds.>

**<Organ>** ([`organs/<organ>.qnt`](quint/organs/<organ>.qnt))
- <Bulleted coverage, each grounded in a Rust `file:line`, stating counts
  (ExecuteMsg variants, reply IDs, constants).>
```

---

## 5. Known doc-drift backlog (as of 2026-07-08 — FIX, don't propagate)

If you touch a doc near one of these, fix the drift in the same edit rather than
copying the stale claim forward. All verified against the working tree
2026-07-08.

| # | Drift | Evidence | Fix direction |
|---|---|---|---|
| D-1 | `OPEN_QUESTIONS.md` §1 (onboarding LTV) is **partially superseded**. `AUTONOMOUS_COLLATERAL.md` §1 + `temp_ltv` bootstrap already land a resolution (config bootstrap → Disco once coverage). | `OPEN_QUESTIONS.md:9-60` still frames A–E as open; `AUTONOMOUS_COLLATERAL.md:54,71,76,94-95` implements the bootstrap path. | Mark §1 partially resolved, cite `AUTONOMOUS_COLLATERAL.md §1`; keep the residual `CDP.inv_position_solvent_before_mint` decision noted as still-open if it is. |
| D-2 | `test/invariants/README.md` **undersells the implementation** — says the tests are "empty scaffolds" with "empty" bodies and `// TODO` stubs. | `test/invariants/README.md:6-8,15-27`; but `stack-status.md:68` states handlers are "all wired to the matching `contracts/invariants/<Organ>Invariants.sol` library" and `01-FINDINGS.md` cites real invariant coverage. | Update the README to describe the wired handlers; drop the "empty scaffold" framing for organs that are implemented. |
| D-3 | `stack-status.md` is **stale**: "1585 / 1585 tests passing as of 2026-06-09". Later work reports a larger suite (commit `e1fda69`, 2026-07-06, records 1834 passing across all workstreams). | `stack-status.md:67`; count from commit `e1fda69`. | Re-run `forge test`, update the count + date, don't cite 1585 as current. |
| D-4 | **Stale TODO-log comments in `RevenueDistributor.sol`** — multiple "(TODO log)" refill/escrow comments that may describe pre-rework behavior (the bad-debt waterfall is mid-rework). | `RevenueDistributor.sol:40,61,117,260,267`. | Verify against current handler behavior before trusting; update or remove comments that no longer match. Route verbose-spec impact through **sync-verbose-specs**. |
| D-5 | **Stale TODO in `LiquidationEngine.sol:214`** — "threshold is TODO(remediation) pending a `positionView`". | `LiquidationEngine.sol:214`; a related residual-threshold TODO is described as already resolved at `:400`. | Confirm whether the `positionView` remediation landed; if so, remove the stale marker. |
| D-6 | **`.github/workflows/drift.yml` checks out `membrane-core`'s DEFAULT branch** (no `ref:` pin → resolves to `main`, ~11 months stale), not the canonical `new-age-cdp` tip. Baseline-tree parity is therefore comparing against stale Rust. | `drift.yml:22-26` (checkout Core, no `ref:`). | **Flag it, don't route around it.** This is a change-control item (see **membrane-change-control** / **membrane-run-and-operate**); note it wherever you cite the drift gate as authoritative. |

**Do not** cite `audit/PARITY-README.md`'s "four catastrophic gaps" as current
without re-reading the relevant contract — it is a 2026-05/06 aggregate and at
least one gap (RevenueDistributor tranche routing) was later addressed.

---

## 6. Provenance and maintenance

House-style claims (§3) and the inventory (§1) are stable — the volatile facts
are the numbers, TODOs, and staleness in §5. Re-verify the volatile groups:

| Claim group | Re-verify command (from repo root) |
|---|---|
| Docs-of-record still exist at listed paths | `ls specs/*.md audit/artifacts-2026-07/*.md docs/*.md .claude/skills/formal-verification/references/stack-status.md` |
| Rust source-of-truth tip | in the sibling repo: `git -C /Users/EBmic/membrane-core rev-parse new-age-cdp` (expect `c87c2ff70035603998fdb9d7d77d07b68339d8df` as of 2026-07-08) |
| SPEC_MAP staleness (rows never synced) | `grep -c "c87c2ff70035603998fdb9d7d77d07b68339d8df" specs/SPEC_MAP.md` (each hit = an un-synced row) |
| stack-status test count (D-3) | `forge test 2>&1 | tail -3` — compare the pass count to the `stack-status.md:67` figure |
| RevenueDistributor / LiquidationEngine stale TODOs (D-4, D-5) | `grep -nE "TODO" contracts/RevenueDistributor.sol contracts/LiquidationEngine.sol` |
| invariants README undersell (D-2) | `grep -n "empty scaffold\|Bodies are empty" test/invariants/README.md` (a hit means D-2 is unfixed) |
| drift.yml core-branch pin (D-6) | `grep -nA4 "Checkout (Core)" .github/workflows/drift.yml` — a missing `ref:` line means D-6 is unfixed |
| Amendment log high-water mark | `grep -n "Amendment" specs/README.md | tail -3` |

Line numbers in this skill for the churny contracts (`Cdp.sol`,
`Transmuter.sol`, `LiquidationEngine.sol`, `LtvDisco.sol`,
`RevenueDistributor.sol`) may drift — anchor on the cited function/section
names and re-grep. Doc-header citations (`specs/README.md:22`,
`OPEN_QUESTIONS.md` section numbers) are stable.
