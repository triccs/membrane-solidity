# Facet size diagnosis — saved artifacts only

FACET_SIZE_DIAGNOSIS.json records exact original/candidate artifact, rawMetadata, creation-template and runtime-template SHA256 hashes and all source/byte-offset observations. The parent comparison receipt is8434fd883c39411918e1b3b9bcae852536717a66d822e470167b91328642c8fe. No compiler or test was launched for this diagnosis.

The facet's +598-byte runtime delta remains **unexplained**. Its rawMetadata is byte-identical across the pair (42sources, identical settings/compiler/output), excludes the Ledger implementation, and the pinned import graph contains no implementation import path. CuratorIncentiveFacet.sol:9 imports ICuratorCarryLedger only. Neither complete Ledger creation nor runtime template is a literal substring of either facet template; that limited negative search does not rule out arbitrary transformed/partial inclusion.

Actual literal embedding is of the constructor-created Redemption/Supply facets (imports:14–15, new:78–79). Those exact creation templates are unchanged:8704 and9325bytes.

```text
original: 197prefix +19750runtime +8704Redemption +9325Supply =37976creation
candidate:197prefix +20348runtime +8704Redemption +9325Supply =38574creation
```

Facet runtime begins at creation offset197 in both. Child creation offsets move19947→20545 and28651→29249. Thus the observed creation delta is wholly accounted for by the runtime-length delta; this arithmetic does not explain the compiler's differing runtime output. No optimizer mechanism is asserted. Neither selected facet artifact contains IR/optimized IR/assembly/legacyAssembly/opcode-string fields, including nested fields; no further compiler output was generated. The next evidence would require a separately approved compiler diagnostic experiment.

Saved Ledger templates16657runtime/16703creation and facet20348runtime/38574creation remain below24576runtime/49152initcode bounds. Constructor arguments are excluded and installed runtime equality is not authenticated. Observed inventory includes CuratorRegistry24522runtime (54bytesheadroom),48283creation; Transmuter57752runtime/59904creation exceeds both template bounds. Cdp/LtvDisco are absent from this142-target inventory. These are scoped observations, not a completed size gate or deployment acceptance.
