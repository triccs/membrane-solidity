# Mutation campaign — pre-refactor lender split derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/LenderYieldAllocationLedger.sol:176-296`
- **Mutants:** fifteen hand-selected, compile-valid negative controls for the stored 80/20 liability split, cumulative-prefix funding split, replay fields, aggregate mirrors, cumulative liability funding, and exact-fill boundary
- **Test scope:** `test/LenderYieldAllocationDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-lender-split-pre.sh` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `bash scripts/targeted-mut-lender-split-pre.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path 'test/LenderYieldAllocationDerivationEquivalence.t.sol' -vv`
- **Source SHA-256:** `aa7706e37ff124b251b84d3c7aaf8ab6705e3ae164a8ae99592d1b28275ed283` before and after the run
- **Raw evidence:** `/private/tmp/membrane-lender-split-pre.zvELop/mutation-results/LenderSplitDerivationPre`

## Result

| Metric | Value |
|---|---:|
| Baseline | 9/9 passing; 0 failed; 0 skipped |
| Compiling mutants | 15 |
| Killed by test failures | 15 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **15/15 = 100%** |

Every mutant log contains `Compiler run successful`; compilation failures were not counted as kills. Each mutant changed one exact anchor that was required to occur once, and every saved diff contains one removed and one added source line.

## Exact mutants and results

| ID | Exact diff | Result |
|---|---|---|
| `due_ratio_79` | `Math.mulDiv(totalDue, 80, 100)` → `Math.mulDiv(totalDue, 79, 100)` | KILLED |
| `due_complement_self` | `uint256 seniorDue = totalDue - juniorDue` → `uint256 seniorDue = juniorDue` | KILLED |
| `fund_ratio_79` | `Math.mulDiv(cumulative, 80, 100)` → `Math.mulDiv(cumulative, 79, 100)` | KILLED |
| `fund_per_installment` | `Math.mulDiv(cumulative, 80, 100)` → `facts.juniorFunded + Math.mulDiv(amountNative, 80, 100)` | KILLED |
| `senior_target_installment` | `cumulative - juniorTarget` → `amountNative - juniorTarget` | KILLED |
| `junior_delta_absolute` | `juniorTarget - facts.juniorFunded` → `juniorTarget` | KILLED |
| `senior_delta_wrong_prefix` | `seniorTarget - facts.seniorFunded` → `seniorTarget - facts.juniorFunded` | KILLED |
| `replay_cumulative_original_amount` | `priorLiability.fundedNative` → `prior.amountNative` | KILLED |
| `replay_junior_current_original_delta` | `priorLiability.juniorFunded` → `prior.juniorDelta` | KILLED |
| `replay_senior_delta_swapped` | `prior.seniorDelta` → `prior.juniorDelta` | KILLED |
| `liability_global_junior_uses_senior` | `totalJuniorDue += juniorDue` → `totalJuniorDue += seniorDue` | KILLED |
| `fund_global_total_adds_prefix` | `totalFundedNative += amountNative` → `totalFundedNative += preview.cumulativeFundedAfter` | KILLED |
| `fund_global_junior_uses_senior` | `totalJuniorFunded += preview.juniorDelta` → `totalJuniorFunded += preview.seniorDelta` | KILLED |
| `liability_funded_last_installment` | `facts.fundedNative = preview.cumulativeFundedAfter` → `facts.fundedNative = amountNative` | KILLED |
| `overfund_rejects_exact_fill` | `amountNative > outstanding` → `amountNative >= outstanding` | KILLED |

## Kill evidence

The 80/20 ratio, complement, cumulative-prefix, delta, per-liability funded-state, and global-total mutants failed the independent compact-oracle comparisons. The deterministic residue, D1/D2/D4, global rerounding, distribution, maximum-value, and rollback cases provide concrete small-value and boundary controls, while `testFuzz_RandomThreeToThirtyTwoPartitionsMatchEveryCompactPrefix` ran 10,000 baseline cases over three to thirty-two installments.

All three replay mutants compiled and failed only `test_EarlyInstallmentReplayAfterLaterFundingUsesCurrentTotalsAndOriginalDelta`, after the full 10,000-run fuzz test remained green. This isolates the replay oracle: it requires current cumulative totals together with the original installment deltas after later funding.

`overfund_rejects_exact_fill` compiled and reverted on valid exact fills, including the one-unit, five-unit, fuzz-partition, and `type(uint256).max` controls. Its failures are test assertions against changed runtime behavior, not compiler rejection.

The runner restored the copied original before every mutation and after the final mutant, checked the canonical source hash after the baseline and every result, and exited with `KILLED=15 SURVIVED=0 ERRORS=0`. A separate post-run hash check reproduced the original SHA-256, and no `forge` or `solc` process remained active.

## Scope

This is a focused negative-control campaign for the exact pre-refactor stored-split expressions and their independent derivation-equivalence oracle. It is not a whole-file Slither AOR/ROR/LOR campaign and does not approve the planned production refactor by itself.
