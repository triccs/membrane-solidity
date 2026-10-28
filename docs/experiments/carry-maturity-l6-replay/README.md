# Carry maturity directed L6 replay evidence

**2026-10-16 — archive and Python replays verified.** The [archive](evidence.tar.gz) preserves 215 regular payloads (12,632,207 uncompressed bytes) in 2,493,740 compressed bytes. The [external manifest](EVIDENCE_MANIFEST.json) records every exact origin, member name, length, SHA256 and deterministic header metadata. Packaging streamed directly into the archive before the parent extracted it for verification. PREPARATION_MANIFEST.json remains unchanged as the historical pre-copy plan; its `copied: false` fields describe that earlier epoch. On 2026-10-16, the parent authenticated all 215 members against exact origins, hashes and headers and safely extracted 12,632,207 bytes. The extracted converter regenerated the fixture byte-exactly (SHA e2cbfba4…), and all seven extracted classifier controls passed. The [parent review](parent-replay/PARENT_PACKAGE_REVIEW.json) and four exact replay logs are retained in parent-replay/. Remaining acceptance gates stay open.

**2026-10-28 resume note.** [Current archive integrity receipt](parent-replay/CURRENT_ARCHIVE_INTEGRITY.json). All 215 historical `/private/tmp` member origins are now absent, so the original-source comparison cannot be repeated. The current archive SHA-256 and all 215 archived member lengths/hashes still match the [external manifest](EVIDENCE_MANIFEST.json); this verifies retained bytes, not present-day origin identity. The parent origin comparison, byte-exact converter replay and seven passing classifier controls above occurred on 2026-10-16 ([retained parent review](parent-replay/PARENT_PACKAGE_REVIEW.json)). Fresh restoration is underway; no 2026-10-28 tests have run at this checkpoint. The event-data runtime negative remains NOT RUN, candidate adoption remains unapproved, and full acceptance gates stay open.

```text
five genuine Quint exports → 43 states → converted expected fixture
                                         ↓
real cloned Ledger: original 5 PASS / candidate 5 PASS
fixture sensitivity: wrong inactive word → Trace4 assertion + four other PASS
                     wrong event data → disk guard before compiler → inconclusive
```

The parent completed and reviewed five actual directed Quint exports with 10/10/7/6/10 states, then converted them after four malformed-input controls. Expected data comes from those ITFs, not renamed Solidity scenarios. The model/driver retain their original finite domains; time/weighted timestamps/integrals scale by 151,200, amounts remain unscaled and D = 4 becomes seven days. This is five directed traces, not exhaustive/full formal verification or an induction proof.

On 2026-10-16, parent-executed native original and candidate runs each passed all five ordinary replay tests. Fresh compiler logs and build-info each report 37 sources. The replay calls the real CuratorCarryLedger through the existing 45-byte clone factory harness and asserts both vault and registry equal the test caller. Each transition checks inactive physical backing, queue/mature scalars, stored tracked/live exposure, grace, history/cumulative queries, maturity views and exact event order/topics/data. Fresh Ledger artifact/layout and 37-source graph are archived evidence; this is not independent authentication of installed/executed runtime bytes.

The wrong-inactive-word case changes ONLY the generated trace 4 step 3 expected cumulative amount 4 → 5 after full close. Root verified raw Forge exit 1, exact `physical cumulative amount: 4 != 5`, other four tests PASS, unchanged 1,242-input maps/log hashes and sealed cleanup. Wrapper exit 0 means the expected invalid-fixture assertion was observed; it is NOT a positive L6 pass or a Solidity mutant/kill-rate result. The separately prepared event-data corruption has not produced a runtime negative observation.

The event attempt `candidate-wrong-event-data-a72eabd6917e453e9b63bd37bbcaf26a` stopped with wrapper exit 86 at 282,243,072 free Data bytes: no subprocess phases, no materialization/compiler/test execution, groups absent and terminal cancellation sealed. Preserve that refusal as inconclusive. The refusal remains part of the record despite later packaging headroom. No heavy job is authorized by this package.

Archive payloads preserve current and before-boolean-validation converter/replay images, current and before-recap native adapter/manifest/control images, five genuine ITFs, malformed copies explicitly labeled derived/invalid, conversion/export/parent control records, terminal native receipts and selected fresh Ledger artifacts/layout/build-info. All seven native classifier controls passed in the retained parent logs; they are tooling checks, not Solidity proof. Immutable raw logs and compiled inputs/selected artifacts are inside the deterministic regular-file-only PAX/gzip; whitespace-offending bytes were archived unchanged, never stripped or waived. No full out/cache directory, unused dependency tree or compiler/toolchain binary is included.

Streaming required at least 200 MiB free before each member and capped the archive at 5 MiB; the minimum observed free space was 357,216,256 bytes. The archive stayed below the cap. This was packaging only: no export, compiler, test or runtime replay was rerun. The parent-native review e0251343… is retained as native/PARENT_NATIVE_REVIEW.json inside the archive. The included compiled 37-source subsets omit unused auto-remapping package contents and full toolchains; this is saved evidence, not an immediately runnable standalone Forge environment.

Candidate production remains unadopted. Coverage, full mutation, further formal/spec and named size/other acceptance gates remain separate. Packaging performed no overview edits, staging, commits, compiler or EVM execution. The separate parent Python conversion/classifier replay completed as recorded above; it establishes no new adoption or whole-system claim. Historical absolute paths in the preparation manifest identify local origins; they do not make a standalone execution environment.

Python-only replay from the safely extracted root uses these source paths:

```text
PYTHONDONTWRITEBYTECODE=1 python3 source/convert_itf.py --itf-dir quint/itf --output-dir <new-absent-output-directory>
PYTHONDONTWRITEBYTECODE=1 python3 native/adapter/test_classifier_controls.py
```

The converter uses only extracted inputs; compare its generated fixture with conversion/converted/CarryL6Fixtures.sol (SHA e2cbfba4…). The seven extracted classifier controls passed using the absolute external guard `/private/tmp/carry-full-close-candidate-native-integration-20261016/run_native_integration.py`, pinned to SHA 07915a15…. They use its bounded scanner without invoking guard main, probes or subprocesses. That local dependency remains required; this is not a standalone portable classifier replay. The native execution adapter has additional absolute tool/helper/source dependencies and must not be invoked as part of these Python-only checks.
