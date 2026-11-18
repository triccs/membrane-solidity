# Mutation campaign — pre-refactor intermediate native-terminal derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/IntermediateSettlement4626.sol:101-106,416-419,423-565`
- **Mutants:** seventeen hand-selected, compile-valid negative controls for the stored terminal bit, retained derivation facts, settlement predicates, clear behavior, and finality ordering
- **Test scope:** `test/IntermediateNativeTerminalDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-intermediate-native-terminal-pre.sh:1-244` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path test/IntermediateNativeTerminalDerivationEquivalence.t.sol -vv`
- **Source SHA-256:** `c6c5207b73c4fd92c2e97238167a3806eeb9c30ea804255b262f01afb6a670c0`
- **Raw evidence:** `/private/tmp/membrane-intermediate-native-terminal-pre.YxYBxd/mutation-results/IntermediateNativeTerminalDerivationPre`

## Structural pre-state gate

Before copying or compiling, the runner requires exactly one stored `bool public override nativeTerminal`, exactly one claim-time `nativeTerminal = terminal` mirror, exactly one settlement clear, and the three retained public lifecycle facts `activeTicketId`, `activeRemainingClaim`, and `activeOutstandingIntermediate` (`scripts/targeted-mut-intermediate-native-terminal-pre.sh:38-58`). The live pre-edit state and transitions are at `IntermediateSettlement4626.sol:101-106,416-419,475-479,550-557`.

The runner freezes the target hash, refuses to overlap another `forge`/`solc` process, copies the project into a unique `/private/tmp` sandbox, and verifies the copied source hash before testing (`scripts/targeted-mut-intermediate-native-terminal-pre.sh:8-17,19-78`). It restores the sandbox target between mutants and on exit; the canonical source is never mutated.

## Result

| Metric | Value |
|---|---:|
| Baseline | 9/9 passing; 0 failed; 0 skipped |
| Attempted mutants | 17 |
| Compiling mutants | 17 |
| Killed by focused test failures | 17 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **17/17 = 100%** |

The baseline log records `Compiler run successful` and all nine focused tests passing. Each of the seventeen mutant logs independently records `Compiler run successful` and a failed Foundry suite. All seventeen setup logs are empty, and every mutant has a persisted diff. The runner recognizes a failure as a kill only after finding the compiler-success marker; compilation failures and non-test failures are errors and cannot count as kills (`scripts/targeted-mut-intermediate-native-terminal-pre.sh:118-182`). Its terminal gate requires exactly 17 attempted and killed, with zero survivors and zero errors (`scripts/targeted-mut-intermediate-native-terminal-pre.sh:237-244`).

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `declaration_initializer_true` | stored `nativeTerminal` initializes true | KILLED |
| `claim_terminal_assignment_omitted` | claim omits the `nativeTerminal` update | KILLED |
| `claim_terminal_assignment_false` | claim stores constant false terminal state | KILLED |
| `claim_terminal_assignment_inverted` | claim stores inverted terminal state | KILLED |
| `claim_terminal_wrong_outstanding` | claim derives terminal from outstanding intermediate units | KILLED |
| `clear_native_terminal_omitted` | settlement leaves `nativeTerminal` stale true | KILLED |
| `claim_remaining_update_omitted` | claim omits the `activeRemainingClaim` update | KILLED |
| `claim_remaining_uses_before` | claim retains `beforeRemaining` instead of `afterRemaining` | KILLED |
| `request_remaining_assignment_omitted` | request omits the initial `activeRemainingClaim` assignment | KILLED |
| `request_ticket_assignment_omitted` | request omits the `activeTicketId` assignment | KILLED |
| `clear_ticket_omitted` | settlement leaves `activeTicketId` stale | KILLED |
| `claim_settle_terminal_only` | claim settles on terminal without requiring zero outstanding units | KILLED |
| `claim_settle_requires_receipt` | claim requires a nonzero receipt before zero-outstanding settlement | KILLED |
| `conversion_settlement_disabled` | conversion settlement predicate is constant false | KILLED |
| `conversion_settle_outstanding_nonzero` | conversion settles only while outstanding units remain nonzero | KILLED |
| `claim_settle_before_state_writes` | claim settlement check precedes remaining and terminal writes | KILLED |
| `conversion_decrement_after_settle` | conversion decrements outstanding units after its settlement check | KILLED |

The runner defines this exact matrix at `scripts/targeted-mut-intermediate-native-terminal-pre.sh:185-235`; `results.tsv` records all seventeen rows as `KILLED`.

## Kill evidence

The declaration, mirror, and retained-fact mutants attack the proposed identity `nativeTerminal == (activeTicketId != 0 && activeRemainingClaim == 0)`. The proof checks the idle state, request opening, multiple partial claims, native finality with outstanding intermediate units, conversion, atomic clear, and a second lifecycle (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-80,157-176`). It also pins the existing getter selector and raw one-word boolean encoding before, during, and after the lifecycle (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:178-191`).

The settle and ordering mutants attack the claim, conversion, and clear transitions at `IntermediateSettlement4626.sol:469-479,527-557`. The zero-receipt terminal path must settle and clear within the claim call (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:82-95`); conversion faults must roll back without changing terminal truth (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:135-155`); and the terminal getter must remain true during the terminal-token callback before final conversion clears state (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:193-207`). Explicit negative controls distinguish a missing ticket guard, the wrong outstanding-intermediate predicate, the inverted remaining predicate, and a stale true mirror after atomic clear (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:209-238`).

The rollback proof covers failed claim, status, runtime, and conversion calls while retaining the same derivation truth (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:97-155`). The production guard additionally requires native status to satisfy `terminal == (remaining == 0)` and to match both retained fields during conversion (`IntermediateSettlement4626.sol:452-457,561-565`).

## Equivalent / off-target exclusions

- **Omitting `activeRemainingClaim = 0` during clear:** after the same clear sets `activeTicketId = 0`, the proposed conjunction is false regardless of the stale remaining value. This does not falsify the terminal derivation itself, although it would change the separately exposed remaining-claim field, so it is excluded as an off-target negative control.
- **Using `nativeTerminal` alone in the conversion settlement condition:** conversion requires `units == outstanding` and writes `activeOutstandingIntermediate = outstanding - units` before the condition (`IntermediateSettlement4626.sol:494-496,527-533`). At that point the outstanding term is necessarily zero, making the additional `&& activeOutstandingIntermediate == 0` conjunct redundant.
- **Assigning from `afterRemaining == 0` instead of `terminal`:** claim rejects any status where `afterTerminal != (afterRemaining == 0)` before either value is stored (`IntermediateSettlement4626.sol:452-457`). The two expressions are therefore equal on every successful path.

No excluded mutant is counted as killed or included in the 17-mutant denominator.

## Evidence integrity

| Artifact | SHA-256 |
|---|---|
| Frozen original `IntermediateSettlement4626.original.sol` | `c6c5207b73c4fd92c2e97238167a3806eeb9c30ea804255b262f01afb6a670c0` |
| Canonical `contracts/vaults/IntermediateSettlement4626.sol` after the campaign | `c6c5207b73c4fd92c2e97238167a3806eeb9c30ea804255b262f01afb6a670c0` |
| Runner `scripts/targeted-mut-intermediate-native-terminal-pre.sh` | `89a6accb0fff5174cd9fd233d4d06138a0788277dcf94c259fec30366994f0c9` |
| Evidence `run-meta.txt` | `b9f482274d075d5bb444b606aabb439b1881b6d010bb6f860215ff7dfa0313dd` |
| Evidence `results.tsv` | `70a698a8de876006a18f2b0a6514835d4c88dbb0d08bda9cc8a237ecf2dd73c4` |
| Evidence `logs/baseline.log` | `fbe2c47b336600767edc7f44d8e99c97821db26eeb6e04504588a4abd7574b75` |

The frozen original and canonical source hashes match. The runner checks the canonical hash after the baseline, after every mutant classification, and after restoring the sandbox source (`scripts/targeted-mut-intermediate-native-terminal-pre.sh:19-36,118-182,237-238`).

## Scope

This is a focused pre-edit negative-control campaign for replacing the stored `nativeTerminal` mirror with derivation from retained lifecycle facts. It proves that this nine-test suite detects the seventeen listed faults against the frozen target. It does not approve a later production edit, establish correctness outside these mutations, cover unrelated intermediate-settlement behavior, replace broader integration/invariant review, or constitute independent security review.
