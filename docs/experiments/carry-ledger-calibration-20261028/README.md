# Single Carry Ledger semantic calibration — 2026-10-28

Status: parent approved **one semantic calibration**, mutant 100 from inventory `5aea043e`. This is not a campaign score, denominator acceptance, full quality-gate closure or candidate adoption.

```text
pristine before66 PASS → mutant compile42/0 → 60 PASS + 6 nongas FAIL
                                             ↓
                          source restored → pristine after66 PASS
```

The exact terminal receipt is `e52fb96ab00169c98b6d7fd5de59fcee3b44aba1c3f7e8f4a040465b7eaf3d55`; parent review `49c086b50b84178e7051484a1be3f5df8942d19358f3a49dad8520268627f602` approves only this case. Raw logs, every phase and compiler compact proof, source maps, mutant Ledger artifact and parent review are retained. Both native controls include the unchanged gas benchmarks. The mutant had six nongas failures, zero gas failures. Four assertions have a source explanation for `+` replacing `*`; two panics are consistent with the injected fault but were not independently traced.

Executor `593908a17147e798f0b2307f207364f334cc62b92355533433cb2db41b6fefb3` uses explicit seven-test-root targets and unchanged core `5c42672a`. This is a distinct executor epoch from the earlier graph-mismatch failure retained in the inventory packet. Final 1,246 physical source hashes match pristine hashes, process groups are gone and cancellation cutoff is sealed. Resource metrics are sampled observations, not an instantaneous universal ceiling.

The full **mutant** build-info was overwritten by the post-control. It is unavailable here: compact mutant compiler proofs and the saved mutant Ledger artifact are retained, without inventing a full compiler output. Full **pristine-after** 42-source build-info and Ledger bytes were protected before future workspace reuse by separate-inode APFS snapshots. Their exact original bytes are archived. Their complete JSON differs from the earlier pristine baseline even though canonical input identity matches; no full-output equality is claimed. The archive reads only protected snapshots, never mutable compiler workspace.

## Packet and dependencies

The archive contains 64 regular members, 31,719,548 payload bytes and 3,114,850 compressed bytes. SHA-256: `7aa679d47b40983d0067b54581dc6610c393cb71aba1b865794c6f4f0bd05fdb`. Every origin/member hash is in `EVIDENCE_MANIFEST.json`. Packing observed at least 2,153,742,336 free Data bytes; caps were 32 MiB/member, 128 MiB payload, 64 MiB gzip, with a 1 GiB Data floor.

Three sibling archives are explicitly required and hash-bound through copied manifests:

- [Corrected inventory](../carry-ledger-corrected-inventory-20261028/README.md): approved 1,083 returned records and raw producer evidence; prepared at packaging time, subsequently parent verified and published as `036178e2` (parent review `099c7bc5a73faf56f3c7741521b236a18fc53f54727ed4fc932d48b26a7a145d`). Its copied manifest remains unchanged.
- [afef00d3 troubleshooting](../carry-ledger-mutation-preparation-20261028/README.md): installed framework591 bytes/metadata, full AST38/gen47 evidence and original tooling epochs.
- [e040dc3d boundary validation](../carry-ledger-boundary-validation-20261028/README.md): source749/full1246 maps, native66 candidate baseline and full AST42 proof.

No executable binaries are included. Historical compiler-binary hash is unknown; current compiler identity is pinned in retained execution evidence. Native replay requires explicit relocation and restored paths/tools. Portable verification makes no live-origin permanence claim.

The parent independently reran all 60 pure executor controls successfully. Exact fresh evidence is retained outside the immutable archive as `PARENT_EXECUTOR60_CONTROLS.log` and `PARENT_EXECUTOR60_CONTROLS.json`; the earlier unsuccessful wrapper attempt is separate and is not labelled PASS. The parent also checked all 64 strict headers/current origins, all three dependency archives and seven archive controls: `PARENT_PACKET_CHECKS.json` and `PARENT_CONTROLS.log` retain those results. A fresh non-author review found no blocker within the documented portable-verification limits. `PARENT_REVIEW.json` records publication approval for this evidence scope.

`STORAGE_PROVENANCE.json` retains the parent cleanup receipt: two obsolete failed-old64 compiler snapshots are now archived-only. This affects historical origin availability in the inventory dependency; current calibration archive origins were unaffected. Archive-backed recovery is required for removed historical bytes.

Run from this directory:

```sh
python3 verify_archive.py
python3 test_archive_controls.py
python3 verify_archive.py --check-origins  # optional, requires original bytes restored
```

The portable verifier streams this archive and all three dependency archives, checks exact headers/hashes, source restoration, tool/target bindings, phase-log identities and raw named outcomes. It binds the retained compact compiler proof; it does not recreate the unavailable mutant full build-info or rerun native execution. Author verification and seven archive rejection controls passed; parent packet checks, fresh review and publication approval also completed. No production source or economic policy changed.
