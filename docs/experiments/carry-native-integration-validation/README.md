# Broader native integration — scoped tests and saved-template verification

**Status (2026-10-16): parent run exited 0 with 284 PASS / 0 FAIL / 0 SKIP
across 14 suites.** Corrected and portable artifact verifiers also exited 0 for
15 selected artifacts. Their metadata-source union covers **172 of 290** compiled
sources. The other **118** build-graph sources are outside that selected metadata
union. This is not whole-project or full-system acceptance, installed runtime
equality, candidate adoption, a new gas result, or goal completion.

```text
13 operational controls PASS → preflight PASS → actual tests 284/0/0
                                                   ↓
5359 verifier FAILED → bd631 corrected PASS → e910 portable PASS
                                      selected templates: 15 artifacts, 172/290 sources
```

## Actual parent run and limits

[Terminal receipt](runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5/result.json)
and [raw test stdout](runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5/forge-test.stdout)
record wrapper elapsed time 422.506429 seconds, sampled minimum Data free
3,597,840,384 bytes, sampled minimum memory free 32%, peak sampled owned-group
RSS 2,085,109,760 bytes, and maximum sample gap 0.539111 seconds. All 1,445 input
and template hashes remained unchanged. Groups were absent at finalization, the
terminal cutoff was sealed, and no cancellation occurred. These are observations
of one guarded run, not guarantees about every instant or future laptop safety.

There were **12 ordinary fuzz properties at 256 cases each and no stateful
invariant campaigns**. `CompositionInvariant` in a suite name does not imply
an invariant workload. The newer seven-outcome maturity invariant suite was not
added to this frozen broader selection. The broader count is 284, not merely the
earlier 212-fixture subset. The input epoch is not refreshed to newer master/R40.

The wrapper uses offline `-j 1`, a 1.5-GiB Data floor, free-memory floors of 25%
prelaunch and 15% live, and a 2-GiB aggregate owned-group RSS ceiling. It refuses
missing probes, visible foreign heavy jobs and inherited Foundry/Dapp overrides.
Signal handlers record pending cancellation. Explicit checks own cleanup and
seal finalization only after owned groups are gone. Bounded streaming logs refuse
complete counters if byte/retention limits are exceeded.

## Small controls and frozen code

[The parent operational record](parent-guardrail-tests-05579ebcee6044d99f4257811f0569d0/PARENT_RESULT.json)
and [raw log](parent-guardrail-tests-05579ebcee6044d99f4257811f0569d0/tests.log)
record **13/13** synthetic operational controls, exit 0 in 0.717 seconds. They use
mocked resources and explicitly owned harmless Python sessions, without Forge.
All three copied Python control suites were then rerun: **24/24 passed**
(13 operational, four first-seen identity and seven schema controls). Their
[results and three raw logs](parent-packaged-controls/PARENT_RESULTS.json)
pin unchanged code bytes before and after execution. The schema controls import
the pinned helper and require `Crypto.Hash.keccak`; these are Python controls,
not an entirely standard-library-only test closure.

| Code | SHA-256 |
|---|---|
| [Wrapper](run_native_integration.py) | `07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89` |
| [Prepared README](PREPARED_RUNNER_README.md) | `3515983eb18998d1e40da55cee2be0659085494399b3f2a60041aa0bb2cc72b9` |
| [Final portable verifier](verify_native_integration.py) | `e910310e613a30c694c2a7ac0c1f9fa48336e8acb4a3c91e06413cdfdbe54a8d` |
| [First-seen controls](test_verify_native_integration_first_seen.py) | `622c9b6952e109fdb870fe18ac36167eea7e343fc5c49358429bb4f3a852b58e` |
| [Operational controls](test_wrapper_guardrails_parent.py) | `761cb55b1aa5d88f0ae7cc406ee48b3ae2ec84c13357f35429caa3274991393e` |

The seven-control source, [test_verify_native_integration_state_variables.py](test_verify_native_integration_state_variables.py),
is pinned in the manifest. All three Python control files remain beside their
code. The recorded commands are:

```sh
python3 docs/experiments/carry-native-integration-validation/test_wrapper_guardrails_parent.py -v
python3 docs/experiments/carry-native-integration-validation/test_verify_native_integration_first_seen.py -v
python3 docs/experiments/carry-native-integration-validation/test_verify_native_integration_state_variables.py -v
```

## Separate verifier epochs

The [5359 historical verifier](history/verify_native_integration-before-state-variable-adapter.py)
and [failed result](runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5/artifact-verification-parent-initial.json)
remain unchanged. [The diagnosis](metadata-diagnosis.json), SHA-256
`1f4e15452b2731c262203ed8579aa817c4d9a3b65f98aab99fda736426906346`,
found 12 strict matches and only three typed `devdoc.stateVariables` omissions:
`CS3CoverageGasTest`, `ContainmentChainRecallTest`, and `R15TrackedAumTest`.
There were no source/settings/Keccak or raw-metadata CBOR differences.

The [bd631 successful epoch](history/verify_native_integration-bd631-success.py)
uses exact target/map adapters without changing raw metadata. Its
[parent result](runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5/artifact-verification-parent-corrected.json)
passed. The final `e910…` verifier adds only optional `--helpers-root` resolution
for the same pinned `8b5e…` and `01ee…` helpers. Its separate
[parent portable result](runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5/artifact-verification-parent-portable.json)
also passed. Root read the actual correction and a fresh nonauthor source review
found no findings. Both successful checks cover 284 test names, 15 selected saved
artifacts, 172 metadata-source hashes, the 290-source build graph, and 1,475
first-seen checked files unchanged. They establish saved-template consistency,
not immutable installation or independent authentication of executed bytes.

## Refusals, restoration and replay closure

The earlier [572d7 probe refusal](runs/candidate-native-integration-572d7a21e1a3446e88ce1220d28185ba/result.json)
(exit 86, PermissionError) and [606b8 missing-dependency refusal](runs/candidate-native-integration-606b8a3ea6dc463ab8b2eb1e2cf78718/result.json)
(exit 2) occurred before tests. [Restoration](dependency-restoration/canonical-dependency-restoration-13c1ef5b909643ab8002f00864a3cd07.json)
exclusively created 50 forge-std and 726 upgradeable pinned files, 5,682,229 bytes,
from the local primary checkout. No existing file, Git metadata, config or
remapping was overwritten. [The parent recheck](dependency-restoration/PARENT_DEPENDENCY_RECHECK-1d2c714559d7421fb2b8185c8453c213.json)
verified all 1,231 dependency pins. The actual run's preflight passed 290 sources,
872 import edges and all three config queries.

[evidence.tar.gz](evidence.tar.gz) preserves all 1,445 project input files,
15 exact selected artifacts, build-info, receipt/log/config/import records, the
frozen source manifest and final verifier plus pinned helpers. It excludes other
production artifacts, whole caches and compiler binaries. [The external per-member
manifest](EVIDENCE_MANIFEST.json) pins exact origins, byte lengths and SHA-256.
Safely extract into a fresh directory after checking every regular member against
that manifest. Reject links, path traversal, missing or extra members. Then use:

```sh
python3 extracted/verify_native_integration.py   --receipt-dir extracted/receipt   --manifest extracted/SOURCE_INPUTS.json   --helpers-root extracted/helpers   --output fresh-result.json
```

Replay requires Python and `Crypto.Hash.keccak`, already required by the pinned
helpers. It performs no compilation or EVM execution and needs no external
project input files. It is not a standalone compiler/runtime toolchain. Absolute
paths in copied reports remain provenance. [The completed parent replay](PARENT_REPLAY.json)
authenticated all 1,493 members against the manifest and original bytes, safely
extracted them, and ran the portable verifier using only extracted inputs and
helpers. It exited 0 for 284 tests and 15 selected artifacts, with metadata union
172/290 and all 1,475 checked files unchanged. Replay performed no compiler or
EVM execution. The copied Python controls also completed 24/24 as recorded above.

Compiler/toolchain closure, installed immutable-runtime equality, the executed
bytes and whole-project acceptance retain their separate limits. Six architecture
gas targets, parked owner choices and R45/R46 physical gates remain open. No
production Solidity, config, economics, new gas claim or adoption changed here.
