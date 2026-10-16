# Full-close targeted fault controls — preparation only

Status: PREPARED / NOT EXECUTED. No Solidity compiler, Forge, mutator, or tests were invoked. These six hand-selected fault controls are not a complete mutation campaign, formal proof, or AOR/ROR/LOR coverage denominator. Compilation is expected from ordinary type-compatible edits by source inspection, but remains unverified.

## Frozen inputs and controls

PREPARATION.json pins the source fixture, all 40 candidate inputs, and the 80 original/candidate files independently checked against MANIFEST_REPAIRED.json. The fixture contains 37 Solidity sources and three unchanged configuration files. FAULT_CONTROLS.json records exact replacement text, baseline source lines, expected assertion locations, patch hashes, and derived faulted-source hashes. Each patch applies independently to the candidate Ledger SHA 49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13; never stack controls.

| Control | Expected existing detector | Distinguishing observation |
|---|---|---|
| F01 omit queue reset | YoungFullClosePreservesHistoryAndEvents | Zero virtual maturity and queue scalars |
| F02 omit mature reset | MixedPartiallyConsumedYoungFirstFullClose | Stored mature exposure is actually nonzero before close |
| F03 wrong maturity event | YoungFullClosePreservesHistoryAndEvents | Exact event payload |
| F04 restart grace | LaterRefillPreservesHistoryAndDownstreamReceiptAttribution | Later refill retains original grace dates |
| F05 append same-time close history | SameTimestampCloseRefillKeepsGraceAndCoalescesHistory | Same-time checkpoint count remains one |
| F06 delete physical backing | YoungFullClosePreservesHistoryAndEvents | Physical array length/content retained |

All test names above have the test_ prefix in Solidity. The exact selectors and line references are in FAULT_CONTROLS.json. F02 deliberately uses the mixed fixture: a fully aged single lot can still have zero stored mature exposure until expiry processing. F04 uses a later refill because a same-time refill can conceal a restarted grace date.

## Proposed bounded parent execution

After reviewing patches, root should exclusively create fresh source-only 40-file case directories (no symlinks, existing outputs, or shared out/cache), verify all pins, then apply one patch and verify its recorded faulted Ledger hash. Keep configurations byte-identical. Reuse the already-tested resource/cancellation primitives of the frozen integration wrapper, not its project-specific main routine. This preparation adds no runner. A reviewed invocation adapter remains necessary before launching anything.

Run an original eight-test and candidate eight-test positive baseline, then the six independent candidate controls serially. For each case the supervised command shape is:

```text
/Users/EBmic/.foundry/bin/forge test --root <fresh-case> --offline -j 1 --fuzz-seed 0x5c3 --fuzz-runs 256 --match-contract '^CarryFullCloseMaturityEquivalenceTest$' -vv
```

Only FOUNDRY_DYNAMIC_TEST_LINKING=false is an intended configuration difference from the frozen canonical settings; record/validate effective environment and inherited overrides. Preserve viaIR, optimizer, remappings, lockfile, and size policy. The focused selector expects eight outcomes and compiles 36 sources, excluding the invariant test, although all 37 sources remain pinned inputs. Do not claim a stateful invariant campaign from this selection. Existing all49 native campaigns are separate prior evidence; optionally broadening fault controls to all49 requires a separate resource decision.

Hard guards: Data free at least 1.5 GiB; prelaunch available memory at least 25%; live memory at least 15%; owned process-group RSS at most 2 GiB; refuse missing probes or competing heavy Forge/solc/Anvil activity. One offline -j1 job at a time. Poll/stream with existing bounded logic; terminate and reap only the owned group on cancellation/resource failure. Require a finite per-case deadline chosen before launch, record it, and classify expiry as inconclusive. No unattended launch while laptop headroom is uncertain. Preserve complete bounded logs, exit status, command/environment, input before/after pins, guard samples, and group-cleanup result in exclusive output directories.

A control is detected only when compilation succeeds and its named existing assertion fails while the contemporaneous candidate baseline passes. Compile errors, resource aborts, cancellation, timeout, missing dependencies, or unrelated failures are inconclusive, not successful detections. A survivor requires examination; do not silently alter tests or infer equivalence. No kill-rate percentage is proposed.

## Supported sandbox assessment

Read formal-verification/references/mutation-method.md before preparation. The repository sandbox anchors REPO_ROOT to its script location (scripts/mutation-sandbox.sh:31), removes its selected sandbox path (:42), copies whole repository directories (:47–62), optionally changes viaIR (:81), prewarms build with ignored failure (:95), invokes unrestricted Forge baseline/mutation commands (:99–110), and copies results into the canonical repository (:114–117). It offers no small external fixture root or these laptop resource/cancellation guards. Therefore do not execute it unchanged for this scope, relocate it casually, or substitute a direct in-place mutator invocation. A full supported campaign needs its own reviewed sandbox adaptation and operator/resource plan.

slither-mutate and slither are absent from PATH. The supported default entrypoint /Users/EBmic/.venvs/slither/bin/slither-mutate exists and is executable, SHA256 505dba5e682a24f8390aa218fa3722e85853ddab6825d2bf03fbf6c9bea353dc; its Python3.14 shebang target exists/executable. This is static availability only; operational health/version was not tested or imported.

The fast read-only disk triage reported Data 97% used / 3.2 GiB available. No deletion, cleanup, deep walk, or compiler launch occurred. Root must recheck headroom immediately before any proposed execution. No production/configuration files were modified by this preparation.
