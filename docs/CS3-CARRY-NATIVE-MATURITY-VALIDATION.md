# Carry native maturity validation

**Date:** 2026-10-16. **Status:** four parent-executed serial native diagnostic runs and a later broader candidate native run passed. Source-keccak/metadata/saved-template consistency checks passed for the four focused receipts, with fresh independent source review and extracted replay complete; the later broader receipt also passed its selected-template verifier as recorded below. Later scoped acceptance checks are recorded below. These results do not establish whole-project acceptance, candidate adoption, a new gas result, or goal completion.

The diagnostic tests the original ledger and the proposed full-close maturity specialization without dynamic test linking. It follows the [reachable-state argument and bounded queue model](CS3-CARRY-FULL-CLOSE-MATURITY-PROOF.md). The fresh native runs do not retroactively authenticate earlier dynamic runs or remove their selected-input/saved-artifact/runtime qualifications.

```text
frozen source + effective-config/import preflight → native tests PASS
                                                    ↓
                    selected saved-template checks PASS
                                                    ↓
                  broader native 284/0/0 + selected checks PASS → acceptance gates OPEN
```

## Observed runs and bounds

Each run exited zero, with zero failures/skips and no disk-guard abort. Each result records all 40 source/config inputs unchanged afterward and the same Forge executable hash before/after. Parent independently verified those maps and raw-log hashes. The author also checked the four result summaries and raw-log SHA-256 values. Times below are wrapper elapsed time, not compilation or gas benchmarks.

| Native diagnostic | Pass/fail/skip | Elapsed seconds | Minimum Data free bytes | Actual result |
|---|---|---|---|---|
| Original all49 | 49/0/0 | 41.041 | 4,846,239,744 | [result.json](/private/tmp/carry-maturity-native-validation-20261016/runs/original-all49-bd2c832bf9864eaa9237495685df24e9/result.json) |
| Candidate all49 | 49/0/0 | 41.984 | 4,838,293,504 | [result.json](/private/tmp/carry-maturity-native-validation-20261016/runs/candidate-all49-430d96f16cb445b0ba5869bd7cfb732e/result.json) |
| Original focused10k | 8/0/0 | 23.716 | 4,844,904,448 | [result.json](/private/tmp/carry-maturity-native-validation-20261016/runs/original-focused10k-54e1dccb017741df87d826d1c45f96e7/result.json) |
| Candidate focused10k | 8/0/0 | 21.275 | 4,840,034,304 | [result.json](/private/tmp/carry-maturity-native-validation-20261016/runs/candidate-focused10k-52f487c40ebe42c2a8057f1b601f4c51/result.json) |

The two all49 runs each select 34 `CuratorCarryLedgerTest` tests, eight `CarryFullCloseMaturityEquivalenceTest` tests and seven `CarryFullCloseMaturityInvariantTest` outcomes. They compile 37 files with Solc 0.8.28. Each of the four invariants reports 256 runs, 12,800 calls and zero reverts. Their six selected action rows report zero reverts/discards. Three ordinary fuzz properties run 256 cases each: bounded lot-model close/refill, exposure-integral segments, and mixed-decimal donation bounds. The other three invariant-suite outcomes are deterministic all-six-action coverage and the two fixture fault detectors. See original/candidate all49 logs at lines 1–6,34–36,80–158.

Each focused10k run compiles 36 files, excluding the invariant test file. It runs **one** fuzz property for 10,000 cases plus seven directed equivalence tests, not eight fuzz properties or a 10,000-run stateful invariant campaign. Both focused logs show the fuzz count at line 6 and the 8/0/0 summary at line 34. The native all49 and focused logs contain no warning or failure entries. These are bounded unit/fixture observations, not an unbounded reachability theorem or a physical production-flow proof.

| Raw log | SHA-256 |
|---|---|
| [Original all49](/private/tmp/carry-maturity-native-validation-20261016/runs/original-all49-bd2c832bf9864eaa9237495685df24e9/forge.log) | `483f39aabbfc8f730f7aa90ddcc26e41337a3972fed8eb14abed750d1200d1a6` |
| [Candidate all49](/private/tmp/carry-maturity-native-validation-20261016/runs/candidate-all49-430d96f16cb445b0ba5869bd7cfb732e/forge.log) | `4872ab6a5f22e1ae2879624948f643293e100e2d77652da23adce5b84ec35c82` |
| [Original focused10k](/private/tmp/carry-maturity-native-validation-20261016/runs/original-focused10k-54e1dccb017741df87d826d1c45f96e7/forge.log) | `3d6d758eaae3149d3106eba4dbae704e1d1b0d1e3c657c893b2568b8f2ea8110` |
| [Candidate focused10k](/private/tmp/carry-maturity-native-validation-20261016/runs/candidate-focused10k-52f487c40ebe42c2a8057f1b601f4c51/forge.log) | `a8c3b5a6a47a56f6a9c0344d221e6c0a1324893b231bd70a6cf1b9604e6e6532` |

## Input and configuration scope

The [prepared diagnostic README](/private/tmp/carry-maturity-native-validation-20261016/README.md:3) specifies 37 Solidity files plus three config files in each project. The two source variants differ only at `CuratorCarryLedger.sol`: original SHA-256 `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`, candidate `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`. The repaired invariant test is `b9026b2ec8f30ae13670a9658a3c2a30609c5588e807ee920a94b4ce2415ca46`. Both 40-file input maps use manifest SHA-256 `44c1c98777cd7c23c25647d7ff61cb22ac7f86e4f85e4d06d4a63d6c11b5c51a`. Forge SHA-256 is `f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07`.

The parent [effective-config preflight](/private/tmp/carry-maturity-native-validation-20261016/preflight-459be73eeb1447019e08d36843a01a94/effective-config-checks.json) queried 111 keys. Frozen-original default to native differs only in `dynamic_test_linking: true → false`. Native original and candidate effective configurations match. Canonical current checkout differs from the frozen closure in auto-discovered remappings: two additional canonical prefixes and the `openzeppelin-contracts/` fallback target. The separate [65-edge import-resolution record](/private/tmp/carry-maturity-native-validation-20261016/preflight-459be73eeb1447019e08d36843a01a94/import-resolution.json) finds the differing prefixes unused in this frozen closure. The effective-config record's `PENDING` import field is historical query-time status, resolved separately for these edges. This is textual resolution evidence for this subset, **not whole-project configuration/dependency identity**.

All four runs used seed `0x5c3`, offline Forge and one worker, with `FOUNDRY_DYNAMIC_TEST_LINKING=false`. The all49 selection is the exact three-contract expression in each result command. Focused10k selects only `CarryFullCloseMaturityEquivalenceTest`. Parent commands from the prepared diagnostic root were:

```sh
python3 run_native.py original all49
python3 run_native.py candidate all49
python3 run_native.py original focused10k
python3 run_native.py candidate focused10k
```

Each invocation used fresh UUID outputs and the unchanged 1.5-GiB Data guard. The runner records inherited override keys and refuses unknown Foundry/Dapp overrides. No canonical configuration bytes, production sources, runtime-size limit or test assertions were changed for this diagnostic ([prepared README:16–35](/private/tmp/carry-maturity-native-validation-20261016/README.md:16)).

## Selected saved-artifact verification and remaining gates

The parent ran the corrected [native verifier](experiments/carry-native-maturity-validation/verify_native.py), SHA-256 `01ee275034332006c4c29d23be8f70b6c9323193a1c08d4785a4d4f4c550221d`, against all four actual receipts. All four checks passed. They cover 16 selected artifacts (5/5/3/3) and compiled metadata source unions of 37/37/36/36 files. The all49 receipts also satisfy the exact logged invariant workload of 256 runs, 12,800 calls and zero reverts per invariant. Fresh nonauthor Sol recheck found no findings after that workload check was added.

The first four verification failures are preserved in the bundle with initial script SHA-256 `25a95cc2a44fbb3e94a75f43458dd242d6a3c88fac91c53fe8c45b7b8e11199a`, failure JSON and metadata diagnosis. Native `CuratorCarryLedgerTest` typed metadata omits an exact two-entry `devdoc.errors` map that exists in raw metadata. The corrected native-only adapter accepts only that observed map omission, preserves raw metadata bytes, and retains the strict source/metadata/raw-CBOR checks. It does not globally drop error documentation or alter historical helper `8b5e1013…`.

Five parent receipt-copy controls failed at the intended checks: reported counter, source pin, exact error-map adapter, raw-metadata CBOR binding and invariant workload. Disabling **only** the workload check accepted the fabricated low-workload receipt copy, isolating that detector. These six expected outcomes are recorded in the bundled `negative-controls/PARENT_CONTROLS.json`, whose origin is [the parent control record](/private/tmp/carry-maturity-native-validation-20261016/parent-negative-controls-c911d5bdd4c641e4a71cc5213de74a48/PARENT_CONTROLS.json). The low-workload copy is not an actual run. This is verifier fault testing, not a Solidity mutation rate or a new protocol execution.

The parent independently verified all 464 [archive](experiments/carry-native-maturity-validation/evidence.tar.gz) member hashes, lengths and original bytes against the [external manifest](experiments/carry-native-maturity-validation/EVIDENCE_MANIFEST.json). Payload size is 24,775,911 bytes. Archive SHA-256 is `37a4127ff0b7587f6f6943fa509f6ece1fa7559c747b974cb87699726ac4084f`; manifest SHA-256 is `a979a5217c377c7a7c02a02bf88cfd7ee018ed1e6cb188efa96a8c9feb011505`. After safe extraction into a fresh directory, all four verifier replays exited zero with 49/49/8/8 observed passes and 5/5/3/3 selected artifacts ([PARENT_REPLAY.json](experiments/carry-native-maturity-validation/PARENT_REPLAY.json)). Replay performed no compiler or EVM execution.

This selected replay closure contains pinned dependency source files and saved artifacts. It requires Python plus `Crypto.Hash.keccak`; it does not contain a standalone compiler/runtime toolchain. Preserve relative archive paths, check every member against the external manifest, and use that manifest's recorded replay command with a fresh output path. Absolute origins remain historical provenance.

The verified conclusion is consistency among these receipts, pinned sources, metadata and selected saved bytecode templates. It is **not installed immutable-runtime byte equality**, independent authentication of bytes actually executed, whole-project validation or authentication of prior dynamic executions. Earlier dynamic-run limits remain historical and unchanged in the [proof memo](CS3-CARRY-FULL-CLOSE-MATURITY-PROOF.md). No candidate adoption, new gas comparison or goal completion follows.

## Later broader candidate native validation

The parent subsequently executed the frozen broader selection in a fresh native project: **284 passed, zero failed, zero skipped across 14 suites**, with 12 ordinary fuzz properties at 256 cases each. No stateful invariant campaign ran in this broader selection; the composition suite's name does not imply one. The newer seven-test maturity invariant suite remains covered by the separate all49 diagnostics above. All 1,445 pinned source/config/dependency inputs matched before and after the broader run. This preserves the frozen epoch rather than refreshing it to newer master/R40 sources. Commands, resource receipts and durable records are in the [broader native integration evidence](experiments/carry-native-integration-validation/README.md).

The parent ran the final broader verifier (`e910310e…`) successfully against the actual receipt. Its checks reconcile all 284 logged test signatures with the metadata-bound ABIs and cover 15 selected saved templates. Their metadata source union is **172 of 290 build-info sources**; the other 118 compiled sources lie outside that selected metadata union. This is not an all-source metadata verification claim. The verifier also checks the unchanged 1,445-input maps, native configuration, source Keccak values and raw-metadata CBOR binding. These remain saved-receipt/source/metadata/template consistency checks, not installed immutable-runtime equality or independent authentication of all executed bytes.

The initial broader verifier failure is preserved. Three additional typed metadata omissions required exact target-specific adapters: `CS3CoverageGasTest`, `ContainmentChainRecallTest` and `R15TrackedAumTest` omit their observed `output.devdoc.stateVariables` maps. The adapter copies only the exact observed raw map into a deep copy of typed metadata when the typed key is absent and both compilation targets match. Raw metadata bytes and the pinned historical helpers remain unchanged; other differences retain strict failure. The earlier exact LedgerTest error-map adapter remains separate. See the [broader evidence record](experiments/carry-native-integration-validation/README.md) for the initial failure, diagnosis, schema controls and final verifier pins.

The older dynamic broader root and its disk-guard exit 86 with zero runtime outcomes remain historical evidence ([original result](/private/tmp/carry-full-close-candidate-integration/integration-parent.json)). Its overwrite refusal, missing RAM/serial/executable guards and dynamic-mode qualifications were not bypassed: the later run used a separately reviewed fresh native runner. The later success does not authenticate that historical dynamic execution or establish general laptop resource safety.

## Later scoped acceptance checks

The [acceptance evidence](experiments/carry-maturity-acceptance-checks/README.md) records additional parent-executed original/candidate regressions: **72 passed, zero failed, zero skipped per variant**, with two 256-run fuzz properties each and no stateful invariant campaign. Saved artifacts have equal ABIs/selectors for 142 targets in the frozen observed original production inventory. Five saved storage layouts are compatible under recursive type-reference comparison; AST/compiler type-ID differences remain recorded. This is observed artifact inventory, not independent declaration completeness or installed-runtime authentication. The parent authenticated all 572 archive members and [replayed the extracted comparator](experiments/carry-maturity-acceptance-checks/extra-regressions/parent-replay/PARENT_REPLAY.json): 142 targets/five layouts and six comparator controls passed, without compiler or EVM execution.

Separate eight-test original/candidate positive runs and six independently compiled controls produced their named expected assertion failures; these are targeted fault observations, not a full mutation percentage or operator-coverage denominator. The dormancy self-test passed 328 activation shapes and the candidate checker passed. The first Apalache attempt instead ended in backend input rejection; it establishes no formal green result. The [published bounded retry](experiments/carry-maturity-bounded-retry/README.md) records TypeScript rewrite controls and a finite isolated compatibility-candidate Apalache result: NoError/no violation found at states 0–3, underlying Node exit 0, alongside the preserved wrapper exit 86 for post-leader Java residue; cleanup completed and the terminal receipt was sealed. Domains and transitions retain the shared `uints(candidate)` filter premise, so this does not independently prove shared arithmetic overflow freedom, complete formal/Solidity correctness or adoption. Canonical QNT remains the original dynamic-range model; the compatibility candidate is isolated evidence. L6 replay remains unaccepted and unpublished, although raw export files now exist. The bounded bundle preserves the whitespace-rejected historical diagnostic log byte-for-byte in its [raw-log archive and member manifest](experiments/carry-maturity-bounded-retry/RAW_LOG_ARCHIVE_MANIFEST.json).

Only Ledger (+57 bytes) and IncentiveFacet (+598 bytes) changed saved creation/runtime template sizes. The facet delta remains unexplained: its 42-source raw metadata is identical and excludes Ledger's implementation; no embedding or optimizer cause is established. Both templates remain within their recorded bounds, but creation lengths exclude constructor arguments and these observations do not complete actual named-size gates. Registry is present; Transmuter remains oversized; Cdp/LtvDisco are outside this paired closure. Candidate production remains unadopted.

Six architecture gas targets remain red. Applicable manual wired-path review, conservation, replay, decimal, coverage, full mutation, actual named-size, formal/spec/CI and remaining acceptance gates stay open. The scoped dormancy pass does not establish whole-project acceptance. Parked owner choices and R45/R46 physical custody/ownership implementation gates also remain open. The candidate remains unadopted; no new gas comparison, economics, production activation or goal-completion claim follows.

The selected bundle is replayable with the stated Python/Crypto dependency and preserved paths, but is not a standalone compiler/runtime closure. Remaining `/private/tmp` links identify original records on this machine. The earlier [committed transaction gas evidence](CS3-CARRY-COMMITTED-GAS-EVIDENCE.md) remains a separate, qualified fixture measurement. These runs make no new gas comparison claim.
