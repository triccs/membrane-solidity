# Mutation campaign — post-refactor lender allocation-result derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/LenderYieldAllocationLedger.sol:43-63,79-85,316-338,428-474,564-631,670-675`
- **Mutants:** twenty-two hand-selected, compile-valid negative controls for the new allocation-result derivation, retained index basis, rich tuple placement, immutable-vault origin reconstruction, emitted origin, funding-hash domain separation, and invalid rich-record IDs
- **Test scope:** `test/LenderYieldAllocationResultDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-lender-allocation-result-post.sh` (source-hash/source-shape guarded, unique `/private/tmp` project copy, serial and offline)
- **Command:** `bash scripts/targeted-mut-lender-allocation-result-post.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path test/LenderYieldAllocationResultDerivationEquivalence.t.sol -vv`
- **Production source SHA-256:** `f43f6b8f24a66e0db776be86862ea10e44dd045c1a1ec669e8df4f4432b5258d`
- **Runner SHA-256:** `9077fc43e390d01ca6ff455a0714696a43dd8506fee62521aebc0ecdea5530a2`
- **Parent-run raw evidence:** `/private/tmp/membrane-lender-allocation-result-post.zgo4YI/mutation-results/LenderAllocationResultDerivationPost`
- **Results SHA-256:** `a2b9260ec916a98252cd415e351cb860381c3ef4e93fe7b9e95f33308d55e72a`
- **Run metadata SHA-256:** `5cd6d283b291c90f1cb289a9de57703dccd11d4222e47ebe1c612c56cebdd96c`
- **Structural-gate SHA-256:** `576ec820debc65db84939d891f85cd29259a1ac34146666668dff7b33ccf826f`

## Result

| Metric | Value |
|---|---:|
| Structural storage/source gate | PASS |
| Baseline | 12/12 passing; 0 failed; 0 skipped |
| Baseline full-width property fuzz | 10,000 runs |
| Compiling mutants | 22 |
| Killed by focused test failures | 22 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **22/22 = 100%** |

The structural result is a separate prerequisite and is not counted as a mutation kill. The baseline and all twenty-two mutant logs contain `Compiler run successful`; every mutant then records a failed Foundry suite. Compilation failures, timeouts, setup failures, and runner failures were not accepted as kills. All twenty-two setup logs are empty, and the completed-run evidence directory contains twenty-two one-mutant diffs, twenty-two mutant logs, the baseline log, the byte-identical saved original, the restored sandbox source, `structural-gate.txt`, `results.tsv`, and `run-meta.txt`.

The parent rerun contains the runner and the report version supplied to that
run. Their hashes are recorded in `run-meta.txt` only after the structural,
baseline, 22/22-kill, zero-survivor, and zero-error gates pass. The report
snapshot hash is `f699008331be5bfe7ff9772d89e000cc92b7257bc3acca99dc9fc6253dddc60f`;
this checked-in report adds only the resulting parent-run evidence pointers.
A failed or incomplete run does not publish either snapshot.

The saved original, restored sandbox target, and canonical production target all hash to `f43f6b8f24a66e0db776be86862ea10e44dd045c1a1ec669e8df4f4432b5258d` after the campaign.

## Structural conformance gate

The runner parses balanced Solidity bodies rather than relying on whole-file keyword absence. It proves all of the following before copying or compiling:

- `CompactFundingRecord` contains no `originVault` field.
- `CompactAllocationLot` contains none of `indexedNative`, `indexedFraction`, `unallocatedNative`, or `unallocatedFraction`.
- `_lots` is exactly a `CompactAllocationLot` mapping and no `AllocationLot` storage mapping remains.
- Neither `_appendLot` nor `_allocationResults` contains `indexFraction * totalSeconds` or its reversed direct-product shape.
- The expected post-edit derivation, reconstruction, event, hash, guard, and retained-index anchors each have their required exact cardinality.

The compact structs and `_lots` layout are at `LenderYieldAllocationLedger.sol:43-63,79-85`. The overflow-safe write-time and getter-time computations are at `LenderYieldAllocationLedger.sol:564-590,617-631`.

## Exact mutants and results

| ID | Production seam and exact mutation | Result |
|---|---|---|
| `indexed_native_omits_remainder` | `_allocationResults` starts from the full amount and omits remainder subtraction | KILLED |
| `indexed_native_wrong_remainder` | `_allocationResults` subtracts `amountNative % ALLOCATION_SCALE` instead of `amountNative % totalSeconds` | KILLED |
| `fractional_whole_carry_omitted` | derived indexed native omits the `Math.mulDiv` whole carry | KILLED |
| `fractional_whole_carry_wrong_basis` | fractional whole carry divides by `totalSeconds` instead of `ALLOCATION_SCALE` | KILLED |
| `indexed_fraction_zero` | derived `indexedFraction` is zeroed | KILLED |
| `indexed_fraction_wrong_modulus` | `mulmod` uses `totalSeconds` as its modulus | KILLED |
| `zero_branch_wrong_predicate` | zero branch tests retained `indexFraction` rather than the derived product residue | KILLED |
| `fractional_native_borrow_omitted` | nonzero fractional residue omits the one-native-unit borrow | KILLED |
| `unallocated_fraction_wrong_complement` | unallocated fraction duplicates indexed fraction instead of complementing it | KILLED |
| `unsafe_direct_multiplication` | overflow-safe `mulmod` becomes `(indexFraction * totalSeconds) % ALLOCATION_SCALE` | KILLED |
| `allocation_result_tuple_field_swap` | `allocationLot` swaps the returned indexed and unallocated native fields | KILLED |
| `allocation_result_wrong_basis_argument` | `allocationLot` passes `amountNative` as the result-derivation denominator | KILLED |
| `funding_origin_reconstruction_zero` | `fundingRecord` reconstructs zero instead of the immutable vault | KILLED |
| `funding_event_origin_zero` | `FundingRecorded` emits zero instead of the immutable vault | KILLED |
| `funding_hash_vault_domain_zero` | `_fundingHash` replaces the immutable vault domain with zero | KILLED |
| `funding_guard_removed` | `fundingRecord` invalid-ID guard is disabled | KILLED |
| `funding_guard_wrong_boundary` | `fundingRecord` checks `>` instead of `>=` | KILLED |
| `lot_guard_removed` | `allocationLot` invalid-ID guard is disabled | KILLED |
| `lot_guard_wrong_boundary` | `allocationLot` checks `>` instead of `>=` | KILLED |
| `retained_index_whole_write_wrong` | compact storage writes `indexFraction` into `indexWhole` | KILLED |
| `retained_index_fraction_write_zero` | compact storage writes zero into `indexFraction` | KILLED |
| `retained_index_whole_getter_wrong` | rich getter returns the retained fractional index as `indexWhole` | KILLED |

## Kill evidence

The result-arithmetic mutants attack `_allocationResults` at `LenderYieldAllocationLedger.sol:617-631`. The independent oracle reconstructs the four rich fields at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:773-787`, while the fixed full-width matrix and the 10,000-run full-width stored-lot property exercise zero, residue, maximum-width, and live storage paths at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:552-588`. The unsafe direct-product mutant compiled successfully and was killed by a runtime arithmetic failure on a full-width case.

The tuple, wrong-basis, and retained-index mutants attack compact storage and expansion at `LenderYieldAllocationLedger.sol:580-590,453-473`. The oracle independently reads the history denominator, checks both retained index terms, expands all fourteen rich lot fields, and compares their ABI encoding at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:713-770`. The live zero-branch and residue shapes at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:297-370` discriminate exact field placement and the difference between the retained fraction and the derived residue.

The origin/event/hash mutants attack `LenderYieldAllocationLedger.sol:316-338,428-442,670-675`. Two independently bound vaults submit otherwise identical facts and must reconstruct distinct origins and funding hashes at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:374-400`. Each record, event, and facts hash is also checked independently at `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:676-710`.

The four invalid-ID mutants attack `LenderYieldAllocationLedger.sol:428-429,453-454`. The frozen suite requires the exact custom errors at `id == count` before compact storage can be expanded (`test/LenderYieldAllocationResultDerivationEquivalence.t.sol:290-295`).

## Scope

This is a focused post-edit negative-control campaign for the allocation-result/origin storage derivation refactor. It establishes both the required compact source shape and a 100% kill rate over the twenty-two named faults. It is not a whole-file Slither mutation campaign and does not establish unrelated `LenderYieldAllocationLedger` behavior.
