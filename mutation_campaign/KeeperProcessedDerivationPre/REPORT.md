# Mutation campaign — pre-refactor keeper processed derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/KeeperExecutionReserveLedger.sol:21-24,40-41,133-203`
- **Mutants:** twenty-five hand-selected, compile-valid negative controls for stored `processed` and `amountNative`, rich getter semantics, replay/conflict precedence, validation order, reserve ordering, and ordered execution identity
- **Test scope:** `test/KeeperOperationProcessedDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-keeper-processed-pre.sh:1-142` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `bash scripts/targeted-mut-keeper-processed-pre.sh`
- **Foundry mode:** `FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path 'test/KeeperOperationProcessedDerivationEquivalence.t.sol' -vv`
- **Source SHA-256:** `d5e43897066a7c4817c77be484f264a360108ae4d55c3797855a92c7d0a693f9` before copying, after the baseline, after every mutant, and after the campaign
- **Raw evidence:** `/private/tmp/membrane-keeper-processed-pre.6COGMM/mutation-results/KeeperProcessedDerivationPre`

## Structural pre-state gate

Before copying or compiling, the runner requires exactly one `Operation` declaration containing `uint256 amountNative` followed by `bool processed`, plus both `_withdrawalFacts` and `_executionFacts` mappings valued as `Operation` (`KeeperExecutionReserveLedger.sol:21-24,40-41`; `targeted-mut-keeper-processed-pre.sh:29-43`). This proves the campaign ran against the intended pre-edit storage shape rather than an already-derived implementation. The successful gate is recorded in `run-meta.txt`.

## Result

| Metric | Value |
|---|---:|
| Baseline | 12/12 passing; 0 failed; 0 skipped |
| Full-width sequence property | 10,000 fuzz runs |
| Compiling mutants | 25 |
| Killed by focused test failures | 25 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **25/25 = 100%** |

The baseline and all twenty-five mutant logs record `Compiler run successful`; all twenty-five mutant logs record a failed Foundry suite. Compiler failures were classified as errors and could not count as kills. The evidence contains the frozen original, restored sandbox source, twenty-five diffs, twenty-five empty setup logs, twenty-five mutant logs, baseline log, `results.tsv`, and `run-meta.txt`.

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `getter_bool_inverted` | withdrawal getter negates stored `processed` | KILLED |
| `getter_bool_true` | withdrawal getter returns constant `true` | KILLED |
| `getter_bool_false` | execution getter returns constant `false` | KILLED |
| `getter_bool_available` | execution getter derives presence from global `availableNative` | KILLED |
| `getter_bool_max_false` | withdrawal getter reports max amount as unprocessed | KILLED |
| `replay_predicate_deleted` | both replay predicates are disabled | KILLED |
| `replay_predicate_inverted` | both replay predicates are inverted | KILLED |
| `replay_predicate_constant` | both replay predicates are constant true | KILLED |
| `replay_amount_weakened` | withdrawal replay accepts any nonzero stored amount | KILLED |
| `reserve_before_replay` | withdrawal reserve check precedes replay/conflict | KILLED |
| `withdrawal_processed_false` | withdrawal stores `processed: false` | KILLED |
| `execution_processed_false` | execution stores `processed: false` | KILLED |
| `withdrawal_amount_zero` | withdrawal stores zero amount | KILLED |
| `execution_amount_zero` | execution stores zero amount | KILLED |
| `withdrawal_amount_cleared` | withdrawal amount is cleared after application | KILLED |
| `execution_amount_cleared` | execution amount is cleared after application | KILLED |
| `withdrawal_tuple_amount_bool` | withdrawal amount ABI word is replaced by the boolean word | KILLED |
| `execution_key_ticket_only` | write and getter omit `executionId` | KILLED |
| `execution_key_execution_only` | write and getter omit `ticketId` | KILLED |
| `execution_key_sorted_pair` | write and getter sort the pair, destroying order | KILLED |
| `execution_key_reversed_pair` | write reverses the pair while getter keeps canonical order | KILLED |
| `zero_guard_below_replay` | withdrawal zero guard moves below replay lookup | KILLED |
| `identity_amount_order_swapped` | withdrawal amount validation precedes identity validation | KILLED |
| `execution_identity_amount_order_swapped` | execution amount validation precedes pair identity validation | KILLED |
| `execution_conflict_after_reserve` | execution reserve check precedes replay/conflict | KILLED |

## Kill evidence

The getter and write-shape mutants attack `KeeperExecutionReserveLedger.sol:141-150,166-175,185-203`. The proof checks unseen keys, exact two-word ABI order, max-`uint256` presence without a sentinel collision, replay after full depletion, and the invariant `processed == (amountNative != 0)` at `test/KeeperOperationProcessedDerivationEquivalence.t.sol:198-244,292-334,432-463,587-600`. Clearing or zeroing the stored amount therefore fails independently of the global conservation totals.

The replay, amount-comparison, and precedence mutants attack `KeeperExecutionReserveLedger.sol:139-172`. The focused conflict test requires exact replay before reserve lookup and exact conflict before insufficient reserve after depletion (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:245-268`). Initialization/auth and zero-input controls separately pin identity-before-amount ordering at `test/KeeperOperationProcessedDerivationEquivalence.t.sol:399-430`.

The key mutants attack the ordered full-pair identity at `KeeperExecutionReserveLedger.sol:165-166,195-202`. Six live operations distinguish shared tickets, shared executions, swapped pairs, and reverse lookup at `test/KeeperOperationProcessedDerivationEquivalence.t.sol:336-359`; pure negative controls independently distinguish ticket-only, execution-only, sorted, and canonical ordered keys at `test/KeeperOperationProcessedDerivationEquivalence.t.sol:465-489`.

A consistent reversal in both write and getter is a bijective internal storage renaming and therefore not a killable behavioral mutant. It was excluded from the final matrix; the compile-valid reversed-write/canonical-getter fault represents the observable reversed-pair integration error and was killed. No equivalent mutant is counted as killed.

The runner enforces the frozen hash and structural shape before copying, rejects concurrent `forge`/`solc`, applies exact-count anchors, restores the sandbox source between mutants, requires explicit compiler success before recognizing a test failure, and rechecks canonical SHA-256 after every result (`targeted-mut-keeper-processed-pre.sh:18-43,65-100`). The canonical source, saved original, and restored sandbox source all reproduce `d5e43897066a7c4817c77be484f264a360108ae4d55c3797855a92c7d0a693f9`.

## Scope

This is a focused pre-edit negative-control campaign for removing the redundant `Operation.processed` bit and deriving presence from positive stored amount. It does not approve a later production edit and does not cover unrelated keeper ledger behavior.
