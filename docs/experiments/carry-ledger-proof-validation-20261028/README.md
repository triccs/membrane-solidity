# Carry Ledger proof validation and distinct v2 calibrations — 2026-10-28

**Parent verified 2026-10-29.** The root inspected the changes, verified all 213 archived members and current origins, and checked four direct dependencies. Twelve portable controls pass. The same 39 regression methods reproduce the old failures and pass with the corrected checker. Native results remain separate calibration evidence. No campaign score, acceptance-gate closure, economic decision or candidate adoption follows.

```text
older a2e/core5c → ROR468 c394/a23 → deterministic witness, incomplete execution
proof repair → old39 RED / repaired167 PASS → real42/51 compatibility review
new d5e/aa1e → LOR1063 fdc4/2ac5 → 65 PASS + 1 deterministic FAIL, all66 run
old LOR8493 → resource refusal / no after-control / zero credit, unchanged
```

## Separate evidence epochs

The older v2 ROR468 case is exact receipt `c39455d8…`, parent runtime review `a23b1883…`, executor a2eca273/core5c42672a. Pristine before/after each passed66 bodies. Four deterministic mutant bodies failed, six setups failed and62 planned bodies did not run. This is one unique named-body calibration credit under v2, not complete test execution. The decimals78 body failed its invalid-decimals wrong-error assertion before valid retry. Independent parent byte checks are separate from weaknesses later found in reusable proof helpers.

Proof hardening retains exact beforeimages, diff, final core `aa1ee58a…`, executor `d5e7de73…`, and the same39-test source SHA `73d29a09cdd806a13a4a69d67464ebf6ed64623639c8fc264a7bfd059fcb3414`. Parent old-module result `4297c3cc…` records39 methods,45 assertion failures and13 errors. Errors include old missing-config-helper API absence and malformed-shape exceptions, not malformed-proof acceptances. Parent repaired-module result `46d6426d…` records167 passing pure controls: final39 plus prior128. Parent real42-source/51-contract compatibility report `7d0a87d7…` and four-malformed-proof review `17d048cc…` remain distinct non-native checks.

The earlier old-module run `7a9d455e…` used source1f179 and reported44 failures/14 errors. Its positive collect-proof fixture hit the Mac temporary-path symlink guard, while the negative fixture could pass for the wrong reason. Historical source1f179 is recovered byte-exact by reversing the one documented temp-directory change from final73d29 and checking its known hash. Recovery provenance is retained. It is not substituted for the final old/new comparison. Production no-symlink guards were never relaxed.

The new proof-hardened LOR1063 case is exact receipt `fdc49728a47d6f9e1634b8f391f76c205173465686712a576194713fabf7fd88`, parent review `2ac59dae55e33d653acdcf5df63bf121ef1a9d029a96a74b6a6d6fce07d464d6`. It is terminal0 DETECTED:65 mutant bodies PASS, one deterministic nongas body FAIL, all66 bodies executed, no setup failures. Pristine before/after each passed66 with three fuzz functions256 runs each and seed0x5c3. All1,246 physical inputs restore, both50-artifact prunes are authenticated, compiler source42/settings/selected artifact and cleanup are verified, with no resource error. Fresh parent/non-author review found no runtime contradiction. This is another individual calibration, not a campaign percentage.

Old LOR1063 receipt `8493a652…` remains resource-refused INCONCLUSIVE/no positive after-control/zero credit. Old strict0e7 refusals remain published unchanged at bcb8691b. No historical receipt is reclassified by the newer oracle or proof checks.

Both reviewed v2 cases have no authenticated fuzz-failure candidate and award no fuzz credit. The capture code and three pinned primary Rust sources with matching MIT license are retained. **Fuzz-only evidence stays INCONCLUSIVE:** no accepted exact pristine replay observer is implemented. Fixed seed, cached input and overall PASS do not establish accepted evaluation of the exact counterexample. The Astra memo is a bounded technical review and forward policy discussion, not an owner/economic ruling.

## Storage and dependencies

The archive contains 213 members and 15,887,933 uncompressed bytes. Its largest member is 2,225,611 bytes. Compressed size is 6,506,659 bytes, SHA `6c1975f96830b93d704520849fb0af3f2f78be809b3f4804663108e92c45b8d0`. Packing observed at least 2,246,594,560 free Data bytes. Limits remain 32MiB/member, 128MiB uncompressed, 64MiB compressed and a 1GiB packing free-Data floor. `SOURCE_SELECTION.json` records exact origins, hashes and source epochs.

New LOR gzip `98ac6e36…` losslessly expands to26,159,040 compiler bytes SHA `b66b433f09cd4dfc3de3634ec90ee23158c32e279690c824334ff33bbce3dbf9`. During plan preparation, streamed decoded chunks were compared against the stopped run's protected raw CoW snapshot and matched exactly. Original preservation metadata `a26c1f9a…` is retained, while `STOPPED_LOR_SHARED_COMPILER_STORAGE.json` resolves its raw bytes through the new gzip. The raw26MB is not duplicated. Distinct-inode APFS CoW is not physical independence. Restoring historical paths requires explicit lossless decompression and identity checks.

New pristine-after full compiler e066 and selected Ledger353fc resolve exact protected members already published in f5707a08. No current mutable workspace output is archived. Default evidence verification uses archived or selected frozen bytes, never historical mutable paths.

Direct dependencies are the authenticated sibling packets [036 inventory](../carry-ledger-corrected-inventory-20261028/README.md), [e040 sources/native66](../carry-ledger-boundary-validation-20261028/README.md), [f570 calibration](../carry-ledger-calibration-20261028/README.md), and [bcb strict cleanup](../carry-ledger-refusal-cleanup-20261028/README.md). Their manifests/reviews and archive hashes are selected. Their existing transitive dependencies remain applicable for complete framework availability. No executable binary is included, and native replay requires reviewed relocation.

`STORAGE_CLEANUP_RECEIPT.json` is the finished cleanup receipt SHA6c934f27, with the exact evidence-only script `STORAGE_CLEANUP_SCRIPT.py` SHAb831b3cc. Neither should be executed as part of portable verification. These are supplemental evidence of the completed cleanup, not a claim that an earlier proposal had already run.

## Reproduce the parent checks

```sh
python3 -B verify_evidence.py
python3 -B test_portable_controls.py
CARRY_PROOF_STAGE="$(mktemp -d /private/tmp/carry-proof-replay.XXXXXX)"
tar -xzf evidence.tar.gz -C "$CARRY_PROOF_STAGE"
python3 -B replay_proof_controls.py --root "$CARRY_PROOF_STAGE" --epoch old
python3 -B replay_proof_controls.py --root "$CARRY_PROOF_STAGE" --epoch new
```

Run extraction only after archive verification, into the fresh private directory shown. These replay commands need no historical source paths. The parent also ran them from the archive successfully, recorded in `PARENT_ARCHIVE_REPLAY.json`. Local preparation commands `verify_evidence.py --selection SOURCE_SELECTION.json` and `prepare_packet.py --stage <fresh-path>` require the original selected paths.

The old replay is expected RED; separate API/shape errors from actual acceptance failures. The new replay should pass all39, using the identical test source and injected old/new modules. This is pure Python fixture replay, not native reproduction. The driver never invokes compiler/native entrypoints. The portable controls exercise archive rejection and honest receipt completeness, credit units and fuzz restrictions. They do not establish a general campaign oracle.

The parent separately authorized streaming after script review and successful controls. Default `verify_evidence.py` now validates the archive and four direct dependencies. Optional `--check-origins` requires exact origins. The independently pinned earlier strict verifier also passed all 213 members and current origins. See `PARENT_REVIEW.json` and the retained parent logs. The old-replay log is losslessly compressed as `PARENT_REPLAY_OLD.log.gz`, preserving its original whitespace. `PREPARATION_FILES_SHA256.json` preserves the author preparation snapshot, including the earlier unrun README hash. It is historical preparation evidence, not the current publication manifest.
