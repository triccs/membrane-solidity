# Mutation campaign — post-refactor keeper processed derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/KeeperExecutionReserveLedger.sol:35-36,128-197`
- **Mutants:** twenty-five hand-selected, compile-valid negative controls for amount-derived presence, rich getter semantics, replay/conflict precedence, validation order, reserve ordering, stored amounts, and ordered execution identity
- **Test scope:** `test/KeeperOperationProcessedDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-keeper-processed-post.sh:1-276` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path test/KeeperOperationProcessedDerivationEquivalence.t.sol -vv`
- **Source SHA-256:** `f8f9a97d321b072359ba5850ce1500a8bcac2a658ee65bb3694c1696a10c88fe`
- **Raw evidence:** `/private/tmp/membrane-keeper-processed-post.exWq5W/mutation-results/KeeperProcessedDerivationPost`

## Structural post-state gate

Before copying or compiling, the runner rejects any `Operation` struct or stored `bool processed` field, requires `_withdrawalFacts` and `_executionFacts` to be mappings from `bytes32` directly to `uint256`, requires both getters to assign `processed = amountNative != 0`, and requires both replay paths to load a `uint256 prior` (`scripts/targeted-mut-keeper-processed-post.sh:38-60`). The live storage and getter shape is at `KeeperExecutionReserveLedger.sol:35-36,180-197`. The runner also freezes the target hash, refuses to overlap another `forge`/`solc` process, copies the project into a unique `/private/tmp` sandbox, and verifies the copied source hash before testing (`scripts/targeted-mut-keeper-processed-post.sh:8-17,19-81`).

## Result

| Metric | Value |
|---|---:|
| Baseline | 12/12 passing; 0 failed; 0 skipped |
| Full-width sequence property | 10,000 fuzz runs |
| Attempted mutants | 25 |
| Compiling mutants | 25 |
| Killed by focused test failures | 25 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **25/25 = 100%** |

The baseline log records `Compiler run successful`, all twelve tests passing, and `testFuzz_FullWidthAmountIffProcessedAndLegacyRichGetterThroughSequence` completing 10,000 runs. Each of the twenty-five mutant logs independently records `Compiler run successful` and a failed Foundry suite. All twenty-five setup logs are empty, and every mutant has a persisted diff. The runner recognizes a test failure as a kill only after finding the compiler-success marker; compilation failures and non-test failures are errors and cannot count as kills (`scripts/targeted-mut-keeper-processed-post.sh:120-188`). Its terminal gate requires exactly 25 attempted and killed, with zero survivors and zero errors (`scripts/targeted-mut-keeper-processed-post.sh:269-276`).

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `getter_bool_inverted` | withdrawal processed getter is inverted | KILLED |
| `getter_bool_true` | withdrawal processed getter is constant true | KILLED |
| `getter_bool_false` | execution processed getter is constant false | KILLED |
| `getter_bool_available` | execution processed getter uses global `availableNative` | KILLED |
| `getter_bool_max_false` | withdrawal getter special-cases max amount as unprocessed | KILLED |
| `replay_presence_disabled` | withdrawal and execution replay predicates are disabled | KILLED |
| `replay_presence_inverted` | withdrawal and execution replay predicates are inverted | KILLED |
| `replay_presence_constant` | withdrawal and execution replay predicates are constant true | KILLED |
| `replay_amount_weakened` | withdrawal replay accepts any nonzero stored amount | KILLED |
| `reserve_before_replay` | withdrawal reserve check precedes replay and conflict | KILLED |
| `withdrawal_amount_omitted` | withdrawal omits the processed amount write | KILLED |
| `execution_amount_omitted` | execution omits the processed amount write | KILLED |
| `withdrawal_amount_zero` | withdrawal stores zero instead of the processed amount | KILLED |
| `execution_amount_zero` | execution stores zero instead of the processed amount | KILLED |
| `withdrawal_amount_cleared` | withdrawal clears the stored amount after application | KILLED |
| `execution_amount_cleared` | execution clears the stored amount after application | KILLED |
| `withdrawal_tuple_corrupt` | withdrawal amount tuple word is replaced by the presence word | KILLED |
| `execution_key_ticket_only` | execution write and getter omit `executionId` | KILLED |
| `execution_key_execution_only` | execution write and getter omit `ticketId` | KILLED |
| `execution_key_sorted_pair` | execution write and getter sort the ordered pair | KILLED |
| `execution_key_reversed_write` | execution write reverses the pair while the getter remains canonical | KILLED |
| `zero_guard_below_replay` | withdrawal zero-amount guard moves below replay lookup | KILLED |
| `withdrawal_validation_order` | withdrawal validates amount before identity | KILLED |
| `execution_validation_order` | execution validates amount before pair identity | KILLED |
| `execution_conflict_after_reserve` | execution reserve check precedes replay and conflict | KILLED |

The runner defines this exact matrix at `scripts/targeted-mut-keeper-processed-post.sh:191-267`; `results.tsv` records all twenty-five rows as `KILLED`.

## Kill evidence

The getter, tuple, and stored-amount mutants attack the derived representation at `KeeperExecutionReserveLedger.sol:136-144,161-169,180-197`. The focused proof checks unseen keys and exact two-word ABI order (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:198-214`), positive writes and exact replay after reserve depletion (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:216-267`), maximum-`uint256` values without a sentinel collision (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:292-334`), and the identity `processed == (amountNative != 0)` across the full-width sequence and both rich getters (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:432-463,587-600`).

The replay, comparison, validation, and reserve-order mutants attack `KeeperExecutionReserveLedger.sol:128-174`. The focused conflict case pins conflict-before-reserve behavior after depletion and zero-input precedence (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:245-267`); initialization, authorization, and invalid-identity controls pin identity-before-amount validation (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:399-430`).

The key mutants attack the full ordered `(ticketId, executionId)` identity at `KeeperExecutionReserveLedger.sol:152-169,190-197`. Live executions distinguish shared tickets, shared executions, swapped pairs, and reverse lookup (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:336-359`), while pure negative controls independently characterize ticket-only, execution-only, sorted, and mismatched reversed-write keys (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:465-489`).

## Equivalent mutation exclusion

Consistently reversing `(ticketId, executionId)` in both the write and getter is a bijective internal storage-key renaming: every public operation would still address the same record, so no observable behavior changes. That equivalent mutant is excluded from the denominator and is not counted as killed. The campaign instead includes the compile-valid integration fault that reverses only the write key while retaining the canonical getter key; the focused suite killed it (`execution_key_reversed_write`).

## Evidence integrity

| Artifact | SHA-256 |
|---|---|
| Frozen original `KeeperExecutionReserveLedger.original.sol` | `f8f9a97d321b072359ba5850ce1500a8bcac2a658ee65bb3694c1696a10c88fe` |
| Canonical `contracts/vaults/KeeperExecutionReserveLedger.sol` after the campaign | `f8f9a97d321b072359ba5850ce1500a8bcac2a658ee65bb3694c1696a10c88fe` |
| Runner `scripts/targeted-mut-keeper-processed-post.sh` | `8c1d3685ed0f7070f362ee33468abf8cfc5b00009cba8816caecb5dcdaee9534` |
| Evidence `run-meta.txt` | `cbc8bf042aaa5da0be28e7897749c86dbfb9cec5ae5cbb5f1d5969d8f52cd08d` |
| Evidence `results.tsv` | `982ab47fde635af5d052a99f438157df05bb74c7607e080cf20a0f9b30d1a909` |
| Evidence `logs/baseline.log` | `abe72630115c4e3b31390dc92a50007677a388d7a6adf2f159592d32239923e1` |

The frozen original and canonical source hashes match. The runner checks the canonical hash after the baseline, after every mutant classification, and after restoring the sandbox target (`scripts/targeted-mut-keeper-processed-post.sh:19-36,120-188,269-270`).

## Scope

This is a focused post-edit negative-control campaign for removing the redundant stored `Operation.processed` bit and deriving presence from a positive stored amount. It proves that this twelve-test suite detects the twenty-five listed faults against the frozen target. It does not establish correctness outside those mutations, approve unrelated keeper-ledger behavior, test custody or reward policy, replace broader integration/invariant review, or constitute independent security review.
