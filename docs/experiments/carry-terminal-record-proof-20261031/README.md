# Terminal-record preservation packet — UNVERIFIED (2026-11-02)

This version repairs the owner's existing Lean model for the pinned Lean 4.13
check and keeps its complete legacy property set. It separates the compatibility
repair from the two proposed full-record preservation lemmas. No compiler
acceptance is claimed for the repaired files. The current project source contains
the full repaired model; this packet is an auditable replay of that source.

```text
EA0 original legacy model
  └─ LEGACY_COMPATIBILITY.patch → corrected legacy baseline (compile FIRST)
       └─ PROPOSED_TERMINAL_RECORD.patch → full model (+ exactly two lemmas)
            ├─ positive controls: executed / observed; same / different key
            └─ negative: legal committed → started changes the complete record
```

## Initial compiler failure and evidence limits

The first real Linux Lean 4.13 check failed in
[run 41453537747, job 125304416062](https://github.com/triccs/membrane-solidity/actions/runs/41453537747/job/125304416062).
The first standalone patched-model compilation failed. Its retained diagnostics
report a record-update parse error at old line 113:52; unknown `next` identifiers
at 193, 194 and 219; failed start-evidence reductions at 205 and 212; and a reserved
`prefix` parse error at 280 followed by `Run` elaboration failures. These are
observed diagnostics for the original patched model, not acceptance or rejection
of the new compatibility repair. The reduction and `Run` errors may be downstream
of earlier parsing errors; that diagnosis remains provisional until recompilation.
The original legacy baseline was not independently typechecked in that run.

Immutable initial artifact retained by the parent:
`/private/tmp/carry-terminal-ci-run41453537747-20261102/artifact.zip`, SHA256
`b31890b0ffb88d7a8436da1dc2d60d851416966ea4d7e3a38413adba60364d45`.
Within it, `standalone-ScheduledWorkBinding.patched.stdout` has SHA256
`aceb867d8e622490602e4e2d535b3061a18d9e3673580c2aa24d63e95af30d11`.
The initial artifact is unchanged. Positive controls, the semantic negative,
project compilation and axiom reports were not established after that first
failure. A nonzero compiler exit on syntax or an unresolved name never counts
as the intended semantic negative.

## Second compiler failure and minimal binder repair

[Run 41458755223, job 125322083628](https://github.com/triccs/membrane-solidity/actions/runs/41458755223/job/125322083628)
checked revision `fa7719d58af1052557d276957e455d1cfe9ae051` and failed first on
the corrected legacy baseline, SHA256
`768ddf1fc4d81fe59feb66be7a2e14aa87c00c35a1726a4181eabdf82f2c95ce`.
Actual Lean 4.13 diagnostics at 196:50 and 220:68 say the three-name `admit`
pattern bound `hAdmission` to a `Demand`, rather than the fourth constructor
field's `Admission` proof. This revision changes only those two case patterns to
`admit c _ _ hAdmission`; theorem statements and proof terms are unchanged.
Full model, controls, semantic negative and project compilation were not reached
in the second run. This new binder repair has not been compiled.

The immutable second artifact is
`/private/tmp/carry-terminal-ci-run41458755223-20261102-triage/artifact.zip`, SHA256
`8438931dbd4671c9d4970c9744eacad767279bd955c6afd9bb8c3a91d9ff6285`;
`standalone-ScheduledWorkBinding.baseline.stdout` has SHA256
`10263e7f3a170fdc75f3c8e971559e83a1dbec0f99258c980cef838e5fd95241`.
The parent independently verified all 89 artifact entries and retained its record
at `/private/tmp/carry-terminal-ci-run41458755223-parent-20261102/PARENT_FAILURE_VERIFICATION.json`,
SHA256 `7756c4a3d31c171aace915e13b17a3843f37d75495bee278bc1ba2418d3ac461`.
Neither failure artifact is modified by this repair.

## Source lineage and compatibility scope

The original legacy source is copied byte-for-byte from proposal commit
`ea0e97ebc9039e055b596ad2c1e01bf624e30af4` at
`specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean`; SHA256
`7e23792824cd9ee3977fba1b489594e00cdafa6ce8cc4fd46ca4d3bae8008f42`.
That proposal preserved source provenance HEAD
`7a569683d4c4c65cdabb03fc435ed1d9e35e031e`, branch
`test/carry-funding-pagination-gas`. The original exported packet, including its
README and manifest, remains available in Git at the full EA0 commit above.
The old patched-model SHA256 was
`95c28ae6e17fe7fe6022189b2efccede74148cfd87d09d205d82acf3cbcb2ec9`.
This directory versions the repaired packet on `test/carry-terminal-record-preservation`.

`LEGACY_COMPATIBILITY.patch` changes only structure-update field layout, bound
identifier spelling (`next` to `successor`, `prefix` to `history`), and two admission
proof branches. Those branches infer the constructor result from its Admission
proof and lift its existing equality through `some`, avoiding a fragile branch
binder reference. It changes no
legacy theorem statement modulo alpha-renaming, assumptions, definitions' values,
Trust or NativeChecks obligations, or successful transitions. In particular, it
retains all admission, conflict, start-evidence, terminal-identity, observed-caller,
frame and StoreStep/Run admission-preservation properties. The baseline contains
no new terminal-record lemma. Its compiler status is UNVERIFIED.

`PROPOSED_TERMINAL_RECORD.patch` applies to that corrected baseline and adds only
`store_step_preserves_terminal_record` and `run_preserves_terminal_record`.
Given `s id = some d`, `Terminal d.phase` and a successful StoreStep/Run, each
concludes `successor id = some d`. This preserves the complete abstract Demand,
including evidence. It does not narrow the property to selected fields or add an
assumption to make the proof succeed. The source still models successful local
transitions only and retains all original applicability limits. No economic,
production-policy, EVM-refinement, native rollback or complete Carry claim follows.

## Portable payload and controls

The packet has exactly eight payloads plus `MANIFEST.json` (nine files):

| Payload | Role |
| --- | --- |
| `ScheduledWorkBinding.original.lean` | Immutable original legacy source from EA0 |
| `ScheduledWorkBinding.baseline.lean` | Compatibility-corrected legacy model; must compile first |
| `LEGACY_COMPATIBILITY.patch` | Original → corrected baseline |
| `PROPOSED_TERMINAL_RECORD.patch` | Corrected baseline → full model; two additive lemmas |
| `ScheduledWorkBinding.patched.lean` | Exact full project model |
| `TerminalRecordControls.lean` | Exact full-model prefix plus positive suffix |
| `TerminalRecordExpectedFailure.lean` | Exact positive prefix plus same-file false equality |
| `README.md` | Provenance, failure scope and acceptance procedure |

The manifest hashes those eight relative payload names and excludes itself.
It records the negative control's actual `decide` line and fixed proposition.
The positive suffix is also the exact project companion after its model import.
Standalone negative controls embed that suffix in the same file, so they do not
rely on importing private declarations from another module.

Both terminal phases have same-key reconciliation and retry, different-key
admission and multi-key Run controls. The distinct key-1 commitment has
`input.demandId = 1`; key 0 uses `input.demandId = 0`. The independent legal-start
counterexample uses neither new preservation lemma: it proves unconditional
full-record preservation false and supplies the concrete changed record used by
the negative control. The negative proposition remains exactly
`startedStore 0 = some committedDemand`.

## Acceptance procedure and current status

| Required check | Status for repaired packet |
| --- | --- |
| Original hash, exact prefixes and two patch replays | Structural checks only; not compiler acceptance |
| Corrected legacy baseline with pinned Lean 4.13/Std | NOT RUN |
| Full patched standalone model and positive controls | NOT RUN |
| Exact semantic negative at manifest line | NOT RUN |
| Current project modules, full lake build and axiom reports | NOT RUN |

1. Verify original Git provenance, every manifest hash, exact file inventory,
   project-source equality and the embedded prefix/suffix identities. Replay the
   compatibility patch, then the additive proposal patch in an isolated source
   copy. Check that every original legacy theorem remains in the baseline and
   that only the two full-record lemmas are added to the full model.
2. Use the real pinned Linux Lean 4.13 toolchain and its Std. Retain binary/input
   identity, exact commands, diagnostics and exits. Compile the corrected legacy
   baseline first; then the full standalone model and positive controls. A failed
   earlier stage blocks all later acceptance claims.
3. Require the negative control to fail specifically because `decide` rejects its
   fixed concrete false equality at the actual manifest line. Retain that actual
   semantic diagnostic; arbitrary errors and nonzero exits are insufficient.
4. Compile the actual current project model and imported companion, then run the
   full current `lake build` with pinned dependencies. Retain axiom reports and
   check that there are no new axioms, sorry, admitted proofs, native-decide
   bypasses or weakened assumptions. The companion is an import plus the same
   corrected positive suffix; the standalone negative stays separate from the
   project build.

Only pure source/patch/diff checks were run locally for this repair. No local
Lean/compiler, proxy, installation, download or native verification was invoked.
The two failing CI runs remain the real compiler observations until this fresh
reviewed revision is run. No adoption, proof acceptance or merge is implied.
