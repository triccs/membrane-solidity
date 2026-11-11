# Factory verification: one entrypoint, one packet

`scripts/verify.sh` runs the gates and writes `verification/packet.{json,md}` (git ignores
it): sha, branch, dirty flag, timestamp, verdict, and per gate the command, status, exit
code, duration, reason and last 20 output lines. Full logs: `verification/logs/`.

## How an agent uses it

1. Before you say "done", run `scripts/verify.sh` (`--quick`: nothing compiles, ~20 s).
2. Read `packet.md`; quote the verdict and per-gate statuses, not a summary of them.
3. Read the `NOT_RUN` list. A green `--quick` says nothing about the build, EIP-170 sizes or
   tests; those need `--full` (forge build + all test chunks). Without it, say **unverified**.
4. The verdict is PASS only when no blocking gate is `FAIL` or `ERROR`. Advisory gates
   (`forge fmt --check`, coverage completeness) report a status but do not set the verdict.
   A gate that did not execute is `NOT_RUN` and has a reason. It is never `PASS`.

`--list` prints the gate table; add a gate as one `default_gates` line:
`name|modes|advisory|tools|notrun_exit|depends|command`.

## The bug-to-guard loop (`audit/guards.jsonl`, `scripts/check-guards.py`)

There is one row for each known finding: `id`, `source` (file:line), `class`, `severity`,
`status` (guarded / unguarded / by-design / wont-fix), `guards` (test, invariant, gate,
certora, quint or halmos, plus path and symbol) and `note`.

- **When you fix a bug, add or update its row with a real guard.** The guard is a test,
  invariant or rule that fails when the bug comes back. Then run `scripts/check-guards.py`.
- The checker fails when a guard path is missing, when a symbol is not declared there, or
  when the schema is broken. It also enforces a ratchet against
  `audit/guards-baseline.json`: the unguarded count must not rise, and the total must not
  fall. When you lower the unguarded count, run `--update-baseline` to lock it in.
- A new finding that has no guard yet goes in as `unguarded`. Do not invent a guard.
- A listed guard must fail if the fix is reverted. If it only pins part of the fix, say
  PARTIAL in the note. If it pins none of it, move the row to `unguarded`. That
  correction, and newly added unguarded findings, are the only reasons the unguarded
  count may rise. Re-baseline with `--update-baseline` and name each row in the commit
  message.
- Port-only design intent is `by-design`, never `unguarded`. See
  `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`.
- Ids: `CDP-C-1`, `LQ-3`, `A07-H2` (from `artifacts-2026-07/01-FINDINGS.md`), `REG-Bug09`
  (from `test/regression/` headers). These have no row because they are not bugs: PTS-7 and
  PTS-14 (RESERVED), the LiqQueue "Loop DoS" restatement of #16, R40Gas and R22.

## Implicit state machines (`scripts/check-state-machines.py`)

The checker parses every `enum` in `contracts/` and every state-like storage flag. A flag is
a contract-scope `bool`, enum-typed or `mapping(=>bool|enum)` variable, or a bool or enum
struct field. For each enum it counts the transition sites (assignments and returns of a
member) and the references in the test, invariant and formal corpora. When the invariant
and formal references total 0, it marks the enum **UNCOVERED**. The ratchet in
`audit/state-machines-baseline.json` stops the UNCOVERED set from growing. It complements
`scripts/state-machine.py`, which checks the curated `machines.json`.

## Limits: what these checks do not prove

- A reference count only shows that a name appears. It does not show that a property
  constrains the transitions. Enums that share a name (`WithdrawAs` ×3) share their counts.
  Quint renames members, so only the type name matches there. A `uint8 status` field is
  not detected. Some enums are input selectors, not lifecycles. Use UNCOVERED as a to-do
  list. It is not a proof.
- The guard check proves that the test **exists**. It does not prove that the test passes
  or that it really pins the bug. Only `--full` runs the tests. The guard rows were written
  from evidence and spot-checked by hand, but they are judgement calls (see each `note`).
- `--quick` marks selector conformance `NOT_RUN` when the `out/` artifacts are missing.
  Certora, Quint, Lean, mutation and drift checks run only in their own CI workflows.
