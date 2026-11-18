# Mutation campaign — post-refactor intermediate native-terminal derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/IntermediateSettlement4626.sol:101-107,206-208,395-569`
- **Mutants:** seventeen hand-selected, compile-valid negative controls for the derived getter, retained lifecycle facts, request/claim/clear transitions, settlement predicates, and settlement ordering
- **Test scope:** `test/IntermediateNativeTerminalDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-intermediate-native-terminal-post.sh:1-332` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path test/IntermediateNativeTerminalDerivationEquivalence.t.sol -vv`
- **Source SHA-256:** `effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476`
- **Focused-test SHA-256:** `075127df4440c644bd44080c825462097d0b052fde2fbfc94cfc87bb0e5950ba`
- **Raw evidence:** `/private/tmp/membrane-intermediate-native-terminal-post.qHCYXp/mutation-results/IntermediateNativeTerminalDerivationPost`

## Structural post-state gate

Before copying or compiling, the runner requires exactly one explicit `nativeTerminal()` getter with the exact predicate `activeTicketId != 0 && activeRemainingClaim == 0`, rejects a stored `bool public override nativeTerminal`, rejects every assignment or clear to `nativeTerminal`, and requires exactly one retained declaration for `activeTicketId`, `activeRemainingClaim`, and `activeOutstandingIntermediate` (`scripts/targeted-mut-intermediate-native-terminal-post.sh:81-107`). The live derived getter is at `IntermediateSettlement4626.sol:206-208`; the retained facts are at `IntermediateSettlement4626.sol:101-105`.

The runner freezes the target, focused-test, and runner hashes; fails closed if it cannot inspect concurrent processes; checks for an active `forge`/`solc` before the baseline and every mutant; copies the project into a unique `/private/tmp` sandbox; and verifies the copied source and focused-test hashes before testing (`scripts/targeted-mut-intermediate-native-terminal-post.sh:8-26,28-64,81-129,149-156`). It copies the exact runner into the evidence directory and binds that snapshot in `run-meta.txt` (`scripts/targeted-mut-intermediate-native-terminal-post.sh:125-129,179-188`). It restores the sandbox target between mutants and on exit; the canonical source and focused test are never mutated.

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

The baseline log records `Compiler run successful` and all nine focused tests passing. Each of the seventeen mutant logs independently records `Compiler run successful`, exactly nine discovered tests, and a failed Foundry suite. All seventeen setup logs are empty, and every mutant has a persisted diff. The runner recognizes a failure as a kill only after finding the compiler-success marker and parsing exactly one suite summary whose passed, failed, and skipped counts sum to nine; compilation failures, changed test counts, and non-test failures are errors and cannot count as kills (`scripts/targeted-mut-intermediate-native-terminal-post.sh:158-177,192-269`). Its terminal gate requires exactly 17 attempted and killed, with zero survivors and zero errors (`scripts/targeted-mut-intermediate-native-terminal-post.sh:322-332`).

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `getter_constant_false` | derived getter is constant false | KILLED |
| `getter_constant_true` | derived getter is constant true | KILLED |
| `getter_missing_ticket_guard` | derived getter omits the active-ticket guard | KILLED |
| `getter_inverted_remaining` | derived getter requires a nonzero remaining claim | KILLED |
| `getter_wrong_outstanding` | derived getter uses outstanding intermediate units | KILLED |
| `claim_terminal_guard_inverted` | claim rejects nonterminal requests instead of terminal requests | KILLED |
| `claim_outstanding_update_omitted` | claim omits the outstanding-intermediate fact update | KILLED |
| `claim_remaining_update_omitted` | claim omits the `activeRemainingClaim` update | KILLED |
| `claim_remaining_uses_before` | claim retains `beforeRemaining` instead of `afterRemaining` | KILLED |
| `request_remaining_assignment_omitted` | request omits initial `activeRemainingClaim` assignment | KILLED |
| `request_ticket_assignment_omitted` | request omits `activeTicketId` assignment | KILLED |
| `clear_ticket_omitted` | settlement leaves `activeTicketId` stale | KILLED |
| `claim_settle_terminal_only` | claim settles on terminal without requiring zero outstanding units | KILLED |
| `claim_settle_requires_receipt` | claim requires a nonzero receipt before zero-outstanding settlement | KILLED |
| `claim_settle_before_remaining_write` | claim consults the derived getter before updating remaining claim | KILLED |
| `conversion_decrement_after_settle` | conversion decrements outstanding units after its settlement check | KILLED |
| `conversion_settle_before_delivery` | conversion settles and clears before terminal-asset delivery | KILLED |

The runner defines this exact matrix at `scripts/targeted-mut-intermediate-native-terminal-post.sh:271-320`; `results.tsv` records all seventeen rows as `KILLED`.

## Kill evidence

The five direct getter mutants attack the identity `nativeTerminal == (activeTicketId != 0 && activeRemainingClaim == 0)` at `IntermediateSettlement4626.sol:206-208`. The proof checks the idle state, request opening, multiple partial claims, native finality with outstanding intermediate units, final conversion and atomic clear, and a second lifecycle (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-80,157-176`). It also pins the getter selector and raw one-word boolean encoding before, during, and after the lifecycle (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:178-191`).

The retained-fact and transition mutants attack request initialization, claim progress, terminal guarding, and settlement clearing at `IntermediateSettlement4626.sol:395-423,426-485,552-560`. The proof asserts the exact remaining and outstanding values after each partial claim (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-74`), observes a zero-receipt terminal claim settling and clearing in the same call (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:82-95`), and runs two complete cycles without replay-state contamination (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:157-176`). Explicit negative controls distinguish a missing ticket guard, the wrong outstanding-intermediate predicate, the inverted remaining predicate, and a stale true mirror after atomic clear (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:209-238`).

The settlement and ordering mutants attack `IntermediateSettlement4626.sol:478-481,529-536`. A claim may settle only after its retained remaining fact is current and only when no intermediate units remain; a conversion may settle only after consuming all outstanding units and completing terminal-asset delivery and its post-transfer checks. The zero-receipt terminal path catches the claim-side faults (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:82-95`), while the full-conversion and retry paths catch stale outstanding state and missing atomic clear (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-80,135-155`). The `conversion_settle_before_delivery` mutant proves the terminal-token callback detects a premature clear: the getter must remain callback-readable as true until delivery finishes (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:193-207`).

Rollback coverage confirms that failed claim, status, runtime, and conversion calls preserve the retained derivation facts (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:97-155`). Production additionally requires venue status to satisfy `terminal == (remaining == 0)` and match both retained fields during conversion (`IntermediateSettlement4626.sol:455-460,562-568`).

## Equivalent / off-target exclusions

- **Omitting `activeRemainingClaim = 0` during clear:** every reachable settlement already has a zero remaining claim. Claim writes `afterRemaining == 0` before settlement, while conversion requires `nativeTerminal()` before proceeding (`IntermediateSettlement4626.sol:455-481,493-501`). The omission cannot change the derived getter once the same clear sets `activeTicketId = 0`.
- **Omitting `activeOutstandingIntermediate = 0` during clear:** both settlement sites require the value already be zero: claim checks it directly, and conversion requires `units == outstanding` before subtracting all units (`IntermediateSettlement4626.sol:481,496-498,531-535`).
- **Using `nativeTerminal()` instead of local `terminal` after the claim remaining write:** the status guard enforces `afterTerminal == (afterRemaining == 0)`, and the claim stores `afterRemaining` before the settlement predicate (`IntermediateSettlement4626.sol:455-481`). Both predicates are equal on every successful path. Moving that derived read before the retained-fact write is not equivalent and is included as `claim_settle_before_remaining_write`.
- **Using `afterRemaining == 0` instead of `afterTerminal`:** the status-consistency guard makes the expressions equal on every successful claim (`IntermediateSettlement4626.sol:455-458`).
- **Dropping either conversion settlement conjunct:** conversion already requires `nativeTerminal()`, requires `units == outstanding`, rechecks unchanged native state, and subtracts all units before settlement (`IntermediateSettlement4626.sol:493-535`). At the predicate both conjuncts are necessarily true. Moving the decrement after the predicate is not equivalent and is included as `conversion_decrement_after_settle`.
- **Writing zero instead of `outstanding - units`:** `units == outstanding` makes both expressions zero on every successful conversion (`IntermediateSettlement4626.sol:496-498,529-531`).
- **Comparing checked venue terminality with `remaining == 0` rather than `nativeTerminal()` in `_requireNativeStateUnchanged`:** conversion has an active ticket, and the method already rejects a venue status where `terminal != (remaining == 0)` (`IntermediateSettlement4626.sol:493-501,562-568`).

No excluded mutant is counted as killed or included in the 17-mutant denominator.

## Evidence integrity

| Artifact | SHA-256 |
|---|---|
| Frozen original `IntermediateSettlement4626.original.sol` | `effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476` |
| Canonical `contracts/vaults/IntermediateSettlement4626.sol` after the campaign | `effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476` |
| Focused test `test/IntermediateNativeTerminalDerivationEquivalence.t.sol` | `075127df4440c644bd44080c825462097d0b052fde2fbfc94cfc87bb0e5950ba` |
| Runner `scripts/targeted-mut-intermediate-native-terminal-post.sh` | `81d184c584df46ddcdac725f5178ee7587b2057cdba8371063fcca6b0417ff54` |
| Evidence runner snapshot `targeted-mut-intermediate-native-terminal-post.sh` | `81d184c584df46ddcdac725f5178ee7587b2057cdba8371063fcca6b0417ff54` |
| Evidence `run-meta.txt` | `9a6f3fe339658e8de3f79ac444db2ed60ab19c5fbffdf2854c9feff4fe249607` |
| Evidence `results.tsv` | `1489b4bc3249c9d7ce6a06dd9ea78a4de3944820c3037d38ab9afb7d84deb54a` |
| Evidence `logs/baseline.log` | `12be9541836d25420d189adb091c542feb013f02795c477ee22076cd86890dfc` |

The frozen original and canonical source hashes match; the evidence runner snapshot and live runner hashes match. The runner checks the target, focused-test, and runner hashes before copying, after the baseline, after every mutant classification, and after restoring the sandbox source (`scripts/targeted-mut-intermediate-native-terminal-post.sh:25-44,81,116-129,192-207,214-269,322-330`). The evidence directory contains 17 mutant diffs, 17 empty setup logs, 17 mutant execution logs, one baseline log, and the runner snapshot. All 18 execution logs record successful compilation and exactly nine discovered tests; all 17 mutant logs record a Foundry test failure.

## Scope

This is a focused post-refactor negative-control campaign for replacing the stored `nativeTerminal` mirror with an exact derivation from retained lifecycle facts. It proves that this nine-test suite detects the seventeen listed faults against the frozen target. It does not establish correctness outside those mutations, approve unrelated intermediate-settlement behavior, replace broader integration/invariant review, or constitute independent security review. This self-hardening result is a competence floor, not a safety proof.
