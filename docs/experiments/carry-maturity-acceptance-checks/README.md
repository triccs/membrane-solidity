# Carry maturity acceptance observations — 2026-10-16

These saved observations concern the unadopted full-close shortcut candidate. They do not approve production adoption, establish portable replay, authenticate installed EVM runtime, or constitute a complete mutation campaign. Evidence was executed and checked by the parent; this directory packages exact copies without rerunning tools (`faults/PARENT_RESULTS.json`, `abi/PARENT_ABI_COMPATIBILITY.json`, `dormancy/PARENT_CHECK.json`).

```text
original/candidate saved ABI artifacts → exact ABI + selector equality
candidate static view → dormancy self-test + live checker pass
original8 / candidate8 → six independent fault observations
symbolic depth3 → backend input rejection → cleanup → inconclusive
```

## Observed checks

| Check | Recorded result | Evidence |
|---|---|---|
| Saved Ledger ABI | 84 artifact ABI entries, 84 metadata ABI entries and 50 method identifiers equal | `abi/PARENT_ABI_COMPATIBILITY.json` |
| Dormancy | Self-test328 activation shapes and candidate checker exit0;196 origin files verified unchanged with exact inventory | `dormancy/PARENT_CHECK.json`, `dormancy/INPUT_MANIFEST.json` |
| Positive regressions | Original and candidate each pass the selected eight-test contract, raw Forge exit0 | `faults/runs/original-positive/result.json`, `faults/runs/candidate-positive/result.json` |
| Fault observations | Each independently compiled control has raw Forge exit1 and its named expected assertion | `faults/PARENT_RESULTS.json`, `faults/runs/*/result.json` |

Saved ABI equality is narrower than storage-layout compatibility: the ABI receipt explicitly records storage layout unavailable/unverified. The selected artifact files are copied exactly, but no independent source↔metadata/CBOR authentication or installed-runtime comparison is supplied (`abi/PARENT_ABI_COMPATIBILITY.json`). Dormancy inputs combine190 frozen candidate contracts with five canonical tracked deployment files and the canonical checker; the source manifest records historical and current HEAD provenance. The full190-contract static snapshot is excluded; its file pins, checker, deployment scripts and outputs are retained (`dormancy/INPUT_MANIFEST.json`).

## Six targeted fault controls

T denotes `test/CarryFullCloseMaturityEquivalence.t.sol`, reconstructed by path through `inputs/VARIANT_MAP.json`. Each control applies separately to candidate Ledger SHA `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`; substitutions and exact patches are retained (`faults/preparation/FAULT_CONTROLS.json`, `faults/preparation/patches/`).

| Control | Named detector / assertion | Observed reason | Other failures |
|---|---|---|---|
| F01 omit queue reset | Young close; T246 |700 !=0 | Five other directed traces and fuzz: stale virtual maturity; mixed trace300 !=0 |
| F02 omit mature reset | Mixed partial close; T246 |700 !=0 | Fuzz:33 !=0; consistent with retained stored mature exposure |
| F03 wrong maturity event | Young close; T230 | First event word1 rather than0 | Five other directed traces and fuzz: same event-payload defect |
| F04 restart grace | Later refill; T85 |1036900 !=100 | Fuzz:527262 !=0; consistent with changed grace preservation |
| F05 do not coalesce close | Same-time close/refill; T66 |2 !=1 | None |
| F06 delete physical backing | Young close; T237 |lot array pruned:0 !=1 | Five other directed traces and fuzz: same deletion; mixed length2 and fuzz length4 |

Secondary failure grouping is source-consistent triage, not independent tracing of every failing execution. Full reasons, fuzz counterexamples, other selected outcomes and raw logs remain in each case receipt/stdout. The qualifying observation is the named existing assertion failing with a contemporaneous positive baseline; no kill-rate percentage or operator-coverage denominator is claimed (`faults/PARENT_RESULTS.json`; `faults/adapter/run_case.py:55-92`). These agent-authored controls and reviews are a competence check, not independent safety proof.

## Failed symbolic attempt

The retained depth-three attempt is explicitly **inconclusive**. Backend stderr reports `Expected a constant integer expression. Found: s["tail"]`; dynamic index-list generation occurs in the original model at `symbolic-inconclusive/carry_full_close_maturity.qnt:38-39,145,216,222`. No uniquely mapped source occurrence is supplied by the diagnostic (`symbolic-inconclusive/quint-verify.stderr:4`). A partial initial-invariant progress log is not successful bounded verification.

Node exited1. The reviewed guard then classified its still-present Java server group as ResourceAbort and cleaned it; the receipt confirms group absence, sealed cancellation cutoff and unchanged pins. Its minimum free memory55%, minimum disk3,468,775,424B and peak group RSS563,167,232B do not show a resource-floor breach (`symbolic-inconclusive/result.json`). Quint's SIGTERM-on-exit server shutdown can lag Node exit; guard source checks residual groups immediately (`shared/run_native_integration.py:287-302`). Treat this as backend input rejection plus owned-group cleanup, preserving the recorded raw classification rather than rewriting the receipt. No successful symbolic proof or new backend-compatible model is included.

## Retained inputs and boundaries

`inputs/VARIANT_MAP.json` maps80 original/candidate path references to41 content-addressed exact byte blobs. It preserves all40 files per variant, including37 Solidity sources and three configurations, without eight duplicate case trees. The only variant difference is Ledger source; the six patches reconstruct each separate control. These are source artifacts, not a portable execution bundle. The adapters retain original absolute paths and tool pins; tool binaries/JARs and their transitive closures are excluded (`faults/adapter/PINS.json`, `symbolic-inconclusive/adapter/PINNED_INPUTS.json`).

`PROVENANCE.json` records origin, bytes and SHA256 for every payload and this README. It excludes itself to avoid self-reference. No complete out/cache directory trees, full toolchain or new symbolic candidate is packaged; selected saved artifacts are retained as described below. The parent checked all119 original payload hashes,117 exact origins and80 input references against41 blobs. The parent also replayed the packaged classifier and interrupt/deadline controls:12 methods pass. Raw local replay logs are in `parent-tooling-replay/`. These scripts retain external pinned helper paths. Packaging ran no Forge, Node, Java or model execution.

## Paired extra regressions and saved artifacts

The parent completed both selected extra-regression runs with72PASS/0FAIL/0SKIP, including two256-run fuzz properties, unchanged1287-file project/origin maps, exact default/native/diagnostic configuration checks and sealed owned-group cleanup. These are additional selected regressions, not a repository-wide test or invariant campaign (`extra-regressions/evidence.tar.gz`, each retained run's `result.json` and logs).

The paired comparator checked all142 production artifact targets in the frozen observed original inventory, exact compiler/settings/ABI/selectors, and five ordered storage layouts using a recursive bijective type-reference mapping. AST/compiler type-ID changes are retained separately; non-ID layout differences refuse success. Inventory completeness is observed artifact completeness, not an independent declaration/AST completeness proof (`extra-regressions/PARENT_ARTIFACT_COMPARISON.json`, `extra-regressions/ORIGINAL_ARTIFACT_INVENTORY.json`, `extra-regressions/compare_paired_artifacts.py:56-95`). The only nonzero saved template-size deltas are Ledger+57bytes and IncentiveFacet+598bytes. The facet increase remains unexplained: its unchanged metadata excludes the Ledger implementation; no Ledger-template embedding or proven optimizer-cause claim is made. This is saved template observation, not installed-runtime equality or a new size-policy gate. The observed inventory includes Registry and oversized Transmuter but excludes Cdp/LtvDisco, so it does not establish full known-trio size acceptance.

`extra-regressions/ARCHIVE_MANIFEST.json` records every archive member's original path, exact bytes and SHA256 plus deterministic generation parameters. The archive retains each run's result/launch/config/test logs,142 production artifact JSONs under `project/out`,126 compiled sources and three configurations under `project`. It excludes unused libraries, all caches and other build outputs. Missing unused automatic-remapping package directories mean this is a saved-evidence/comparator bundle, **not an immediately runnable Forge project**. No portable compiler execution, source↔metadata authentication or installed-runtime authentication is claimed. The parent verified all572 archive members (23,073,766B) against the manifest and exact origins; six packaged synthetic controls passed, and the corrected extracted comparator passed142 production targets/five layouts. Inputs remained unchanged after replay (`extra-regressions/parent-replay/PARENT_REPLAY.json`). No compiler or controls ran during packaging.

The archive preserves these exact run paths for extracted comparator arguments:

```text
runs/original-69a6943fd93c4f459647f10eab9227b8
runs/candidate-8b6baf12e1d14e20a3f58d3d16000334
```

Parent replay history is retained rather than erased: the first extraction check assumed0644 instead of declared PAX0444 and stopped before any member write; the first comparator invocation assumed `runs/original`/`runs/candidate` and failed with FileNotFoundError. Corrected UUID arguments passed. Neither parent assumption established an archive defect or altered the archive (`extra-regressions/parent-replay/PARENT_REPLAY.json`, `parent-compare.stderr.log`, `parent-compare-corrected.stderr.log`). Raw control and both comparator attempt logs are retained in that directory.

The separate parent facet diagnosis preserves the unexplained+598byte result and the evidence against Ledger implementation/template embedding; it is a diagnosis record, not a proven optimizer-cause explanation (`extra-regressions/FACET_SIZE_DIAGNOSIS.json`, `extra-regressions/FACET_SIZE_DIAGNOSIS.md`). No new model candidate or TS evidence is added.
