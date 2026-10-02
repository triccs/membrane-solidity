# Mutation campaign — E1 live derivation and conservation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/PositionCarryExposureLedger.sol:154-220`
- **Mutants:** targeted AOR (`-` → `+`) and original-operand-only replacements for five live getters; self-consistent zero-tuple replacements for five public conservation views
- **Test scope:** `test/PositionCarryExposure*.t.sol`
- **Runner:** `scripts/targeted-mut-e1-live-derivation.sh` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `bash scripts/targeted-mut-e1-live-derivation.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path 'test/PositionCarryExposure*.t.sol' -vv`
- **Source SHA-256:** `029ff4605a28b6e7881536ea8301e3a42f70f89bfc8ca859eb851571c1b5f8ab` before and after the run
- **Parent-run raw evidence:** `/private/tmp/membrane-e1-live-derivation.SmK0Ks/mutation-results/E1LiveDerivation`

## Result

| Metric | Value |
|---|---:|
| Baseline | 24/24 passing; 0 failed; 0 skipped |
| Compiling mutants | 15 |
| Killed by test failures | 15 |
| Survived | 0 |
| Setup / runner errors | 0 |
| **Targeted kill rate** | **15/15 = 100%** |

This is a focused negative-control campaign for the five live-derivation expressions and five conservation-scope views. It is not a whole-file Slither AOR/ROR/LOR campaign.

## Exact mutants and results

Each anchor was required to occur exactly once. The sandbox target was restored from its copied original before every mutant.

| ID | Exact diff | Result |
|---|---|---|
| `increment_sub_to_add` | `facts.originalExposure - facts.retiredExposure` → `facts.originalExposure + facts.retiredExposure` | KILLED |
| `increment_original_only` | `facts.originalExposure - facts.retiredExposure` → `facts.originalExposure` | KILLED |
| `position_vault_sub_to_add` | `originalByPositionVault[positionId][sourceVault] - retiredByPositionVault[positionId][sourceVault]` → `originalByPositionVault[positionId][sourceVault] + retiredByPositionVault[positionId][sourceVault]` | KILLED |
| `position_vault_original_only` | `originalByPositionVault[positionId][sourceVault] - retiredByPositionVault[positionId][sourceVault]` → `originalByPositionVault[positionId][sourceVault]` | KILLED |
| `position_sub_to_add` | `originalByPosition[positionId] - retiredByPosition[positionId]` → `originalByPosition[positionId] + retiredByPosition[positionId]` | KILLED |
| `position_original_only` | `originalByPosition[positionId] - retiredByPosition[positionId]` → `originalByPosition[positionId]` | KILLED |
| `vault_sub_to_add` | `originalByVault[sourceVault] - retiredByVault[sourceVault]` → `originalByVault[sourceVault] + retiredByVault[sourceVault]` | KILLED |
| `vault_original_only` | `originalByVault[sourceVault] - retiredByVault[sourceVault]` → `originalByVault[sourceVault]` | KILLED |
| `total_sub_to_add` | `totalOriginalExposure - totalRetiredExposure` → `totalOriginalExposure + totalRetiredExposure` | KILLED |
| `total_original_only` | `totalOriginalExposure - totalRetiredExposure` → `totalOriginalExposure` | KILLED |
| `increment_conservation_zero` | `_conservation(facts.originalExposure, facts.retiredExposure)` → `_conservation(0, 0)` | KILLED |
| `position_vault_conservation_zero` | `_conservation(originalByPositionVault[positionId][sourceVault], retiredByPositionVault[positionId][sourceVault])` → `_conservation(0, 0)` | KILLED |
| `position_conservation_zero` | `_conservation(originalByPosition[positionId], retiredByPosition[positionId])` → `_conservation(0, 0)` | KILLED |
| `vault_conservation_zero` | `_conservation(originalByVault[sourceVault], retiredByVault[sourceVault])` → `_conservation(0, 0)` | KILLED |
| `global_conservation_zero` | `_conservation(totalOriginalExposure, totalRetiredExposure)` → `_conservation(0, 0)` | KILLED |

## Kill evidence

All fifteen mutants compiled and reached the focused tests; none was counted as killed by a compilation failure. Every mutant failed `testFuzz_AllFiveDerivedViewsMatchLegacyMirrorsAfterEveryMutation`, which checks the five live and five conservation views after each increment and recovery (`test/PositionCarryExposureDerivationEquivalence.t.sol:147-174`).

The ten live-getter mutants also failed the deterministic clear-cycle and near-maximum controls (`test/PositionCarryExposureDerivationEquivalence.t.sol:176-220`): addition reported `200` instead of `0` for a cleared getter or overflowed near `uint256.max`; original-only reported `100` instead of `0` and `type(uint256).max` instead of `1`.

Each conservation mutant returned `(0, 0, 0, true)`, a self-consistent tuple that a boolean-only check would accept. Every one failed `test_ConservationViewsCannotSwapScopesOrZeroDerivedFields` with an exact field mismatch such as `0 != 100`; that test pins distinct positive values at increment, position-vault, position, vault, and global scope (`test/PositionCarryExposureDerivationEquivalence.t.sol:276-307`).

The original focused suite was green before mutation: 6/6 derivation-equivalence tests plus 18/18 ledger tests. The final runner summary was `KILLED=15 SURVIVED=0 ERRORS=0`, and its canonical hash guard confirmed the source remained byte-identical throughout.

## Conclusion

The focused suite kills both live-expression fault classes and self-consistent false conservation tuples at increment, position-vault, position, vault, and global scope. There are no survivors or equivalent/unreachable classifications in this fifteen-mutant set.
