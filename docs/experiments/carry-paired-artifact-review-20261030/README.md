# Paired saved-artifact review — 2026-10-30

**Review-only evidence.** Parent component and relocated replay are complete. The final four-command replay is retained in `parent-relocated/PARENT_REPLAY.json`. Intended destination: `docs/experiments/carry-paired-artifact-review-20261030/`. This packet changes no production contract, canonical test, policy, owner choice or acceptance gate.

The review closes one bounded question: the 142 frozen observed artifact identities exactly match declarations independently enumerated from 45 byte-pinned production source paths. It also compares six selected retained payloads without invoking a compiler or EVM. The facet's +598-byte saved runtime-template delta remains unexplained.

```text
45 original-pinned production paths → lexical declarations (142)
                                      = frozen observed artifact identities

6 selected retained payloads → ABI/selector/source/byte comparisons
                               ├── bounded consistency observations
                               └── cause and runtime authenticity INCONCLUSIVE
```

## Provenance and finish conditions

Source checkout: `membrane-solidity`, `feat/carry-scheduled-work-binding`, contextual HEAD `98ac9b77cbe5046d7ce6a2fbe5c557b43a843d39`. Canonical Ledger remains the original `fec1` source. Relevant file bytes are authenticated independently of HEAD. Pre-existing unrelated dirty output/cache deletions and the Python13 proposal are outside this review.

Acceptance was exact qualified declaration-set equality, with every enumerated production file matching its frozen original length and SHA-256. Artifact comparison acceptance is bounded internal consistency on the selected files. Neither criterion establishes independent import-closure completeness, compiler provenance, AST/ABI/source binding, executed bytes or deployed behavior.

Historical missing origin paths are not silently substituted. The explicit physical source root supplies the 45 production files only because they match original pins exactly. The six saved payloads are parent-selected from the historical acceptance archive. This review reverifies those selected payload hashes only. The earlier parent authentication of all 572 archive members remains historical evidence, not a new archive-wide result.

## Independent declaration membership

`inventory/source_inventory.py` is a separate lexical source-unit recognizer. The original comparator and its frozen inventory remain unchanged. `inventory/README.md` documents supported constructs, deliberate refusals, input bounds and grammar limits.

| Observation | Result | Retained evidence |
| --- | --- | --- |
| Frozen closure partition | 126 paths: 45 production, 73 dependencies, eight tests | `inventory/source-inventory-results.json` |
| Authenticated and enumerated files | Exactly the 45 production paths | same record, `sources` |
| Source declarations | 142: 110 interfaces, 21 concrete contracts, eight libraries, three abstract contracts | same record, `declaration_kinds` |
| Qualified identity equality | Exact equality, including `CuratorVaultInitCodeStore` | same record, target comparison |
| Parent controls and actual checker | 11 controls PASS; actual checker exit 0 | `inventory/PARENT_CHECKS.json` |

`inventory/PARENT_CHECKS.json` SHA-256 is `c2efcc05ca4b6e44d5c050643d233d64354088c342b3be2463619bc2b99245d2`.

The other 81 closure paths are counted, not authenticated or enumerated here. Closure membership comes from the frozen preparation record and is not independently reconstructed. This is not a whole-repository declaration inventory. Balanced invalid Solidity can pass the lexical recognizer, so the result does not authenticate Solidity syntax or compiler semantics.

## Selected retained-byte diagnosis

The diagnostic instrument is frozen. `FROZEN_DIAGNOSTIC_SHA256.json` pins the current script, its 26 synthetic controls, final v2 receipt and detailed diagnosis. The parent inspected and replayed the instrument: 26 controls passed with exit 0, and the actual diagnostic returned expected exit 2 (INCONCLUSIVE). Its output SHA-256 exactly matched `94f73dcfed04aca962cfe8a573a3ecec668b6b0d5d1ff0fab6cee27ee979ec07`. Parent receipt: `diagnostics/PARENT_CHECKS.json`, SHA-256 `d6edfd91bff6577d981f4aab89ca4247b23dd5eb5e69e858d34a2caefa634542`. Ordered ABI inequality is a separate failed equality property; it is not a production-defect claim.

The first parent control invocation used `-I` and stopped before tests because the script-local import was unavailable. Retained `PARENT_controls` logs preserve that invocation. The corrected invocation used `-E -B`, preserving script imports while ignoring Python environment variables. No code changed. This is an invocation correction, not a semantic test failure. Final parent checks also retain the exact commands and logs. Fresh nonauthor review cleared the v2 corrections. Relocated replay returned the expected exits 0, 0, 0 and 2. Both result payloads matched the parent component results byte-for-byte.

| Check | Bounded observation |
| --- | --- |
| ABI consistency | All four artifact ABI arrays differ in ordering from their own raw-metadata ABI arrays. Complete-entry multisets match exactly. |
| Function selectors | Ledger has 50 and facet has 39 coherent function selectors per variant. |
| Ledger source bytes | Both selected sources match their respective metadata Keccak values and original `fec1` / candidate `49d` SHA-256 pins. |
| Facet metadata | Original/candidate raw metadata and parsed valid 53-byte final CBOR trailers are equal. |
| Facet runtime length | Candidate is +598 bytes. The delta lies before the final CBOR trailer. |
| Creation decomposition | Each runtime appears uniquely at offset 197. The 197-byte prefixes differ; 18,029-byte suffixes match. |
| Full lexical opcode decode | INCONCLUSIVE because retained pre-CBOR bytes end in incomplete PUSH30 operands. |

The bytes before the final CBOR trailer can contain data. This review makes no executable-instruction-growth, optimizer-cause, source-region or metadata-CID binding claim. It does not explain the facet delta or authenticate runtime installation. No compiler/native/solver job, archive rebuild or fresh full-payload archive verification ran. The parent performed the bounded selected-payload inspection described above.

## Relocated replay

Run from the source repository root. These commands use only existing Python and the diagnostic's existing `Crypto.Hash.keccak` dependency. Select fresh TMP output names because the diagnostic refuses overwrites.

```sh
python3 -I -S -B docs/experiments/carry-paired-artifact-review-20261030/inventory/test_source_inventory.py
python3 -I -S -B docs/experiments/carry-paired-artifact-review-20261030/inventory/source_inventory.py \
  --preparation docs/experiments/carry-maturity-acceptance-checks/extra-regressions/PREPARATION.json \
  --inventory docs/experiments/carry-maturity-acceptance-checks/extra-regressions/ORIGINAL_ARTIFACT_INVENTORY.json \
  --source-root "$PWD" > /private/tmp/carry-paired-relocated-inventory-new.json
python3 -B docs/experiments/carry-paired-artifact-review-20261030/diagnostics/test_selected_artifact_controls.py
python3 -B docs/experiments/carry-paired-artifact-review-20261030/diagnostics/selected_artifact_diagnostics.py \
  --manifest docs/experiments/carry-paired-artifact-review-20261030/inputs/manifest.json \
  --manifest-sha256 4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad \
  --output /private/tmp/carry-paired-relocated-diagnostics-new.json
```

Expected exits are 0, 0, 0 and 2 respectively. The final exit 2 preserves the complete receipt and INCONCLUSIVE lexical decode. A changed exit or missing receipt requires investigation. This is instrument replay, not a new native result.

`inputs/manifest.json` SHA-256 is `4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad`. Selection receipt SHA-256 is `e44288faaf93605a17ed4d22f83d34597406d1e94fbc51c26b6f8fb1aad2f595`. The required manifest digest is checked before parsing, and each selected payload is separately rehashed. The selection script and receipt preserve historical provenance after relocation.

`references/` contains unchanged copies of the original comparator and controls for review, with hashes in the packet file manifest. They do not replace the canonical files. `inventory/README.md` and `diagnostics/SELECTED_ARTIFACT_DIAGNOSTICS.md` retain original preparation paths and commands as historical provenance. Their relocated equivalents are above. Historical v1 remains under `diagnostics/historical-v1/`; its incorrect PUSH31 label is superseded by the final PUSH30 label.

## Scope and remaining gates

This packet supplements the [historical acceptance evidence](../carry-maturity-acceptance-checks/README.md). It preserves the original [facet diagnosis](../carry-maturity-acceptance-checks/extra-regressions/FACET_SIZE_DIAGNOSIS.md) and qualifies its earlier statement that further evidence requires a compiler: retained-byte checks provide additional observations, while compiler causality remains unresolved.

The optimization candidate remains **UNADOPTED**. Six gas targets remain **RED**. Stage 6 remains inactive. Full formal, production acceptance and other outstanding gates remain open. No owner choice follows from this packet.

## Publication handoff

The parent inspected the actual instruments and reran their 11 and 26 controls plus both diagnostics before and after relocation. The final inventory result is PASS and the selected-artifact diagnostic remains INCONCLUSIVE. Original preparation README/file-manifest bytes are retained in `PRE_RELOCATION_README.md` and `PRE_RELOCATION_FILES_SHA256.json`. Final staged-inventory validation and canonical Board publication remain parent responsibilities. This directory contains review evidence only.

Parent relocation receipt SHA-256: `33e06b58ae6fcb5a2832680e68e0aec665d8a55c9c2d5a5f557db8e73c0bc2b7`. No historical native receipt or original comparator was changed.
