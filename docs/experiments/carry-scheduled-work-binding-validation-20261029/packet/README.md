# Keeper scheduled-work binding — review evidence

This packet supports a review branch. It does not authorize a merge, deployment, campaign closure, protocol adoption or a formal-proof claim.

The current library is byte-identical to `a09089f57eb734f11249a61d3166d3c58ce0ace01076e0a539f0c48f1b362cb3`. The canonical Ledger reference is unchanged at `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`. Nine publication files are copied under `sources/`: the eight unchanged runtime/formal implementation files plus `scripts/selector-conformance.json`. The implementation files retain the trusted-authorizer, trusted atomic controller, incomplete production forwarding/basis/economics and reward-policy limits in the current memo.

## Evidence boundaries

| Record | Retained outcome | Scope |
|---|---|---|
| Native focused70, `d36bfb…` | 70 named bodies passed; wrapper0 | 54 compiler inputs, nine artifact identities,1249 physical inputs |
| Native fuzz, `e60b0e…` | Eight named bodies ×10000 passed; native Forge0; original wrapper2/inconclusive | Original55 expectation did not match53 actual compiler inputs |
| Separate posthoc, `19aff3…` | Retained unchanged native execution authenticated against reviewed53 expectation | Eight artifact identities and1250 physical inputs; original wrapper is not relabeled |
| Earlier `0cb0c1…` |69 passed/one fixture failure; wrapper2 | Preserved history, not promoted |
| Frozen Quint21d, `2ea10b…` | Typecheck failed | Original model and raw failure retained |
| Resource record `83a498…` | Stopped before phases | Preserved resource refusal |
| Quint V4/eeb, `553d3e…` | Typecheck0;18 directed tests ×100 actual samples;10000 simulation samples,max30,one thread,31-state saved trace | Bounded observed safety simulation; witnesses1195/435/39/0. Zero is not reachability evidence |

Stage B has not run. Lean and Halmos are unrun; the pinned Lean compiler and bundled Std are unavailable. No Apalache run or symbolic result is claimed. The reported 4664-file installed Quint package aggregate and15 tool/source before/after pins are provenance from the guarded V4 run; installed toolchains are intentionally absent, so offline verification does not rehash those installations.

## Files and independent replay

- `dependencies/focused70-and-failed227-outputs.tar.gz` is the unchanged previously verified10,376,872-byte archive `abf94be…`.
- `binding-review-content.tar.gz` retains exact physical1250 source/configuration bytes, raw native/model records, all native80k `project/out` JSON copies, historical source freezes, the actual full compiler-settings baseline, required pure helper bytes, controls and read-only review records. Extra unselected compiler artifacts are retention only; the positive proof scope remains eight artifacts.
- `MANIFEST.json` pins every archive/member, file length/SHA256 and current source. Keep its SHA256 from the assembly receipt or reviewed publication record.
- `verify_packet.py` uses the exact pinned pure `mutation_core`, generic artifact predicates and saved named-result parser. Its model adapter changes only filesystem reads into archived text; the original V4 validator predicate bodies remain unchanged. Prepared original wrappers are retained as provenance, not claimed portable native executors.

No original `/private/tmp` paths or installed compiler/prover binaries are needed for these commands:

```sh
python3 -B verify_packet.py --packet-root . --manifest-sha256 <reviewed-MANIFEST-SHA256>
python3 -B test_verify_packet.py --packet-root . --manifest-sha256 <reviewed-MANIFEST-SHA256>
```

The verifier checks archive hashes, unique normalized relative names, exact REGTYPE, path-only matching PAX headers, deterministic metadata, CRC/bounds, raw named outcomes, original wrapper statuses, typed compiler/configuration settings, exact source bytes/AST objects/paths, ABI/layout shape, exact metadata strings, creation/deployed bytecode and reference keys. The stateless-layout exception requires the full compiler AST proof. It reuses retained actual compiler settings, rather than treating an output document as its own expected baseline. Negative controls corrupt members/outcomes, ABI and numeric types, AST/state-layout fields, raw metadata, deployed code/references, pruning sets, sample counts and saved trace shape.

All source/log/receipt/configuration bytes remain recoverable. Member restoration references identify original epochs for a separately reviewed future cleanup; this packet performs no deletion and no native job. Old memo416f is a native-source-freeze snapshot; current memo83cd contains the updated bounded-evidence status. Source hashes and raw observations are evidence, not a claim that an arbitrary external venue or production controller satisfies these assumptions.

The portable reader streams hashes for every member, including retention-only outputs, while caching only small payloads. Compiler documents and selected artifacts are loaded lazily, the real baseline settings/version are extracted once, and each decoded epoch BI/artifact is released before the next. Extra retained artifacts never enlarge the semantic proof selection.

## Retention-only basic QA supplement

The selector target map adds exactly `IKeeperWorkRootLedger → KeeperWorkRootLedger` and `IScheduledOneShot4626 → ScheduledOneShot4626`, taking170 targets to172 while preserving the existing170 entries,22 external classifications,two unimplemented entries and four waivers. Source-only classification changed from exit1/two unclassified targets to exit0. The full advisory ABI check exited2 because `out/` was absent: compiled ABI conformance was NOT checked. Basic-gate metadata, original map/diff and six raw logs are retained as supplemental QA only; they do not enlarge native70/80k/compiler/model proof scope or imply full CI.
