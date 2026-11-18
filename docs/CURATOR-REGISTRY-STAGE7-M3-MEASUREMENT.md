# CuratorRegistry Stage-7 M3 measurement

**Date:** 2026-09-21 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Measure the fresh-deployment M3 storage-packing candidate and its
two independently isolated halves against the exact post-M1 Registry baseline.
This record changes no production contract, selects no admission or economic
policy, and does not authorize deployment.

## Verdict

**Rejected on artifact size.** The combined candidate adds 256 bytes to both
creation and deployed bytecode and exceeds EIP-170 by 202 bytes. Metadata-only
adds 251 bytes and exceeds EIP-170 by 197 bytes. Unbond-only adds 6 bytes and
leaves 48 bytes of runtime headroom, which is 6 bytes worse than the canonical
post-M1 margin. None improves runtime or creation margin, so none was selected
or applied.

All three candidates preserve the complete ABI and method identifiers exactly.
The size gate closes M3 before runtime differential, regression, gas, or
negative-control proof. This is an artifact-size rejection, not evidence of a
semantic failure.

## Cold artifact measurement

The baseline and candidates use the same Solidity 0.8.28, via-IR, optimizer
runs 200 lane and separate cold output roots.

| Variant | Creation bytes | Delta | Runtime bytes | Delta | EIP-170 headroom |
|---|---:|---:|---:|---:|---:|
| Post-M1 baseline | 48,087 | — | 24,522 | — | 54 |
| Combined metadata + unbond | 48,343 | +256 | 24,778 | +256 | -202 |
| M3A metadata-only | 48,338 | +251 | 24,773 | +251 | -197 |
| M3B unbond-only | 48,093 | +6 | 24,528 | +6 | 48 |

The combined candidate packs `lastRampReset`, `lastDeclareTime`,
`lastAllowanceCheckpoint`, `isListed`, `incentivesEnabled`, `rankDirty`,
`redemptionExposed`, and `_phiVault` into one twenty-nine-byte per-vault word,
and reorders `pendingUnbond` from three value words to two. M3A isolates only
the metadata word and leaves `pendingUnbond` source unchanged. M3B isolates
only the reordered private unbond mapping and its explicit ABI-compatible
getter while leaving every metadata declaration and access unchanged.

## Artifact identity and external surface

| Variant | Source SHA-256 | Artifact SHA-256 |
|---|---|---|
| Post-M1 baseline | `e66bbcbe21dfe291e0a2b2042ea12753184bae4f438e94d1e7017eafc1a4073a` | `5c6f2bb1b9f0669edd6be98c12284b5cc104f2403dbcb373247931ad47c95740` |
| Combined metadata + unbond | `e0967c4f80ceb9cfb7d6732ef4f2d596c8f72a6108950d48f145516db3113e07` | `b5ea378870004859f90260a646470e3fd12a1e185554d69e678b19e044b7cf11` |
| M3A metadata-only, after `forge fmt` | `890cdc17ea3c3ab939b1c8d3bcbe606fa64796cc724e194b57b4311cd061b539` | `04b9e3240404a156f5cfc8a3fa750dc127aad8f9fdc14026c3572f80b6e9553c` |
| M3B unbond-only | `045041ba1b752ea171b974912bee864d1ba75f3025dfec68a3276310e2a52ede` | `f96a843095d408262561c9198f18858a3b85447c57cf906724d42e5e5214d3ff` |

Every artifact reproduces:

- normalized complete ABI SHA-256
  `ff73272be940e00bf53b318ebc568b41f0af12d5e0b43b2a5232cb4fc61ca5f4`;
- method-identifier SHA-256
  `3180cbe49f02d48f50df0f4a2372a8254fe01e1ab5f40e8ee0fd5165f7e4e236`;
  and
- 116 functions, 43 errors, and 30 events.

The explicit getters therefore preserve selectors, input/output ABI metadata,
and tuple shapes at the compiled-artifact level. No claim is made here about
runtime returndata or malformed-calldata equivalence because the hard size
gate made that later proof unnecessary for candidate selection.

## Preserved evidence

| Evidence | Path |
|---|---|
| Post-M1 baseline artifact | `/private/tmp/m1-canonical-out.BcAJPs/CuratorRegistry.sol/CuratorRegistry.json` |
| Combined candidate source | `/private/tmp/curator-registry-m3-20260921-01/contracts/CuratorRegistry.sol` |
| Combined candidate artifact | `/private/tmp/m3-candidate-out/CuratorRegistry.sol/CuratorRegistry.json` |
| M3A source | `/private/tmp/curator-registry-m3a-metadata-only-20260921-01/contracts/CuratorRegistry.sol` |
| M3A artifact | `/private/tmp/m3a-metadata-out/CuratorRegistry.sol/CuratorRegistry.json` |
| M3B source | `/private/tmp/curator-registry-m3b-unbond-only-20260921-01/contracts/CuratorRegistry.sol` |
| M3B artifact | `/private/tmp/m3b-unbond-out/CuratorRegistry.sol/CuratorRegistry.json` |

## Sequencing correction

M3 measurement did not require selecting M2A or resolving its admission-policy
decision. It was valid to measure M3 in isolation while leaving M2A parked.
What remains prohibited is applying or describing an unselected candidate as
canonical. M3 was measured, all three forms were rejected on artifact size,
and the production Registry remains at M1.
