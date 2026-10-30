# Selected rawMetadata source binding review — TMP proposal, 2026-10-30

This review instrument reproduces source consistency for 100 selected metadata source entries. It does not authenticate compilation or runtime behavior.

Finish conditions were fixed before implementation: authenticate the manifest, preparation record, reused helper and six selected input files. Require exact compilation targets and source counts 8+8+42+42. For every entry, require declared closure membership, variant frozen source length/SHA256 and rawMetadata Keccak equality. Require 100 records across 43 unique paths, with only Ledger byte/SHA pins differing between variants.

Observed after bounded numeric-error correction: PASS. Both commands below exited 0. The checker retained every entry in `results-v2.json`. All 43 unique paths occur in the pinned 126-path declared closure. The 30 controls passed, including a 5,000-digit integer, boolean/float source byte counts, post-stat growth, same-length source corruption, wrong metadata digest, absent pin/closure member, original/candidate packet selection, candidate replacement, malformed duplicate/nonfinite JSON, exponent overflow, path traversal, symlinks, missing input and stat byte bound.

Source: `/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation`, reported HEAD `15e92034`. The instrument authenticates relevant files individually. It does not claim this HEAD identifies all checkout contents.

Replay from any directory, using the existing Python environment with Crypto 3.23.0:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 /private/tmp/carry-metadata-binding-proposal-20261030/test_metadata_source_binding.py --source-root /Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation > /private/tmp/carry-metadata-binding-proposal-20261030/controls-v2.json
PYTHONDONTWRITEBYTECODE=1 python3 /private/tmp/carry-metadata-binding-proposal-20261030/metadata_source_binding.py --source-root /Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation > /private/tmp/carry-metadata-binding-proposal-20261030/results-v2.json
```

The declared source root is explicit. Ledger bytes come exclusively from authenticated original/candidate packet blobs. The other 42 paths come from that source root. Historical absolute `origin` fields in preparation are never opened. Descendant paths reject noncanonical paths, traversal and symlink components. Reads check regular-file stat size before opening and read at most 16 MiB+1. Open-file identity and size/mtime stability are checked. Strict JSON rejects duplicate keys, nonfinite literals and float overflow. Plain numeric conversion ValueError becomes controlled INCONCLUSIVE. Existing duplicate/nonfinite Inconclusive messages remain unchanged. The trust boundary assumes no hostile concurrent directory swaps after path validation.

The manifest SHA256 is checked before parsing: `4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad`. Preparation SHA256 is `38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953`. Existing diagnostics helper SHA256 is `a5a01d490281a5db25f66b6eb719680284d84031daca583afc0193166e63e9ff`. The helper remains unchanged. Its Crypto wrapper and Keccak vectors are reused after helper authentication. Wrapper version must be 3.23.0. This does not independently authenticate the native implementation or build.

Evidence limits: metadata source consistency only. Closure membership references the pinned declared list. No full compiler-input inventory, import-resolution completeness, bytecode, metadata CID, compiler identity, runtime or deployed-state authentication is claimed. No Solidity parser, compilation, native-tool job, solver, archive work, network call or installation ran. Synthetic controls qualify detector behavior only.

All proposal edits remain in this TMP directory. Board workflow, QA, research methodology, documentation and mandatory verification instructions were read. Board sync and publication remain the parent's responsibility because this task authorizes TMP ownership only. No canonical code, protocol behavior, owner decision or test-selection changes occurred.

```text
selected artifacts (4) ── rawMetadata.sources (100 records)
        │                              │
        ├─ authenticated targets       ├─ declared closure (126)
        ├─ Ledger: variant packet      ├─ variant frozen bytes + SHA256
        └─ other sources: explicit root└─ source Keccak equality
                                      → PASS: 100 records / 43 paths
```

## Correction provenance

The first proposal and its six original files remain byte-preserved under `historical-v1/`. Original root `results.json`, `controls.json` and all parent logs remain untouched. Current outputs are `results-v2.json` and `controls-v2.json`. Current valid binding output is byte-identical to the original result, SHA256 `d31bd942ad2673c01c68dd8e01b548d6dab9d5fc2cb6c32c7ba66deb12c67165`.

The pre-correction 5,000-digit numeric input raised plain ValueError on this interpreter. `CORRECTION_BEFORE.json` records that observation. The corrected control receives INCONCLUSIVE. `CORRECTION_CHECKS.json` records successful replay and byte equality. This is a narrow instrument error-handling correction, with four additional controls and unchanged metadata binding behavior.
