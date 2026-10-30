# Selected carry artifacts — defensive REVIEW diagnostics, 2026-10-30

Scope: six saved payloads selected by the parent, four artifact JSONs and two Ledger source files. No contract, Foundry test, policy or original comparator was changed. No compiler, solver, archive extraction, install or bytecode execution ran. This is a proposal for parent review and replay, not deployment or whole-project acceptance.

## Acceptance conditions fixed before the diagnostic

Each artifact must be compared with its own metadata ABI, keeping strict ordered equality distinct from complete-entry multiset equality. Every function signature must reproduce its recorded selector through Keccak-256. Both Ledger metadata source digests must match the respective authenticated bytes. Facet auxiliary CBOR must parse completely under the bounded supported schema before removing exactly those bytes. Unknown data produces an INCONCLUSIVE result. No IPFS/Swarm metadata binding, optimizer cause or named source-region attribution is inferred.

## Inputs and environment

The parent supplied `/private/tmp/carry-paired-selected-20261030-71735e7156eb4caf8aa4862d7ba93472/manifest.json`, SHA256 `4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad`. The executable replay requires this expected manifest hash and verifies it before parsing the manifest. Every selected payload is then rehashed against that manifest before parsing. Manifest provenance relies on the parent's selection receipt `e44288faaf93605a17ed4d22f83d34597406d1e94fbc51c26b6f8fb1aad2f595` and is not independently reconstructed here. Other archive payload hashes were not checked here.

| Payload | Original SHA256 | Candidate SHA256 |
|---|---|---|
| Ledger artifact | `b8c015b0cad74c1912403e83a3cdb966016d29ca2e86c6902924a6bf75b770aa` | `2f29bb283cd6428f606c5198c06907e8c17f58738711c6346b1961592dd60faf` |
| Facet artifact | `51812479ef1c1aafb1e23267b1a20ba6065e456b2a57657767d1ec87fb8f0bd8` | `997fcccbbc8b004231eee1c6a441cc5cf7292399bd01d6b915dc2b18989bbc64` |
| Ledger source | `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8` | `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13` |

The recorded interpreter is the existing `/opt/homebrew/bin/python3`. The only non-stdlib import is existing PyCryptodome 3.23.0 `Crypto.Hash.keccak`. Its Python wrapper SHA256 is `f798f27e64aa5bd3ebd9dbea293cba4930de3c26d6579a0e805b8c2abac6a244`. Empty Keccak-256 and the known transfer selector are checked before analysis. The wrapper hash does not authenticate its native implementation or build. No SHA3 substitution is permitted.

## Observations

| Property | Observation | Status |
|---|---|---|
| Artifact ABI list equals its own metadata ABI list in order | False in all four artifacts | FAIL for strict ordered equality |
| Exact complete ABI-entry multiset equals own metadata ABI | True in all four artifacts, retaining every entry field and duplicate count | PASS for this separate property |
| Ledger ABI entries | 84 each: 50 functions, 23 errors, 11 events | Observed |
| Facet ABI entries | 69 each: 39 functions, 16 errors, 13 events, 1 constructor | Observed |
| Function selectors from artifact ABI | Exact complete match to all saved methodIdentifiers in each artifact | PASS, 50 Ledger / 39 facet |
| Function selectors from metadata ABI | Exact complete match to all saved methodIdentifiers in each artifact | PASS, 50 Ledger / 39 facet |
| Ledger own-source digest | Both metadata Keccaks match the respective authenticated source body | PASS for these two files only |
| Facet rawMetadata bytes | Equal, SHA256 `cf05e748598c54457a4d7955cfcedd6552af6b455105fab4ade077e4750473b9` | PASS for byte equality |
| Final runtime auxiliary trailer | Both parse completely as a 51-byte CBOR map plus a 2-byte length, keys `ipfs` and `solc`, solc bytes `00081c` | PASS for supported schema |
| Final runtime auxiliary bytes | Equal, 53 bytes each, SHA256 `b5068d507606f8a3b9741ffd51431dce35be5d97114976e20d51a63888f1c2cc` | PASS for byte equality only |
| Strict complete linear prefix decoding | Both end in an apparent incomplete PUSH30 (30 immediate bytes, 31 total) | INCONCLUSIVE |
| Overall receipt | Narrow equality and coherence results retained alongside decoding limitations | INCONCLUSIVE, exit 2 |

Original Ledger source Keccak is `71575aef717d520193ecd8e304cd168db47049aed5ae285935f02ce571e90366`. Candidate Ledger source Keccak is `8de7b3f95e8bb2dfdf85ef74780f66b20fdbf25d3837acf8d4f258717ad45f80`. These authenticate only one source entry per Ledger metadata object against the parent-selected bytes. They do not authenticate the remaining import closure.

```text
facet runtime template
  original: 19,697 pre-CBOR bytes + 53 auxiliary bytes = 19,750
  candidate:20,295 pre-CBOR bytes + 53 auxiliary bytes = 20,348
  delta:       +598 pre-CBOR bytes + 0 auxiliary bytes
```

The observed +598-byte growth is entirely before the final valid CBOR trailer. It is not final auxiliary-trailer growth. Pre-CBOR bytes may include data. This does not attribute +598 bytes to executed instructions, a source function or an optimizer mechanism. Equal IPFS multihash bytes have not been recomputed from rawMetadata and do not establish an authenticated metadata binding.

The lexical PUSH-aware comparison decodes 11,984 versus 12,578 complete units before stopping. It has 21 common leading units and one common trailing unit. Its remaining middle ranges are `[31,19672)` and `[31,20270)`, which can include equal interior sequences. The decoder then stops at original offset 19,673 and candidate offset 20,271 with 24 bytes remaining where opcode `0x7d` requires a PUSH30 unit of 30 immediate bytes and 31 total bytes. These counts describe a lexical scan, including any data interpreted as opcodes. They are not a count of executed or reachable instructions. No bytes after that stop are silently discarded or declared instructions.

The artifact's five immutable-reference ranges are preserved and checked in bounds before CBOR. Their offsets change from `524,3584,10564,10638,14658` to `1361,4418,12073,12147,15096`; every range has length 32. Runtime and creation link-reference sets are empty. The stored immutable IDs differ. Their source/AST identities are unauthenticated, so no named-region attribution follows.

```text
facet creation template, exact full-runtime embedding unique in both
  original: 197 prefix + 19,750 runtime + 18,029 suffix = 37,976
  candidate:197 prefix + 20,348 runtime + 18,029 suffix = 38,574
```

The 197-byte prefixes differ despite equal lengths. The 18,029-byte suffixes are exactly equal, SHA256 `7fb85c86baa5de45c213cc2e659763b834b19d948449e495f5aa9c33b2d2049f`. These six inputs do not identify or authenticate child templates within that suffix.

## Instrument controls and exact replay

`test_selected_artifact_controls.py` contains 26 synthetic instrument controls. They cover independently known selector vectors, nested tuples/arrays and overloads, reordering versus complete-entry changes, wrong/missing/extra selectors, changed outputs/events/mutability invisible to selectors, source-body/digest changes, malformed ABI/JSON/bytecode/CBOR, noncanonical leading-zero elementary widths and array lengths, duplicate CBOR keys, invalid trailers, bytecode reference bounds, ambiguous embeddings, incomplete PUSH, manifest-pin mismatch before JSON parsing, missing CLI manifest pin, payload-pin mismatch, path escape and symlink refusal. These controls test the diagnostic instrument; they do not exercise production contracts or prove that a synthetic mutation passes the original whole-project comparator.

Run from this proposal directory. The output must be a new filename because creation is exclusive.

```sh
python3 test_selected_artifact_controls.py
python3 selected_artifact_diagnostics.py --manifest /private/tmp/carry-paired-selected-20261030-71735e7156eb4caf8aa4862d7ba93472/manifest.json --manifest-sha256 4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad --output /private/tmp/parent-selected-artifact-diagnostics-new.json
```

Observed corrected controls: exit 0, 26/26 passed. Observed selected-artifact diagnostic: exit 2, complete receipt with overall INCONCLUSIVE and the separate PASS/FAIL properties above. The parent must rerun both checks and inspect the actual scripts before acceptance.

The retained `initial-diagnostics.json` records the initial strict decoder refusal. Its initial script version was not frozen and is not represented as reproducible evidence. `selected-diagnostics.json` and `controls-v2.*` are interim scratch outputs, superseded by `SELECTED_ARTIFACT_DIAGNOSTICS_v2.json` and `controls-v2-final.*`. The previously frozen proposal is preserved under `historical-v1/`. Its PUSH31 label was incorrect and is corrected here to PUSH30; the recorded 31 total instruction bytes were already correct. Corrected evidence is only the current script, current controls, `SELECTED_ARTIFACT_DIAGNOSTICS_v2.json` and `controls-v2-final.*`. The four selected-ABI and bytecode observations are unchanged. The executable now requires an expected manifest digest for every call to `analyze`; there is no unpinned analysis mode.

Shared-board publication and synchronization remain the parent's responsibility. This child made no board or repository edits.
