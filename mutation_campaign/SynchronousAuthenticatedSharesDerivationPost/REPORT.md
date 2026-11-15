# Mutation campaign — post-refactor Synchronous authenticated-share derivation

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/SynchronousTerminal4626.sol:93-95,206-300,314-378`
- **Mutants:** thirty hand-selected, compile-valid negative controls for the derived getter, supply and beneficiary accounting, commit order, donation isolation, removed storage, zero-output retirement, physical backing, native delivery, and final-recipient delivery
- **Test scope:** `test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol` only
- **Runner:** `scripts/targeted-mut-synchronous-authenticated-shares-post.sh:1-405` (unique `/private/tmp` project copy; canonical source never mutated)
- **Command:** `SYNCHRONOUS_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol -vvv`
- **Source SHA-256:** `756ec30bec5baa1d57d5c40b9adb062d9debc32ca4a0784eecf8f656c2d419be`
- **Focused-test SHA-256:** `cf9845f9bb5dd9dbac5f5d1006c7ee2c70a852d4b69863983939be4eb3fd3ad3`
- **Raw evidence:** `/private/tmp/membrane-synchronous-authenticated-shares-post.ghrinI/mutation-results/SynchronousAuthenticatedSharesDerivationPost`

## Structural and provenance gate

Before copying or compiling, the runner requires exactly one explicit `authenticatedInnerShares()` getter returning `totalSupply()`, rejects the removed stored word and every assignment to it, and pins the one deposit mint, two exit burns, and their measured-delta assignments (`scripts/targeted-mut-synchronous-authenticated-shares-post.sh:102-130`). It freezes and rechecks the source, focused test, interface, factory, `foundry.toml`, OpenZeppelin ERC-20/ERC-4626/SafeERC20/ReentrancyGuard dependencies, and the runner itself before every classification (`scripts/targeted-mut-synchronous-authenticated-shares-post.sh:10-66,140-166,255-313`).

The sandbox also regenerates normalized child and factory ABIs and requires exact hashes `4f8ae03c330070a7723100ebe96583a878c07009710f4c703391338b679d5fef` and `0c55710c2158fad39a365e3bb00d44cd207803bf9f3ca94d41454293d8391612` before the campaign (`scripts/targeted-mut-synchronous-authenticated-shares-post.sh:153-166`). The exact runner and focused test are snapshotted into the evidence directory. The runner refuses any concurrent Forge/Solc process, runs one compiler, restores the sandbox source between mutants and on exit, and never edits canonical production source.

## Result

| Metric | Value |
|---|---:|
| Baseline | 7/7 passing; 0 failed; 0 skipped |
| Attempted mutants | 30 |
| Compiling mutants | 30 |
| Killed by focused test failures | 30 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **30/30 = 100%** |

The baseline log records compiler success and exactly seven passing tests. Every mutant log independently records compiler success, exactly seven discovered tests, and a failed suite. All thirty setup logs are empty; every mutant has a persisted full source and unified diff. A fault counts as killed only after compiler success and one parsed suite summary whose passed, failed, and skipped counts total seven; compile failures, changed test totals, setup failures, and non-test failures are errors (`scripts/targeted-mut-synchronous-authenticated-shares-post.sh:186-215,233-313`). The terminal gate requires 30 attempted and killed with zero survivors and errors (`scripts/targeted-mut-synchronous-authenticated-shares-post.sh:394-405`).

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `getter_constant_zero` | derived getter is constant zero | KILLED |
| `getter_off_by_one` | derived getter adds one to every nonzero total supply | KILLED |
| `getter_uses_total_physical` | derived getter substitutes donated physical venue shares | KILLED |
| `deposit_mint_omitted` | deposit omits the outer-share mint | KILLED |
| `deposit_mint_duplicated` | deposit mints outer shares twice | KILLED |
| `deposit_mint_wrong_amount` | deposit mints the terminal-asset amount | KILLED |
| `deposit_mint_wrong_recipient` | deposit mints to the payer instead of the beneficiary | KILLED |
| `deposit_uses_total_physical` | deposit substitutes donated physical total for measured operation delta | KILLED |
| `deposit_mint_after_outer_event` | deposit mints after its outer `Deposit` event | KILLED |
| `removed_slot_5_sstore` | deposit writes the removed authenticated-mirror storage slot | KILLED |
| `withdraw_burn_omitted` | withdraw omits the outer-share burn | KILLED |
| `withdraw_burn_duplicated` | withdraw burns outer shares twice | KILLED |
| `withdraw_burn_wrong_amount` | withdraw burns the terminal-asset amount | KILLED |
| `withdraw_burn_wrong_recipient` | withdraw burns from the receiver instead of the owner | KILLED |
| `withdraw_burn_after_delivery` | withdraw delivers assets before retiring rights | KILLED |
| `withdraw_burn_after_outer_event` | withdraw burns after its outer `Withdraw` event | KILLED |
| `redeem_burn_omitted` | redeem omits the outer-share burn | KILLED |
| `redeem_burn_duplicated` | redeem burns outer shares twice | KILLED |
| `redeem_burn_wrong_amount` | redeem burns one fewer outer share | KILLED |
| `redeem_burn_wrong_recipient` | redeem burns from the receiver instead of the owner | KILLED |
| `zero_output_redeem_skips_retirement` | zero-output redeem skips outer-share retirement | KILLED |
| `redeem_burn_after_delivery` | redeem delivers assets before retiring rights | KILLED |
| `redeem_burn_after_outer_event` | redeem burns after its outer `Withdraw` event | KILLED |
| `authenticated_value_physical_guard_removed` | authenticated value ignores physical backing below rights | KILLED |
| `convert_physical_guard_removed` | `convertToAssets` ignores physical backing below rights | KILLED |
| `preview_withdraw_physical_guard_removed` | `previewWithdraw` ignores physical backing below rights | KILLED |
| `max_redeem_physical_guard_removed` | `maxRedeem` ignores physical backing below rights | KILLED |
| `redeem_physical_guard_removed` | redeem ignores physical backing below rights | KILLED |
| `withdraw_native_delta_guard_removed` | withdraw accepts a short venue delivery | KILLED |
| `final_receiver_delta_guard_removed` | final delivery accepts a taxed receiver shortfall | KILLED |

The runner defines this matrix at `scripts/targeted-mut-synchronous-authenticated-shares-post.sh:315-392`; `results.tsv` records every row as `KILLED`.

## Kill evidence

The ghost oracle begins at zero and changes only from measured venue-share balance deltas around successful operations. It separately checks `totalSupply()`, `authenticatedInnerShares()`, and each possible beneficiary balance (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:447-499`). The zero/nonzero/zero raw-ABI test and donated-surplus scenario distinguish the exact derived getter from constant, off-by-one, physical-balance, wrong-amount, wrong-recipient, and operation-total substitutions (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-294`).

Callbacks and emitted logs observe the state before venue entry, after venue custody changes, after supply commits, during final delivery, and at the outer announcement (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:297-331,509-593`). The opt-in debug trace proves the ERC-20 supply `SSTORE` precedes the terminal's first `LOG3` and rejects every `SSTORE` to removed slot 5 on deposit, withdraw, and redeem (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:334-353,608-634`). This kills the compile-valid after-delivery, after-event, and removed-slot mutations that ordinary end-state assertions cannot distinguish.

Zero-output full redemption must still retire every right (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:356-369`). Physical backing loss preserves rights but closes value, issuance, preview, maximum, and redeem paths (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:372-402`). Short venue delivery, taxed final delivery, and zero venue-mint faults must roll back custody, receiver assets, and all rights even when donations could mask a naive balance check (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:405-444`). These scenarios kill the zero-output, physical-guard, native-delta, and final-recipient guard faults.

## Equivalent / off-target exclusions

There are no equivalent or untestable mutants in the denominator. The following superficially related edits were deliberately omitted rather than weakening the gate with a survivor or counting a compiler failure:

- Removing the deposit body's local backing check is not an independent reachable post-state fault under this interface: `maxDeposit` reaches `_authenticatedValue` first and closes issuance for the same physical shortfall (`SynchronousTerminal4626.sol:138-142,203-221,314-332`). The campaign mutates the authoritative `_authenticatedValue` guard instead.
- Removing the withdraw body's second backing check is likewise dominated by `maxWithdraw`, which returns zero before `withdraw` can cross its maximum check (`SynchronousTerminal4626.sol:151-166,247-256`). The campaign covers the independent redeem body check because redeem does not call `maxRedeem` internally.
- “Deposit mint after final delivery” has no distinct meaning: deposit has no terminal-to-user final-delivery step. The compile-valid outer-event ordering fault is included instead.
- Mutating the test helper, venue mock, or OpenZeppelin ERC-20 supply slot was excluded. The target is the production child, while dependency hashes and the independently measured ghost oracle are frozen inputs.

## Evidence integrity

| Artifact | SHA-256 |
|---|---|
| Canonical and frozen `SynchronousTerminal4626.sol` | `756ec30bec5baa1d57d5c40b9adb062d9debc32ca4a0784eecf8f656c2d419be` |
| Canonical and frozen focused test | `cf9845f9bb5dd9dbac5f5d1006c7ee2c70a852d4b69863983939be4eb3fd3ad3` |
| Canonical and frozen runner | `798025d57e68de121d27d24c0229acc67fc868cc5333d8d0f7e9d05434a878f9` |
| Evidence `run-meta.txt` | `def14fe1891b325ed543fee85fd9021b4a5b7c2cb09d0818a56b93a1eacd33f6` |
| Evidence `results.tsv` | `03fa10e291a3d55a8c84e78ad2e32c542491cc6aa46590bf7f5c6b3f77ef6f74` |
| Evidence `logs/baseline.log` | `5d866bf7115f1b105d1993d1cca68a6660b15b0f8e7033673dfbf847420e5a45` |

The evidence directory contains 31 focused run logs, 30 empty setup logs, two ABI-inspection logs, 30 diffs, 30 full mutant-source snapshots, the frozen original source, focused test, normalized child/factory ABIs, runner snapshot, result table, and hash manifest.

### Parent reproduction

The parent independently reran the complete campaign against the same frozen
source, focused test, interface, factory, dependency, and runner hashes. The
reproduction passed the 7/7 baseline, compiled and killed all 30 mutants, and
recorded zero survivors or errors at
`/private/tmp/membrane-synchronous-authenticated-shares-post.CGlRdk/mutation-results/SynchronousAuthenticatedSharesDerivationPost`.
The canonical source and focused test hashes were unchanged after the run.

## Scope

This is the focused post-edit negative-control campaign for deriving the Synchronous authenticated-share getter from ERC-20 supply. It proves that the seven-test oracle detects the thirty listed faults against the frozen post-edit implementation. It does not claim arbitrary-storage equivalence, derive physical solvency from rights equality, cover another terminal family, approve activation or deployment, replace the broader Synchronous family/integration suites, or constitute independent security review.
