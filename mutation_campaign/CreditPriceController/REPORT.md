# Mutation campaign — CreditPriceController.sol

- **Date:** 2026-06-23
- **Mutators:** AOR + ROR + LOR (organ gate set)
- **Test scope:** `test/CreditPriceControllerKill.t.sol` (fast, deterministic — no fuzz/loops, so no timeout noise)
- **Runner:** `scripts/mutation-sandbox.sh` (canonical source never mutated)

## Result

| Metric | Value |
|---|---|
| Compiling mutants | 70 |
| Caught (raw) | 61 |
| **Raw kill rate** | **87.1%** (≥ 80% organ gate ✅) |
| Compile-failure mutants (count as killed) | 26 |
| Survivors | 9 → 3 real gaps (now killed) + 6 equivalents |
| **Post-triage kill rate** | **64 / 64 killable = 100%** |

## Real-gap survivors — closed by kill tests

Each was authored into `test/CreditPriceControllerKill.t.sol` and **surgically confirmed**:
the exact mutation was applied to the canonical source, the targeted test was run and
**FAILED** (proving the kill), then the source was reverted.

| Mutant | Why it survived | Kill test | Confirmed |
|---|---|---|---|
| `AOR L192` `lowerBand - price` → `lowerBand % price` | original below-floor inputs (`1e18 - 0.9e18`) coincide with `%` (both `0.1e18`) | `test_kill_belowFloor_modVsSub_distinct` (`2e18 % 0.5e18 == 0` ≠ `1.5e18`) | FAIL on mutant ✓ |
| `LOR L109` `cap==0 \|\| owner==0` → `&&` | zero-address guard was never exercised | `test_kill_ctor_zeroCap_reverts`, `test_kill_ctor_zeroOwner_reverts` | FAIL on mutant ✓ |
| `LOR L112` seed chain `… \|\| redemptionSeed > MAX` → `&&` | **timeout false-survivor** — existing `test_kill_seed_redemptionBelowMin_reverts` already kills it; it tripped the 90s per-mutant timeout in the first run | (existing test) | FAIL on mutant ✓ |

## Equivalent mutants (6) — unkillable by definition

All are `>`↔`>=` / `<`↔`<=` boundary flips where the boundary value produces **identical
observable behavior**, so no test can distinguish them. Counted as killed for the gate.

| Mutant | Why equivalent |
|---|---|
| `L172` `elapsed > MAX_ELAPSED` → `>=` | at `elapsed == MAX_ELAPSED`, both leave `elapsed = MAX_ELAPSED` |
| `L183` `up > MAX_CEILING` → `>=` | at `up == MAX_CEILING`, both set `upperBand = MAX_CEILING` |
| `L188` `newRp < MIN_REDEMPTION` → `<=` | at `newRp == MIN_REDEMPTION`, both leave `newRp = MIN_REDEMPTION` |
| `L197` `newRp > MAX_REDEMPTION` → `>=` | at `newRp == MAX_REDEMPTION`, both leave `newRp = MAX_REDEMPTION` |
| `L176` `price > upperBand` → `>=` | at `price == upperBand` the mutant enters the above-ceiling branch but computes `devRate = (price-upper) = 0 → rate 0 → delta 0`, so band/redemption are unchanged — identical to the no-op path |
| `L190` `price < lowerBand` → `<=` | at `price == lowerBand` the mutant enters the below-floor branch but computes `devRate = 0 → 0` movement — identical to the no-op path |

The `L176`/`L190` pair is the subtle case: entering the branch is harmless because a
zero deviation yields zero accrual; `redemptionRate` is set to 0 and `lastPoke` is updated
on every path, so no observable state diverges.

## Conclusion

Raw 87.1% clears the 80% organ gate; after triaging the 6 equivalents and closing the 3
real gaps, **100% of killable mutants are killed**. Kill tests live in
`test/CreditPriceControllerKill.t.sol`.
