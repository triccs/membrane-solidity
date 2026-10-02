# Mutation campaign — post-refactor lender split derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/LenderYieldAllocationLedger.sol:193-205,225-260,290-314,398-439,597-613`
- **Mutants:** nineteen hand-selected, compile-valid negative controls for rich liability views, the shared 80/20 derivation seam, historical cumulative-prefix funding records, replay deltas, derived senior globals, `firstLotId`/`NO_LOT` shapes, retained junior aggregates, and the exact-fill boundary
- **Test scope:** `test/LenderYieldAllocationDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-lender-split-post.sh:1-283` (unique `/private/tmp` project copy; canonical production source never mutated)
- **Command:** `bash scripts/targeted-mut-lender-split-post.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path 'test/LenderYieldAllocationDerivationEquivalence.t.sol' -vv`
- **Source SHA-256:** `5a4c4070fdc6f53037365039b2a3be8e1a3e4d19d03e67160ee2c548c27d5df8` before the baseline, before and after every mutant, and after the campaign
- **Raw evidence:** `/private/tmp/membrane-lender-split-post.gbAsix/mutation-results/LenderSplitDerivationPost`

## Result

| Metric | Value |
|---|---:|
| Baseline | 10/10 passing; 0 failed; 0 skipped |
| Baseline property fuzz | 10,000 runs |
| Compiling mutants | 19 |
| Killed by test failures | 19 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **19/19 = 100%** |

The baseline log records `Compiler run successful`, the randomized three-to-thirty-two-partition property at 10,000 runs, and exactly 10 passing tests. All nineteen mutant logs independently record `Compiler run successful` and a failed Foundry suite. Compilation failures were not counted as kills. The evidence directory contains nineteen setup logs with zero bytes, nineteen one-hunk diffs, nineteen mutant logs, `results.tsv`, `run-meta.txt`, the baseline log, and the byte-identical original source.

## Exact mutants and results

| ID | Production seam and exact mutation | Result |
|---|---|---|
| `liability_due_ratio_79` | `liability`: `_split(totalDue)` → direct `79/100` junior plus residual senior | KILLED |
| `liability_due_wrong_complement` | `liability`: residual senior → duplicate junior value | KILLED |
| `liability_funded_wrong_prefix` | `liability`: funded split uses `totalDue` instead of `fundedNative` | KILLED |
| `split_seam_ratio_79` | `_split`: `Math.mulDiv(amount, 80, 100)` → `Math.mulDiv(amount, 79, 100)` | KILLED |
| `funding_previous_prefix_omitted` | `_fundingSplit`: historical prefix `cumulativeFundedAfter - amountNative` → zero | KILLED |
| `funding_per_installment_split` | `_fundingSplit`: cumulative-prefix delta → independent `80/100` installment rounding | KILLED |
| `replay_current_prefix_as_delta` | `preflightFunding` replay: historical junior/senior deltas → current cumulative junior/senior totals | KILLED |
| `senior_due_addition` | `totalSeniorDue`: total minus retained junior → total plus retained junior | KILLED |
| `senior_due_reversal` | `totalSeniorDue`: `total - junior` → `junior - total` | KILLED |
| `senior_funded_addition` | `totalSeniorFunded`: total minus retained junior → total plus retained junior | KILLED |
| `senior_funded_reversal` | `totalSeniorFunded`: `total - junior` → `junior - total` | KILLED |
| `senior_funded_wrong_junior_root` | `totalSeniorFunded`: subtract `totalJuniorFunded` → subtract `totalJuniorDue` | KILLED |
| `first_lot_id_off_by_one` | `recordFunding`: `firstLotId = lotCount` → `lotCount + 1` | KILLED |
| `junior_no_lot_shape_inverted` | `_fundingSplit`: invert junior zero-delta `NO_LOT` shape | KILLED |
| `senior_no_lot_shape_inverted` | `_fundingSplit`: invert senior zero-delta `NO_LOT` shape | KILLED |
| `senior_lot_offset_omitted` | `_fundingSplit`: senior lot always uses `firstLotId`, omitting the junior-lot offset | KILLED |
| `retained_junior_funded_update_omitted` | `recordFunding`: `totalJuniorFunded += juniorDelta` → no-op | KILLED |
| `retained_junior_due_update_omitted` | `recordLiability`: `totalJuniorDue += juniorDue` → no-op | KILLED |
| `exact_fill_guard_gte` | `amountNative > outstanding` → `amountNative >= outstanding` | KILLED |

## Kill evidence

The rich-view mutants attack the compact-to-rich derivations at `LenderYieldAllocationLedger.sol:398-414`; the shared ratio mutant attacks `_split` itself at `LenderYieldAllocationLedger.sol:597-600`. The independent compact oracle checks each returned field at `test/LenderYieldAllocationDerivationEquivalence.t.sol:615-629` and rejects global rerounding with the one-plus-four residue counterexample at `test/LenderYieldAllocationDerivationEquivalence.t.sol:171-187`.

The funding-record mutants attack historical prefix and per-installment reconstruction at `LenderYieldAllocationLedger.sol:602-613`. The oracle derives the same values without storing a per-installment split at `test/LenderYieldAllocationDerivationEquivalence.t.sol:632-653,737-741`. The replay mutant separately attacks the rule that replay exposes current cumulative totals but preserves the original funding record's historical delta at `LenderYieldAllocationLedger.sol:225-245`; asymmetric senior-only, junior-only, both-lot, and later-funding cases isolate that behavior at `test/LenderYieldAllocationDerivationEquivalence.t.sol:190-212`.

The derived-senior and retained-junior mutants attack `LenderYieldAllocationLedger.sol:193-205,300-302,434-439`. Per-liability floor rounding is deliberately retained in junior aggregates, so the global senior values must be complements of those aggregates rather than a fresh split of global totals. The oracle checks both getters and the full conservation tuple at `test/LenderYieldAllocationDerivationEquivalence.t.sol:705-734`.

The lot-shape mutants attack the compact `firstLotId` stored at `LenderYieldAllocationLedger.sol:290-314` and the derived `NO_LOT`/offset rules at `LenderYieldAllocationLedger.sol:612-613`. The D1/D2/D4 controls exercise senior-only, junior-only, and exact-fill shapes at `test/LenderYieldAllocationDerivationEquivalence.t.sol:138-168`; the asymmetric replay case exercises both-lot offsets. `exact_fill_guard_gte` compiled and failed valid exact fills through `LenderYieldAllocationLedger.sol:249-250`, including the 10,000-run fragmented-funding property at `test/LenderYieldAllocationDerivationEquivalence.t.sol:372-402`.

The runner applies every exact anchor once inside the copied project, saves its diff, restores the copied original before the next mutant, and checks the canonical SHA-256 before and after every mutant (`scripts/targeted-mut-lender-split-post.sh:136-177`). The final canonical, saved-original, and restored-sandbox hashes all equal `5a4c4070fdc6f53037365039b2a3be8e1a3e4d19d03e67160ee2c548c27d5df8`.

## Scope

This is a focused negative-control campaign for the exact post-refactor derivation seams and the independent compact-oracle proof. It is not a whole-file Slither AOR/ROR/LOR campaign and does not establish unrelated `LenderYieldAllocationLedger` behavior.
