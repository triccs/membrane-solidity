# R44 — drift diagnostics must fail the gate

2026-10-15. The Part 1 pipeline ran its `while` loop in a subshell. Both
stale-source and missing-file branches incremented `drift_count`, but the parent
shell still read zero and printed `check_drift: clean` (original checker blob
`9a8e08d2`, lines 50–93).

`check_drift.sh` now captures rows with a standalone assignment, then reads them
in a loop in the parent shell. The assignment preserves `grep` extraction
failures under `set -e`: status one for an empty/nonmatching map and status two
for an unreadable map. Process substitution would discard those failures.
All existing increments and SHA parsing remain unchanged. A missing source
reference is fatal, as its existing increment requires; the fix does not add a
warning exemption for legacy Rust paths. The existing missing/out-of-range
Solidity checks remain fatal. Pending and unspecified sync markers retain their
existing skip behavior in Part 1.

`test_check_drift.py` tests the actual exit status and diagnostics in temporary
Git repositories: stale changed sources, accumulated rows and references,
missing references, matching plain-hex SHAs, untouched sources, skipped markers,
Solidity bounds, and missing, empty, nonmatching, or unreadable SPEC_MAP. The drift CI job runs `python3
specs/scripts/test_check_drift.py` before its existing checker step. The checker
itself keeps its original interface and does not run fixtures recursively.

The detector must fail against the old piped loop and pass with the parent-shell
loop. Run it against another checker with `python3
specs/scripts/test_check_drift.py --checker /path/to/check_drift.sh`. This supplies
the instance regression, class detector, negative control, and existing-CI
wiring required by the bug-to-hardening protocol.

Validation on 2026-10-15: all 14 fixtures pass against the fixed checker. The
original checker fails four: stale changed source, multiple references,
missing source, and mixed missing/changed sources. In each case the original
prints the diagnostic but returns zero. Shell syntax also passes `bash -n`.
A process-substitution control fails the three extraction fixtures (empty,
nonmatching, and unreadable map), proving the fix does not introduce a new
false-green path while repairing the lost counter.
The parent independently reran all 14 fixed-checker fixtures and the original
checker negative control: 14 passed, and the original failed four. Independent
review also confirmed coverage of the three extraction-error cases. This is
nonproduction CI-tooling evidence; no Solidity or economic policy changes.

With `DRIFT_BASE=HEAD` against the local real SPEC_MAP, the original checker
prints 359 missing-reference diagnostics and exits zero; the fixed checker
prints the same 359 diagnostics, reports `Found 359 drift row(s)`, and exits one.
This is an exposed failure backlog, not a green full-repository gate.

The real repository can now fail on previously printed legacy missing-source
references. Resolving those references requires a separate SPEC_MAP/source-root
migration. This patch does not change references, select a new Rust baseline,
resolve literal `HEAD` markers, or strip Markdown backticks from SHA cells.
