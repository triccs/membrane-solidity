# Mutation campaign — pre-refactor lender allocation-result derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/LenderYieldAllocationLedger.sol:43-51,304-327,417-445,527-574,629-639`
- **Mutants:** eighteen hand-selected, compile-valid negative controls for stored allocation-result mirrors, remainder/carry/borrow arithmetic, overflow-safe product decomposition, stored and emitted origin, funding-domain identity, rich-record invalid-ID guards, and an ABI result-field swap
- **Test scope:** `test/LenderYieldAllocationResultDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-lender-allocation-result-pre.sh:1-252` (guarded unique `/private/tmp` project copy; canonical production source never mutated)
- **Command:** `bash scripts/targeted-mut-lender-allocation-result-pre.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path 'test/LenderYieldAllocationResultDerivationEquivalence.t.sol' -vv`
- **Source SHA-256:** `5a4c4070fdc6f53037365039b2a3be8e1a3e4d19d03e67160ee2c548c27d5df8` before copying, after the baseline, after every mutant, and after the campaign
- **Raw evidence:** `/private/tmp/membrane-lender-allocation-result-pre.egZe0X/mutation-results/LenderAllocationResultDerivationPre`

## Result

| Metric | Value |
|---|---:|
| Baseline | 12/12 passing; 0 failed; 0 skipped |
| Baseline full-width property fuzz | 10,000 runs |
| Compiling mutants | 18 |
| Killed by focused test failures | 18 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **18/18 = 100%** |

The baseline and all eighteen mutant logs record `Compiler run successful`. Each mutant log also records a failed Foundry suite; compilation failures were not counted as kills. The evidence directory contains the byte-identical source copy, the isolated runner and report copies, eighteen one-mutant diffs, eighteen empty setup logs, eighteen mutant logs, the baseline log, `results.tsv`, and `run-meta.txt`.

## Exact mutants and results

| ID | Production seam and exact mutation | Result |
|---|---|---|
| `indexed_native_omits_remainder` | `_appendLot`: initial indexed native uses the full amount instead of subtracting `remainderNative` | KILLED |
| `indexed_native_zero` | stored `AllocationLot.indexedNative` is zero | KILLED |
| `indexed_fraction_zero` | stored `AllocationLot.indexedFraction` is zero | KILLED |
| `indexed_fraction_wrong_modulus` | `mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE)` uses `totalSeconds` as the modulus | KILLED |
| `zero_branch_uses_index_fraction` | zero-residue branch tests retained `indexFraction` instead of the derived product remainder | KILLED |
| `fractional_whole_carry_omitted` | indexed native omits `Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE)` | KILLED |
| `fractional_borrow_omitted` | nonzero fractional residue omits the one-native-unit borrow | KILLED |
| `unallocated_fraction_wrong_complement` | unallocated fraction duplicates `indexedFraction` instead of complementing it | KILLED |
| `unsafe_direct_product` | overflow-safe `mulmod` becomes `(indexFraction * totalSeconds) % ALLOCATION_SCALE` | KILLED |
| `origin_stored_zero` | stored `CompactFundingRecord.originVault` is zero | KILLED |
| `origin_getter_zero` | `fundingRecord` returns zero origin despite stored origin | KILLED |
| `funding_event_origin_zero` | `FundingRecorded` emits zero origin | KILLED |
| `funding_hash_vault_zero` | replay/funding facts hash replaces the bound vault with zero | KILLED |
| `funding_guard_removed` | `fundingRecord` invalid-ID guard is disabled | KILLED |
| `funding_guard_wrong_boundary` | `fundingRecord` checks `>` instead of `>=` | KILLED |
| `lot_guard_removed` | `allocationLot` invalid-ID guard is disabled | KILLED |
| `lot_guard_wrong_boundary` | `allocationLot` checks `>` instead of `>=` | KILLED |
| `allocation_result_field_swap` | stored indexed and unallocated fractional result fields are swapped | KILLED |

## Kill evidence

The arithmetic mutants attack the legacy stored-result calculation at `LenderYieldAllocationLedger.sol:535-570`. The proof reconstructs the same four result fields from only `amountNative`, `totalShareSeconds`, and retained `indexFraction` at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:773-787`, then compares the complete rich result at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:713-745`. The fixed zero/full-width matrix and 10,000-run fuzz property cover the full `uint256` domain at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:552-615`. The unsafe direct-product mutant compiled but reverted on a full-width product, so the kill is runtime evidence rather than a compiler rejection.

The stored-origin, getter-origin, emitted-origin, and funding-hash mutants attack `LenderYieldAllocationLedger.sol:304-327,417-431,629-635`. The two-vault discriminator proves that identical liability, settlement, consumption, and amount facts remain separated by immutable vault identity at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:374-402`; the rich record, event data, and funding facts hash are independently checked at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:689-710,869-887`.

The invalid-ID mutants attack the externally visible guards at `LenderYieldAllocationLedger.sol:417-445`. Both the removed and strict-greater-than variants compiled and returned an expanded zero record at `id == count`; `test_InvalidRichRecordIdsRevertBeforeExpansion` requires the exact custom error before expansion at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:290-295`.

The raw ABI discriminator makes all fourteen allocation-lot words and all nine funding-record words pairwise distinct before checking exact returndata at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:190-288`. That control killed the result-field swap as a field-placement failure, independently of aggregate conservation.

The runner requires the frozen source hash and eleven exact source-shape anchors before copying, applies each mutation exactly once, saves a unified diff, restores the copied original between mutants, and rechecks the canonical hash after every result (`scripts/targeted-mut-lender-allocation-result-pre.sh:13-62,87-165`). The final canonical source, saved original, and restored sandbox target all reproduce `5a4c4070fdc6f53037365039b2a3be8e1a3e4d19d03e67160ee2c548c27d5df8`.

## Scope

This is a focused pre-edit negative-control campaign for the proposed allocation-result/origin derivation refactor. It proves the frozen characterization suite rejects plausible faults before the five stored mirrors are removed. It is not a whole-file Slither AOR/ROR/LOR campaign and does not approve any subsequent production edit by itself.
