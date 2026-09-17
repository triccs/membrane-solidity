# P3 — P1 fixups + D15 deferred LiqQueue settlement

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, cut from `7911dfa5`. Tip at session
start: `9430bae6`.

Baseline for gas: `gas-audit/results/membrane-isolate-P2-D4.json` (the latest
proposal snapshot; D3+D4 applied). The `--isolate` snapshot is ALREADY net of
EIP-3529 refunds.

## Status

| item | code | build/sizes | suites | gas | deploy sims | commit |
|---|---|---|---|---|---|---|
| A (P1 fixups) | done | pending | pending | n/a | pending | — |
| D15 oracle harness | pending | — | — | — | — | — |
| D15 LiqQueue | pending | — | — | — | — | — |

## PART A — P1 refuter fixups (one commit)

1. **`LiquidationEngine` constructor cap guard.** `contracts/LiquidationEngine.sol`
   constructor now checks `MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE` and
   `DEBT_MINIMUM` against `type(uint96).max` before the narrowing casts, the same
   `ConfigValueAboveCap` check `setResidualDustValue` / `setLiqDebtMinimum` use.
   Both constants are compile-time (1e18 / 100e18), so solc folds the comparisons
   away — expected size delta 0, expected gas delta 0.
2. **Seed corpus `CDP-C-6` re-anchored.** `audit/seed-corpus/manifest.jsonl`:
   anchor `// [STEP 4: stage the propagation, call engine]` (deleted by D2) →
   `// [STEP 4.5: F1 — settle from the engine's reported result.` (exists exactly
   once in `contracts/Cdp.sol`). Mutation re-pointed from the deleted
   `repayPropagation` write to the STEP 4.5 result handling
   (`_applyPartialLiquidation` / `_closePositionFully`). `validation` flipped from
   `pending` to `confirmed` — the debt/ledger update IS CDP-side. Schema, rubric,
   severity and class unchanged.
3. **D1 leftovers deleted.** `contracts/invariants/LiquidationEngineInvariants.sol`:
   `inv_stats_capped` + `Config.stats_cap` + the classification comment line.
   `test/invariants/LiquidationEngineInvariants.t.sol`: the three
   `test_inv_stats_capped_*` literal-fed unit tests and the `c.stats_cap = 500`
   line in `_liveConfig`.
   **LEFT IN PLACE, with reason:** `contracts/invariants/Invariants.sol:72`
   `InvariantId.LE_stats_capped`. It is an enum entry in the global ID registry
   with zero callers anywhere in `contracts/ test/ script/ tools/ scripts/`;
   deleting it renumbers every subsequent `InvariantId`, which is a
   cross-organ change unrelated to D1. `specs/SPEC_MAP.md`'s `LE.inv_stats_capped`
   row maps Quint→Rust (both still have it) and is likewise untouched.
   Docs synced: `test/invariants/README.md` (divergence note),
   `specs/verbose/01-credit-core.md` (invariant table row + participates-in list
   + the PORT DIVERGENCE paragraph).

## PART B — D15 notes

(filled in as the work proceeds)
