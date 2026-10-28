# Paired saved-IR diagnostic evidence — 2026-10-28

This packet preserves a **new diagnostic verification epoch**, not a relabelled historical pass. Both frozen ordinary builds passed 72 selected tests and reconciled all 142 retained historical production artifacts. Both frozen IR builds also recorded raw Forge exit 0 and 72 PASS, but their wrappers ended at **exit 2** when the inherited 8 MiB JSON reader encountered the CarryCoverage artifact (9,299,913 bytes in original). Those failed wrapper receipts remain unchanged. The 109 other historical artifact references per variant remain **UNAVAILABLE**.

```text
original ordinary251 ── own-variant exact ordinary fields ── original IR251
                              separate posthoc exit0
candidate ordinary251 ─ own-variant exact ordinary fields ── candidate IR251
                              separate posthoc exit0
                   frozen IR wrappers remain exit2
```

The parent reviewed both separate posthoc results. Each validates all 251 current IR outputs against its own successful fresh ordinary baseline, preserving bool/int/float distinctions across every ordinary artifact field. Creation/runtime bytecode, rawMetadata/metadata, ABI, layout, identifiers and other ordinary fields match. Only requested IR/legacy-assembly payload additions are allowed. Original posthoc receipt SHA is `bf45bc6b5381843c968e04cdb02b5892a7b9ff038acc3ff2610807f5196b7d2e`. Candidate SHA is `2f3968424309d7f545c72c3c458c639fb7bc10ce868b1fdf593dd494f74b64c6`; the parent rehashed its 537 bound current inputs and independently compared all 251 artifact pairs. Each posthoc receipt records separate exit 0, children gone and sealed cancellation. Full receipts and current-byte pin inventories are under archive `posthoc-runs/`.

The posthoc consumer uses an explicitly observed producer schema: targets with exactly empty creation AND runtime bytecode have empty string IR and absent assembly. Code-bearing targets require nonempty string IR and a recognized assembly dictionary containing a .code list. Unknown shapes fail closed. Original wrapper failures, the strict frozen reader and historical controls/failures are preserved, including the later type/status and synthetic temporary-path corrections. Successful posthoc verification is a separate result, not a change to upstream status.

Frozen compiler settings remain solc 0.8.28, viaIR, optimizer 200 and Prague. Native dynamic linking is false. Ordinary diagnostics add only storageLayout. IR diagnostics add only storageLayout, irOptimized and evm.legacyAssembly. The new consumer retains global locking, a 600-second sampled deadline, sampled memory/disk/RSS guards and cancellation sealing. It bounds each artifact at 32 MiB and each 251-file inventory at 160 MiB, one pair at a time. These sampled guards are not instantaneous ceilings. Current solc binary SHA is `81515b0e53deaa266d549545ccaac0a5a96e6d4e8201c77f673b2c710976d9ea`; historical compiler **binary** hash remains unknown. Historical production **outputs** are retained and known.

The deterministic [archive](evidence.tar.gz) contains **2,041 regular members**, 302,889,312 payload bytes, compressed to 31,293,901 bytes, SHA `19992fa483c27a8b1d69c9766f456ef8a0a0b324a51d38893c08e63a60999610`. All four complete 251-artifact sets and build-info, four upstream receipts/configs/logs, two posthoc receipts/current pin manifests, both exact 1,287-input maps, 942 content-addressed objects, frozen runner `8364888f…`, PINS/guard/helper, consumer `6a3e1aaf…`, controls and beforeimages are preserved. The full 1,231-file library inventory per variant resolves inside the archive. Toolchain executables and full cache directories are excluded. Every member's exact origin, length, hash and deterministic header is recorded in [EVIDENCE_MANIFEST.json](EVIDENCE_MANIFEST.json).

Packaging streamed directly from exact origins, checked at least 1 GiB free Data space before each member, and capped gzip below 64 MiB. Minimum observed free Data space was 2,110,926,848 bytes. No originals were removed. No compiler, Forge, Slither, Node or Java was launched by packaging. The parent independently verified all 2,041 members, their then-current origins, deterministic headers and complete source and artifact inventories. Its receipt is `PARENT_ARCHIVE_REVIEW.json`. The parent also reran all four archive controls successfully. The author verified all members/current origins and complete source/receipt-pin consistency using the standalone verifier, and four synthetic archive controls passed. Those checks do not rerun the posthoc ordinary-field comparisons.

Portable Python-only packet verification, with standard library dependencies only:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 test_archive_controls.py
PYTHONDONTWRITEBYTECODE=1 python3 verify_archive.py
```

On the original host, optional `--check-origins` also checks all historical absolute packaging origins against their archived bytes. Default verification is standalone: it checks safe headers, every payload hash, all source maps/object identities, complete 251-target artifact inventories, terminal receipts and retained posthoc pin bindings. Five external toolchain/OS executable pins remain metadata-only when the packet is moved. Saved native adapters still contain absolute execution paths and require a fresh reviewed relocation before reuse. These commands do not launch native replays or compilers.

A small derived IR span record is retained as archive member `derivation/IR_SPAN_DERIVATION.json`. Original IR names `fun_claimMatured` at lines 168 and 926, with its definition at 3448. Candidate IR contains no named helper. The parent inspected the inlined bodies around lines 168 and 1139 and the two source callsites. Whole-artifact textual function definitions count 136 versus 135. The explorer's narrower 65→64 count is not independently scoped by this packet. These structural observations support an inlining investigation, but **the causal trigger and complete accounting for the +598-byte IncentiveFacet delta remain UNRESOLVED**. Source/metadata equality alone does not explain optimizer choices. Further diagnosis requires additional evidence.

This completes neither whole-system formal verification nor mutation, whole-AST coverage, named-size or other acceptance gates. It provides saved-output identity and bounded diagnostic evidence. Candidate production remains unadopted, canonical Ledger remains unchanged, and R45/R46 and parked owner choices are unaffected.
