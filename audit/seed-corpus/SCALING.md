# Scaling the seed corpus to all 13 contracts

This corpus ships with **Cdp fully seeded** (7 Critical + 3 Major, the highest-value
"liquidation-criticals" class) as the worked reference. The remaining 12 findings files in
`audit/` are a known, finite backlog. This doc is the repeatable procedure to convert each.

## Source inventory (findings files → seeds owed)

| Findings file | Status |
|---|---|
| `Cdp-findings.md` | ✅ 10 seeds (7C/3M) — reference set, CDP-C-1 fully verified |
| `Transmuter-findings.md` | ⬜ pending |
| `LiqQueue-findings.md` | ⬜ pending |
| `LiquidationEngine-findings.md` | ⬜ pending |
| `LtvDisco-findings.md` | ⬜ pending |
| `RevenueDistributor-findings.md` | ⬜ pending |
| `Auction-findings.md` | ⬜ pending |
| `Oracle-findings.md` | ⬜ pending |
| `TwalOracle-findings.md` | ⬜ pending |
| `PointsSystem-findings.md` | ⬜ pending |
| `M1-*-reaudit.md` (×3) | ⬜ pending — newer findings; mine for any not already covered |

Target: every **Critical and Major** finding becomes a seed. Minor/Informational are optional
(low recall value, high false-positive noise). Prioritize the `missing-asset-transfer` and
`caller-supplied-oracle-input` classes — they're the systemic port bugs and the launch risk.

## Per-finding conversion recipe (the same shape every time)

For each `### <ID> — <title> (<Severity>)` block in a findings file:

1. **Confirm it's fixed in current source.** Grep the contract for the fix marker
   (`// Audit <ID> fix`, `// [STEP n: ...]`, or the function named in the finding). If the bug is
   *still present*, it's not a seed — it's an open finding; raise it, don't seed it.
2. **Find a stable anchor** — a comment/marker near the fix that survives line drift (the codebase
   uses `// [STEP n]` and `// Audit <ID>` markers consistently — prefer those over line numbers).
3. **Write the mutation as a re-injection recipe** — the minimal edit that recreates the original
   bug. Most are "delete the STEP block that the fix added." Signature-level fixes
   (caller-supplied prices/elapsed) re-add the bad parameter.
4. **Write the property** (what the fix guarantees) and **exploit** (the concrete loss).
5. **Write the rubric** — `must_mention` keywords a blind auditor must hit, `severity_floor`,
   `class_match` from the §5 vocabulary.
6. **Append one JSONL line** to `manifest.jsonl`. Add a `<ID>.recipe.md` only for the few that
   need a worked diff (most don't — the manifest line is enough).
7. **Validate** in a sandbox (README §7): apply, `forge build`, and confirm the test suite (or a
   PoC) kills it. If it compiles-and-passes-all-tests, it's an **equivalent mutant** or a
   **test-suite gap** — mark `"equivalent": true` (excluded from recall) and note the gap (that's
   itself an L7 finding).

## Fanning it out (optional, opt-in)

Conversion is embarrassingly parallel — one finding file per agent. When you want to do it in bulk,
run a workflow that, per findings file, spawns an agent to (a) read the file, (b) cross-check each
Critical/Major against current source, (c) emit manifest JSONL lines + flag any still-unfixed
findings. Because each agent writes a disjoint slice of seeds, there's no contention. Validation
(sandbox build per seed) reuses the `audit-recall` workflow's mutate stage.

> This is multi-agent orchestration — it only runs when you explicitly opt into a workflow.
> Until then, convert files one at a time with the recipe above; it's ~10 minutes per file.

## Definition of done (launch gate)

- Every Critical/Major finding across all 13 files has a manifest seed (or a documented
  equivalent/still-open status).
- `audit-recall` campaign: **Critical recall = 100%, Major ≥ 90%, precision ≥ 0.7** on clean
  controls.
- Every recall miss has produced a new `## Debug finds` pattern in `evm-defi-audit/SKILL.md`
  (the self-hardening edge actually closed, not just measured).
