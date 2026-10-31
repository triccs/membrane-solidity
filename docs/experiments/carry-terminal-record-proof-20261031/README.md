# Terminal-record preservation proposal — UNVERIFIED (2026-10-31)

Export only; canonical Lean source is unchanged. The unapplied patch adds exactly
`store_step_preserves_terminal_record` and `run_preserves_terminal_record`
(`ScheduledWorkBinding.patched.lean:249,296`). Given `s id = some d`, `Terminal d.phase`
and a successful StoreStep/Run, the conclusion is `next id = some d`: the complete
abstract Demand, including evidence, survives. All existing definitions,
assumptions, transitions and theorems are preserved.

```
terminal LocalStep → same-key identity / different-key frame → Run induction
executed and observed terminal → positive StoreStep / Run companion controls
legal committed → started → changed record: counterexample without Terminal
```

Source: membrane-solidity HEAD `7a569683d4c4c65cdabb03fc435ed1d9e35e031e`, branch
`test/carry-funding-pagination-gas`; canonical path
`specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean`; original SHA256
`7e23792824cd9ee3977fba1b489594e00cdafa6ce8cc4fd46ca4d3bae8008f42`.
The manifest hashes the five payload files using relative names. It intentionally
does not hash itself. No original-source duplicate, executable runner or native
history bundle is included.

Companion controls are self-contained with the exact patched module prefix.
`TerminalRecordControls.lean:313,370,381` uses a distinct key-1 commitment with
matching demandId; `:394,405,410` adds observed-terminal StoreStep/Run controls;
`:426,433` independently refutes unconditional preservation with a legal-start
witness. `TerminalRecordExpectedFailure.lean:446-447` is the false equality for
that same concrete start. V1 was superseded for control fidelity and unqualified
runner claims, without identifying a theorem bug.

Static evidence only: parent read the actual patch, control delta and README;
independent review found no static blocker. Parent rehashed V1/V2, regenerated
the canonical unified diff (25 additions, no deletions), checked exact embedded
prefixes and ran `git apply --check --whitespace=error` successfully (exit 0).
Retained parent verification metadata is outside this portable export at
`/private/tmp/carry-terminal-record-proof-draft-20261031/v2/PARENT_STATIC_VERIFICATION.json`,
SHA256 `7df5d61e1deb497884edd4e7093b716fe6a1c4fb41f2bb1e250fb3db8becb6c4`.

The portable patch normalizes two empty context markers from a single space to
an empty line for the documentation whitespace gate. Parent isolated replay
checked and applied that transport patch only to a source copy, reconstructing
the exact patched-model SHA256
`95c28ae6e17fe7fe6022189b2efccede74148cfd87d09d205d82acf3cbcb2ec9`.
Canonical source was never patched. Retained replay metadata:
`/private/tmp/carry-terminal-record-transport-replay-20261031/PARENT_REPLAY_RESULT.json`,
SHA256 `b7ecbce0205e086e404a3cc9e6683aa7644324ae21dd51763d8269c06450e107`.

These checks establish source/patch consistency, not Lean acceptance. Fresh
review means a separate agent review of agent-authored artifacts, not an external
audit. No proof, concrete refinement, full Carry, production or policy claim is made.

| Required acceptance | Status |
| --- | --- |
| Static review and patch applicability | PASS only in the scope above |
| Actual pinned Lean/Std positive checks | NOT RUN |
| Exact semantic negative compiler diagnostic | NOT RUN |
| Full current lake project with proposal applied | NOT RUN |

Future acceptance procedure:

1. Verify every manifest payload hash and source provenance; verify the exact
   patched-module prefix of controls and the exact positive-controls prefix of
   the negative file. Inspect for no new axioms, sorry, admitted proofs or other
   proof bypasses, with compiler axiom reports retained when available.
2. Independently establish a real pinned Lean 4.13 binary and bundled Std,
   including exact version, hashes and provenance. Availability is UNESTABLISHED;
   known Homebrew lean/lake are elan proxies. Retain exact inputs, commands,
   diagnostics and exits. Run the patched module and positive controls first;
   all must compile successfully before evaluating the negative control.
3. The negative file must fail specifically because its concrete legal-start
   equality at line 447 is false. Require the actual semantic diagnostic; text
   formatting is UNVERIFIED. Syntax/import/tool errors or arbitrary nonzero exits
   never count. No fake/Python/static pass substitutes for Lean acceptance.
4. After standalone checks, create an isolated task branch with matching canonical
   source (verify original hash), check and apply this patch there, and record the
   actual current input identity/diff. Once the pinned Mathlib dependencies are
   available, run the full CURRENT lake build including the patched module and
   required repository gates. The library's `.andSubmodules` glob includes this
   module (`specs/lean/lakefile.lean:22`). An unmodified-project build does not
   validate this proposal. No adoption or acceptance is implied before these gates.

No compiler, solver, proxy, toolchain download/installation or native verification
was run for this proposal. Canonical Lean source and protocol contracts remain
unchanged; the patch is unapplied.
