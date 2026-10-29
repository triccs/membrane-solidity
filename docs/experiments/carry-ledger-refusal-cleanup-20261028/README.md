# Carry Ledger strict refusal and cleanup evidence — 2026-10-28

This packet preserves three **strict INCONCLUSIVE** ROR468 execution epochs. Each wrapper returned2 and awarded zero semantic credit. It validates restoration and the newest cleanup/post-control behavior. It does not publish a mutation score, promote a future witness oracle, close an acceptance gate or adopt the candidate.

```text
old8fc:  before66 → mutant4body+6setup failure → NO after → INCONCLUSIVE
c1b:     before66 → same refusal → resource abort/NO after → INCONCLUSIVE
new0e7:  before66 → same refusal → restore → after66 PASS → INCONCLUSIVE
```

The newest exact receipt is `0e7cb8708712e539b59713bb21432d1ddf8b4484c3b3770e70f0c583a27adcd8`. Parent runtime review SHA `f50f082da2b3fcc400dcd989f6782424f670cd778a86aaba6dbf61e053245f46` validates cleanup without semantic credit. There are four named mutant body failures, six setup failures and62 planned bodies not run. The decimals78 body fails because `UnauthorizedFactory()` differs from expected `InvalidDecimals(78)`, before its valid retry. Do not describe all four as failures of valid initialization.

Both newest pristine controls pass all66 named bodies, including unchanged gas benchmarks and **three** fuzz functions with256 runs each. Their commands retain fixed seed `0x5c3`. The mutant compiler returns0 with the authenticated42-source graph. The strict parser refuses its incomplete body inventory. The newest run then restores all1246 physical input hashes, authenticates both50-artifact prunes and completes the positive66 after-control. Process groups are gone, cutoff sealed and no resource, timeout or identity error occurs in this newest epoch. The old resource-refusal epoch remains unchanged.

Only source snapshot `refusal-cleanup-source-freeze-0668e8f989bb4a109a52b96977e68bae` is used for the strict4569 executor. Earlier593/1ed72/879 beforeimages authenticate earlier attempts. Current mutable top-level executor files and future witness-oracle code/results are excluded. Parent72/80/95 pure-control sources/results/raw logs are retained as separate epochs. The95-control invocation comprises six modules. No additional calibration credit is inferred from controls.

## Compiler bytes and storage

Both old and newest full mutant compiler outputs are retained as gzip containers. Their containers differ: old compressed SHA `27dd2f5f…`, newest `5f717076…`. Each losslessly yields the same26,159,040 bytes with SHA `859a036a762fadfdc09954c74c5508ae4c24f26528440cc2faab6dec4ac96486`. The c1b shared-storage descriptor resolves the old gzip instead of duplicating it. Original receipts/proofs/historical loose-file paths remain unchanged. Default verification decompresses with a32MiB bound and authenticates actual source hashes, settings, AST presence and selected Ledger ABI/layout/rawMetadata/bytecode/reference maps. Historical loose paths require restoring exact bytes before origin checks or native reuse.

Newest pristine-after full build-info SHA `e066095c55d014d7e1e69a19ea41d9f9d3af96324f3d76ab23d1d375d52842fb` and Ledger SHA `353fc910…` exactly match protected members already published in the f5707a08 calibration archive. A read-only hash check confirmed the live output match before packaging. `bindings/PRISTINE_AFTER_DEPENDENCY_BINDING.json` binds those archived members. No mutable workspace output or duplicate26MB pristine compiler JSON is packed. Canonical compiler-input equality does not imply arbitrary full compiler-output equality.

The newest resource observations are sampled: minimum free memory38%, peak process-group RSS766,771,200 bytes,773 samples, maximum sample gap2.12127 seconds. These are recorded observations, not instantaneous memory ceilings. The resource floor and existing guard were not relaxed. Authenticated pruning protects selected Ledger/build-info and refuses unknown artifacts. This packet retains pruning receipts rather than the removed regenerable artifacts.

## Archive and verification

Archive SHA `e9c271ba0ad16d17af63b2e8369ffec851ccdcf9cb19f02129b842dd6f8c7fc5`:186 regular deterministic PAX/gzip members,14,530,742 payload bytes and6,346,871 compressed bytes. Each exact origin/hash is in `EVIDENCE_MANIFEST.json`. Packing observed at least2,196,041,728 free Data bytes. Limits were32MiB/member,128MiB payload,64MiB gzip and1GiB free Data floor. No executable binaries are bundled.

Direct authenticated sibling dependencies are [036178e2 inventory](../carry-ledger-corrected-inventory-20261028/README.md), [e040dc3d source/native66](../carry-ledger-boundary-validation-20261028/README.md) and [f5707a08 calibration](../carry-ledger-calibration-20261028/README.md). Their manifests/reviews are copied and archive hashes bound. Their own published dependency chains remain applicable for full framework/source availability. Current compiler binary pin is known; no historical binary-hash match or installed-runtime authentication is claimed. Native reuse requires explicit reviewed relocation.

```sh
python3 -B verify_archive.py
python3 -B test_archive_controls.py
python3 -B verify_archive.py --check-origins
```

Default verification streams all186 members and three direct dependency archives, checks strict refusal/cleanup/source identities, raw before/after/failure sets, three256-run fuzz functions, full gzip compiler/selected artifact binding, pristine-after references, pruning receipts and parent-control source/log bindings. Optional origins cover this packet's members and can require exact historical bytes restored. Fifteen pure archive/refusal controls include typed refusal statuses, credit and cleanup rejection, decompression bounds, and reference-map presence/type checks. The parent independently streamed all186 members/current origins with the previously published strict verifier, reran project/dependency checks and all15 controls, and read the actual documentation/verifier/control diffs. A separate nonauthor review found no blocker after proof/reference hardening. `PARENT_REVIEW.json` and `PARENT_CONTROLS.log` record publication approval within this scope; they do not independently reconstruct deleted unselected artifacts.

No claim is made that a future versioned witness oracle is adopted or executed. Any future named-body counterexample rule must list missing bodies honestly and preserve this packet's strict refusals. Setup-only failures receive no credit here. Canonical source, economic policy and candidate adoption status are unchanged.
