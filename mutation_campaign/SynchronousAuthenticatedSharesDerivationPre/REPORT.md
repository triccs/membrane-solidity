# Mutation campaign — Synchronous authenticated-share derivation (pre-edit)

- **Date:** 2026-09-15
- **Target:** `contracts/vaults/SynchronousTerminal4626.sol`
- **Property:** the stored `authenticatedInnerShares` rights mirror remains equal to ERC-20 `totalSupply()` and beneficiary balances at every completed call, external callback, and terminal `Transfer` event boundary.
- **Test scope:** `test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol`
- **Runner:** `scripts/targeted-mut-synchronous-authenticated-shares-pre.sh`
- **Command:** `SYNCHRONOUS_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol -vvv`

## Result

| Metric | Value |
|---|---:|
| Baseline | 7 passed; 0 failed; 0 skipped |
| Attempted mutants | 30 |
| Compiling mutants | 30 |
| Killed by focused test failures | 30 |
| Survived | 0 |
| Setup / compiler / runner errors | 0 |
| **Targeted kill rate** | **30/30 = 100%** |

The baseline log contains one successful compiler run and one exact seven-test green suite. Every mutant log contains the compiler-success marker and a failed seven-test suite. All 30 setup logs are empty; every mutant has both a unified diff and a full-source snapshot. The runner counts a fault as killed only after compilation succeeds and the exact focused-test total is present (`scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:149-176,217-275`).

## Isolation and frozen inputs

The runner refuses a concurrent `forge`/`solc` process, uses one compiler through `FOUNDRY_JOBS=1` and `--threads 1`, and works only inside a fresh `/private/tmp` sandbox (`scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:64-82,115-132,149-156`). It pins the production source, focused test, interface, factory, `foundry.toml`, and the four load-bearing OpenZeppelin dependencies; it also hashes the runner itself (`scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:10-62`).

Before each mutant, the sandbox target is restored from the frozen source and hash-checked. The exact mutant source and diff are persisted before Forge runs, and every classification rechecks the canonical source, focused test, dependencies, and runner (`scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:217-275`). The canonical production source is never edited.

## Exact mutants and results

| ID | Mutation | Result |
|---|---|---|
| `deposit_mirror_omitted` | omit authenticated-rights increment | KILLED |
| `deposit_mirror_duplicated` | double-count authenticated rights | KILLED |
| `deposit_mirror_wrong_amount` | authenticate terminal assets instead of measured venue shares | KILLED |
| `deposit_mint_omitted` | omit outer-share mint | KILLED |
| `deposit_mint_duplicated` | mint outer shares twice | KILLED |
| `deposit_mint_wrong_amount` | mint the terminal-asset amount | KILLED |
| `deposit_mint_wrong_recipient` | mint to payer instead of beneficiary | KILLED |
| `deposit_uses_total_physical` | substitute donated physical total for the measured operation delta | KILLED |
| `deposit_mirror_after_mint` | emit the mint before committing authenticated rights | KILLED |
| `withdraw_mirror_omitted` | omit authenticated-rights retirement | KILLED |
| `withdraw_mirror_wrong_amount` | retire terminal assets instead of venue shares | KILLED |
| `withdraw_burn_omitted` | omit outer-share burn | KILLED |
| `withdraw_burn_duplicated` | burn outer shares twice | KILLED |
| `withdraw_burn_wrong_amount` | burn the terminal-asset amount | KILLED |
| `withdraw_burn_wrong_recipient` | burn from receiver instead of owner | KILLED |
| `withdraw_mirror_after_burn` | emit the burn before committing authenticated retirement | KILLED |
| `redeem_mirror_omitted` | omit authenticated-rights retirement | KILLED |
| `redeem_mirror_wrong_amount` | leave one authenticated right unretired | KILLED |
| `redeem_burn_omitted` | omit outer-share burn | KILLED |
| `redeem_burn_duplicated` | burn outer shares twice | KILLED |
| `redeem_burn_wrong_amount` | burn one fewer outer share | KILLED |
| `redeem_burn_wrong_recipient` | burn from receiver instead of owner | KILLED |
| `zero_output_redeem_skips_retirement` | skip outer-share retirement when venue output is zero | KILLED |
| `redeem_mirror_after_burn` | emit the burn before committing authenticated retirement | KILLED |
| `withdraw_delivery_before_rights` | deliver assets before retiring rights | KILLED |
| `redeem_delivery_before_rights` | deliver assets before retiring rights | KILLED |
| `authenticated_value_physical_guard_removed` | ignore physical backing below authenticated rights in value paths | KILLED |
| `redeem_physical_guard_removed` | redeem despite a physical-backing shortfall | KILLED |
| `withdraw_native_delta_guard_removed` | accept a short venue delivery | KILLED |
| `final_receiver_delta_guard_removed` | accept a taxed final-recipient delivery | KILLED |

The exact compile-valid matrix is defined at `scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:277-356`; the terminal gate requires all 30 attempted faults to compile and be killed with zero survivors or errors (`scripts/targeted-mut-synchronous-authenticated-shares-pre.sh:358-366`). No compilation failure is counted as a kill.

## Kill evidence

The ghost oracle begins at zero and updates only from measured venue-share balance deltas around successful operations. It separately checks `totalSupply()`, the authenticated getter, and the balances of each possible beneficiary (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:441-505`). This kills omitted, duplicated, wrong-amount, and wrong-recipient mint/burn faults without deriving the expected answer from either production rights counter.

The distinct payer/beneficiary and donated-surplus scenario proves that terminal-asset and venue-share donations never enter authenticated rights, while third-party exit receivers do not change the owner whose rights retire (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:272-294`). That scenario kills the physical-total substitution and recipient faults.

Callbacks observe deposit and exit state before and after venue custody and final asset delivery (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:296-331,508-526`). The debug-trace assertion separately identifies the authenticated mirror's storage slot and proves its `SSTORE` precedes the terminal's first `LOG3` on deposit, withdraw, and redeem (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:333-353,607-624`). This closes the instrumentation gap where ordinary event-log inspection cannot recover state at the instant an ERC-20 `Transfer` is emitted.

Zero-output full redemption must retire every right even when no terminal asset is delivered (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:355-369`). Physical backing loss must leave rights unchanged while closing value and issuance paths (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:371-402`). Short venue delivery, taxed final delivery, and zero venue-mint faults must roll back custody, terminal assets, receiver assets, and rights despite donated masking surplus (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:404-439,594-600`). These scenarios kill the zero-output, physical-guard, native-delta, and delivery-order faults.

## Equivalent / off-target exclusions

There are no equivalent or untestable mutants in the denominator. All 30 faults compile and change either the independently reconstructed rights state, an externally observable callback/event boundary, a physical-backing gate, a native-asset delta gate, or atomic rollback behavior.

## Evidence integrity

| Artifact | SHA-256 |
|---|---|
| Canonical and frozen `SynchronousTerminal4626.sol` | `78af39b5d845f291c9d1e526007469827fc5aa643c35c5b6187f7f1e7fb8b5c9` |
| Canonical and frozen focused test | `9ce725f935d521f84ad8af5669921afe2e9950fb8bf7ff7de58652c2cc5321cb` |
| Canonical and frozen runner | `508139a460619c05e2aa2e15b64e24c77ed785b6958bd5e9f3adbfc1dc5e1bf2` |
| Evidence `run-meta.txt` | `c480e49d3fd5409c27ce4dfbf81cc5fa8ae66707256cce8161fd32d6c107b225` |
| Evidence `results.tsv` | `edefff10126838cacb458d9711f30b969f1dda359953a025cdc838b3903d30b4` |
| Evidence `logs/baseline.log` | `047e7f95015c3077217bb515ffaf5d6d01a5b3644c79156b964ae87bbdba4f08` |

The evidence directory is `/private/tmp/membrane-synchronous-authenticated-shares-pre.o7s8bf/mutation-results/SynchronousAuthenticatedSharesDerivationPre`. It contains 31 run logs, 30 empty setup logs, 30 diffs, 30 full mutant-source snapshots, the frozen original source, focused test, runner snapshot, result table, and hash manifest.

## Scope

This is a focused pre-edit negative-control campaign for replacing the stored Synchronous authenticated-share mirror with derivation from ERC-20 supply. It establishes that the seven-test harness detects the 30 listed faults against the frozen pre-edit implementation. It does not approve a production edit, claim arbitrary-storage equivalence, prove physical solvency from rights equality, cover another terminal family, replace broader family/integration verification, or constitute independent security review. This self-hardening campaign is a competence floor, not an independent safety proof.
