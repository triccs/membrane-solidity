# Facet size diagnosis — saved artifacts only

FACET_SIZE_DIAGNOSIS.json records exact original/candidate artifact, rawMetadata, creation-template and runtime-template SHA256 hashes and all source/byte-offset observations. The parent comparison receipt is8434fd883c39411918e1b3b9bcae852536717a66d822e470167b91328642c8fe. No compiler or test was launched for this diagnosis.

The facet's +598-byte runtime delta remains **unexplained**. Its rawMetadata is byte-identical across the pair (42sources, identical settings/compiler/output), excludes the Ledger implementation, and the pinned import graph contains no implementation import path. CuratorIncentiveFacet.sol:9 imports ICuratorCarryLedger only. Neither complete Ledger creation nor runtime template is a literal substring of either facet template; that limited negative search does not rule out arbitrary transformed/partial inclusion.

Actual literal embedding is of the constructor-created Redemption/Supply facets (imports:14–15, new:78–79). Those exact creation templates are unchanged:8704 and9325bytes.

```text
original: 197prefix +19750runtime +8704Redemption +9325Supply =37976creation
candidate:197prefix +20348runtime +8704Redemption +9325Supply =38574creation
```

Facet runtime begins at creation offset197 in both. Child creation offsets move19947→20545 and28651→29249. Thus the observed creation delta is wholly accounted for by the runtime-length delta; this arithmetic does not explain the compiler's differing runtime output. No optimizer mechanism is asserted. Neither selected facet artifact contains IR/optimized IR/assembly/legacyAssembly/opcode-string fields, including nested fields; no further compiler output was generated. This historical diagnosis did not perform the later retained-byte checks described below. Establishing compiler causality still requires further evidence; retained-byte comparisons can add observations without a new compiler invocation.

Saved Ledger templates16657runtime/16703creation and facet20348runtime/38574creation remain below24576runtime/49152initcode bounds. Constructor arguments are excluded and installed runtime equality is not authenticated. Observed inventory includes CuratorRegistry24522runtime (54bytesheadroom),48283creation; Transmuter57752runtime/59904creation exceeds both template bounds. Cdp/LtvDisco are absent from this142-target inventory. These are scoped observations, not a completed size gate or deployment acceptance.

## Later retained-byte review — 2026-10-30

The [separate review packet](../../carry-paired-artifact-review-20261030/README.md) preserves this historical diagnosis and its JSON receipt. It examines six selected, parent-hash-verified historical payloads without compilation or EVM execution. This is selected-payload verification, not fresh authentication of all 572 historical archive members.

Across all four selected artifacts, each artifact ABI differs in ordering from its own raw-metadata ABI, while complete-entry multisets match exactly. Function selectors are coherent for 50 Ledger and 39 facet functions per variant. Both selected Ledger sources match their respective metadata Keccak values. These are bounded consistency checks, not independent AST/ABI/source/compiler/runtime authentication.

The facet pair has equal raw metadata and valid equal 53-byte final CBOR trailers. The +598-byte runtime-template delta occurs before the final trailer. Each runtime has one exact creation-template embedding at offset 197. The 197-byte creation prefixes differ, while the 18,029-byte suffixes match. This refines the retained-byte observations without explaining the delta's cause.

Full lexical opcode decoding is INCONCLUSIVE because retained pre-CBOR bytes end in incomplete PUSH30 operands. Pre-CBOR bytes can contain data. No executable-instruction-growth, optimizer mechanism, source-region attribution or metadata-CID binding is established. The candidate remains UNADOPTED, six gas targets remain RED, Stage 6 remains inactive, and full formal and acceptance gates remain open.

### Metadata-source review and terminal compiler attempt — 2026-10-30

The [later review packet](../../carry-metadata-and-compiler-review-20261030/README.md) records parent acceptance of 30 controls and all 100 metadata source-entry bindings across 43 paths (8/42/8/42 entries per artifact). Every entry matches its frozen variant source bytes, SHA-256 and metadata Keccak; only Ledger differs between variants. This is source consistency, not full compiler/bytecode/CID/runtime authentication.

A single fresh compiler-pair attempt terminated with exit 2 and CLI status INCONCLUSIVE. The named RESULT.json is absent. Only empty original stdout/stderr files exist, with no candidate outputs. No accepted compiler result or cause for the 598-byte facet delta follows. Terminal free disk was below the reserve, but the exact termination trigger and terminal resource metrics were not retained. The named-process scan found no visible heavy process, without retained exact PGIDs or accepted cleanup authentication. No retry was made in this review round. Candidate UNADOPTED, six gas targets RED, inactive Stage 6 and open full-formal/production gates remain unchanged.
