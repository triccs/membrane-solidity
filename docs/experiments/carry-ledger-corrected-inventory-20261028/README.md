# Corrected Carry Ledger inventory — 2026-10-28

Status: parent approved **for calibration only**. This packet preserves a returned inventory and a separate failed first calibration. It establishes no mutation score, survivor result, acceptance-gate closure, adoption, or economic decision.

The sixth guarded generator epoch returned exit 0/child 0 and 1,083 unique patches: AOR 464, mapping-corrected ROR 590, and mapping-corrected LOR 29. The parent review independently checks authentic AST38 operand/token spans, every ROR/LOR alternative, and all record preimages and mutated-source hashes. The portable verifier repeats byte/source/token bindings and raw-map reconciliation; it does not rerun Slither or independently reconstruct its AST analysis.

```text
published dependencies                 this packet
 afef00d3: framework591 / AST38 ───────→ corrected producer + generation0
 e040dc3d: objects749 / maps1246 ──────→ exact candidate source binding
                                      old64c calibration2 → INCONCLUSIVE
```

The producer snapshots are dc49e95a (generator), 9dd44be9 (launcher), and 7596ecb0 (mapping adapter). ROR/LOR are explicitly derived implementations. Installed eligibility, exclusions and address scope remain recorded. AOR retains installed source-shape skips: returned patches do not establish theoretical operator completeness. All three complete raw canonical maps reconcile with the 1,083 records.

Stock LOR returned 22 node proposals; its exact-dictionary deduplication collapsed multiple token locations. Stock indices 0/1/4/13 correspond to 2/2/3/4 distinct corrected sites, respectively: 11 sites became four proposals, explaining the seven-site difference to 29. This is the primary count explanation; cropping defects in the stock producer are preserved separately in the troubleshooting dependency. See `correction-proof/LOR_DEDUP_DERIVATION.json` and the retained stock map. The original stock ROR590/LOR22 evidence remains unchanged.

Eight parent control files passed in **eight separate Python processes**, preserving the fresh Crypto-import precondition. The earlier combined invocation failed that precondition; this packet makes no combined-71-pass claim. Exact control sources, isolated result and per-file logs are retained.

The first old64c/core5c calibration attempt remains wrapper 2, INCONCLUSIVE, semantic credit false. Its compiler returned 0 but produced a 43-source graph where 42 were required. The saved physical source maps establish restoration; mutant tests and post-control did not run. Protected compiler snapshots (full build-info and selected Ledger artifact), logs and the original receipt are retained. Later executor593 preparations or calibration retries are outside this frozen packet.

## Availability and verification

`evidence.tar.gz` is deterministic regular PAX/gzip: 208 members, 35,485,908 payload bytes, 3,588,488 compressed bytes, SHA-256 `83c64cec863accde60c1738ed660b647531e1dc0e4efc8b68a5dca281997faee`. Each member has an exact origin and hash in `EVIDENCE_MANIFEST.json`. Streaming observed at least 2,195,410,944 free Data bytes, above the 1 GiB floor. Caps are 32 MiB/member, 128 MiB payload and 64 MiB compressed.

Two authenticated sibling archives are required: [afef00d3 troubleshooting](../carry-ledger-mutation-preparation-20261028/README.md) and [e040dc3d boundary validation](../carry-ledger-boundary-validation-20261028/README.md). Their copied manifests, parent reviews and full archive hashes are bound here. Together they retain installed framework591 bytes/metadata, full AST38/gen47 evidence, old executor sources, and current candidate source749/full1246 maps/native66/AST42 evidence. No executable binary is bundled. Native replay requires explicit path relocation, restored inputs and exact available tools; this is not an immediately portable native CLI.

Run from this directory:

```sh
python3 verify_archive.py
python3 test_archive_controls.py
# Optional: current origins, which may require restoring changed or removed bytes
python3 verify_archive.py --check-origins
```

Default verification reads archived bytes, without extracting or importing the framework. Origin checks cover this packet's members; dependency archives are always hash/header/member checked. `STORAGE_PROVENANCE.json` is a supplemental cleanup receipt, outside the immutable 208-member archive: historical origins may be archived rather than live. In particular, this failed calibration uses protected snapshots, never the retry's mutable workspace. No floor was reduced and no original inputs/logs/receipts were removed by this packaging work.

Parent verification: the root independently streamed all 208 members with the previously published strict archive verifier, checked every current origin, reran this packet's project/dependency checks and seven rejection controls, and reviewed the actual documentation/verifier/control diff. A separate nonauthor review found no publication blocker. Exact results are in `PARENT_REVIEW.json` and `PARENT_CONTROLS.log`. Canonical Ledger source and economic policy are unchanged; candidate source remains experimental.
