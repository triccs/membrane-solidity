# CuratorRegistry Stage-7 size map

## Status

This document began as the read-only source map for the Stage-7
`CuratorRegistry` size pass. M1 is now implemented and independently measured;
it changes no economic rule and does not authorize deployment. The canonical
artifact is 24,522 bytes and has 54 bytes of EIP-170 runtime headroom. M2 is
also measured: escrow reuse was rejected because it grows runtime above
EIP-170, while a 122-byte single-primary-snapshot candidate awaits the owner's
explicit semantic decision. M3 is also measured: the combined, metadata-only,
and unbond-only candidates all grow creation and runtime bytecode, so all three
are rejected on artifact size. No M3 candidate was selected or applied. The
canonical tree remains at M1.

The observed-funded-rate invariant correction that originally blocked M1 has
also closed. Its 12/12 targeted campaign is a regression gate, while the
separate four-mutant M1 campaign measures delegate-helper sensitivity. The full
M1 record is `docs/CURATOR-REGISTRY-STAGE7-M1-DELEGATE-MEASUREMENT.md`.

## Frozen baseline

Frozen pre-M1 source and artifact:

- `contracts/CuratorRegistry.sol` SHA-256
  `601fd55bc66b58eb50fb67d07f208c0e83767e2c6d6c0fb787754fed863ad185`;
- normalized complete ABI SHA-256
  `ff73272be940e00bf53b318ebc568b41f0af12d5e0b43b2a5232cb4fc61ca5f4`;
- creation bytecode: 48,106 bytes, 1,046 bytes below the EIP-3860 limit;
- runtime bytecode: 24,541 bytes, 35 bytes below EIP-170; and
- concrete ABI: 116 functions, 43 errors, and 30 events.

The frozen artifact metadata matches the pre-M1 source and records Solidity 0.8.28,
via-IR, optimizer runs 200. The linear dispatcher is approximately 1,302
bytes. Optimized via-IR source-map attribution is directional because shared
helpers may be folded across entries; no per-selector byte estimate is treated
as independently removable code.

## Existing responsibility partition

The Registry is already split across three bound components:

```text
CuratorRegistry (frozen pre-M1)       24,541 B runtime
├── CuratorPhiFacet                    6,745 B
│   └── phi incidents, sticky rank, pending declaration
├── CuratorRegistryRateFacet           2,067 B
│   └── exposure and refresh orchestration
└── CuratorRateIndex                  13,654 B
    └── membership, tree, observed-rate publication
```

The Registry constructs the satellites/facets once and bubbles delegatecall
failures exactly (`contracts/CuratorRegistry.sol:430-436,1484-1489`). It remains
the authority for listing/provenance, allocator-authenticated AUM, Transmuter
exposure, declared/phi policy, the non-reverting avoidance cache, payment
authorization, and legacy and paired bond entrypoints. `CuratorRateIndex`
accepts mutations only from the Registry (`contracts/CuratorRateIndex.sol:145-165`).

The largest approximate dispatcher-entry regions are `list` (1,215 bytes),
`requestConfigChange` (879), `syncRedemptionExposure` (669), `completeUnbond`
(590), `creditAum` (544), and `executeConfigChange` (462). These values rank
investigation targets only. Moving a large entry to another contract is not an
automatic simplification when it adds a delegatecall, storage coupling, or a
new failure boundary.

## Storage and authority findings

The following values are stored historical or enforcement evidence and are not
safe live derivations:

- `isListed`, `incentivesEnabled`, `redemptionExposed`, and `_phiVault` are
  stamped at listing (`contracts/CuratorRegistry.sol:534-571`). Live factory or
  vault queries would allow later behavior, wiring, or call failure to rewrite
  admission history. Unreadable redemption metadata deliberately defaults to
  exposed (`contracts/CuratorRegistry.sol:1430-1442`).
- `trackedAum` is written only through the canonical allocator and feeds cap,
  phi, and APR enforcement (`contracts/CuratorRegistry.sol:784-813,1377-1418`).
  Deriving it requires user enumeration or a second aggregate authority.
- `redemptionExposure` is published only by the Transmuter and is the direct
  bond-floor input (`contracts/CuratorRegistry.sol:1292-1323`). Replacing it
  with a RateIndex or CarryLedger call adds availability and stale-mirror risk.
- `_lastAvoidanceRate` implements hold-last when the discovery set is empty and
  is the Cdp-facing non-reverting cache (`contracts/CuratorRegistry.sol:944-946,1367-1369`).
- `totalBonded` is attributed bond, not token balance. Direct donations must
  not become vault bond; `_checkInvariants` compares both values exactly
  (`contracts/CuratorRegistry.sol:1512-1518`).
- APR allowance, remainder, and checkpoint time preserve exact segmented
  integration across irregular windows and saturation
  (`contracts/CuratorRegistry.sol:1377-1418`).
- `allVaults` records permissionless cross-factory listing order used by
  bounded lens pagination (`contracts/CuratorRegistry.sol:558,1281-1283`;
  `contracts/lens/FrontendLens.sol:627-664`). Factory enumeration is not an
  equivalent replacement.

`totalPayments`, `trackedInflow`, and `trackedOutflow` are telemetry rather than
enforcement roots, but their public lifetime values remain observable and
tested. Deleting them is a semantic migration and intersects the parked
lifetime-aggregate owner choice; it is excluded from this exact-equivalence
pass.

## Ranked isolated candidates

### M1 — consolidate duplicate low-level helpers

**Status: implemented and verified 2026-09-21.** Only the delegate-helper half
was accepted. Consolidating `_strictAddress` and `_strictUint` added 42 bytes to
both creation and runtime in isolation; combining it with the delegate change
still added 23 bytes to both. That half was rejected. Replacing `_delegatePhi` and
`_delegateRate` with one target-parameterized `_delegate` reduced creation and
runtime by 19 bytes each, leaving 54 bytes of EIP-170 headroom. Canonical gates
pass 25/25 invariant tests and 172/172 adjacent tests; dedicated negative
controls kill 4/4 faults at runtime and 3/4 through the requested exact named
tests. See `docs/CURATOR-REGISTRY-STAGE7-M1-DELEGATE-MEASUREMENT.md` and
`mutation_campaign/CuratorRegistryM1Delegate/REPORT.md`.

The original M1 measurement proposed one internal exact-word staticcall helper
in place of `_strictAddress` and `_strictUint`, plus one target-parameterized
delegate helper in place of `_delegatePhi` and `_delegateRate`
(`contracts/CuratorRegistry.sol:1458-1493`). The acceptance criteria were:

- the target code-length check;
- the 30,000-gas cap;
- exact 32-byte returndata requirement;
- typed address/uint decoding behavior;
- exact delegate target and calldata; and
- byte-for-byte revert bubbling.

The accepted delegate-only candidate changes no ABI, call count, storage,
authority, or economic rule. The rejected exact-word candidate demonstrated
why every apparently duplicate helper still needs an artifact measurement.

### M2 — reuse already authenticated addresses within one call

**Status: isolated measurement complete 2026-09-21; no canonical M2 edit.**
The paired-escrow candidate increased creation/runtime by 96 bytes to
48,183/24,618 and is rejected because it exceeds EIP-170 by 42 bytes. The
single-primary-snapshot candidate reduced creation/runtime by 122 bytes to
47,965/24,400, with unchanged ABI and method identifiers, and passed the
dedicated 11/11 differential harness, 25/25 stateful invariants, and 172/172
adjacent tests. It remains pending an explicit owner decision because it
intentionally retires the second primary-factory answer on a false first probe.
See `docs/CURATOR-REGISTRY-STAGE7-M2-MEASUREMENT.md`.

Three paths repeat bounded queries:

- `list` calls the primary factory, then `_factoryRecognized` calls it again
  when `primary` is false (`contracts/CuratorRegistry.sol:518-536`);
- `debitPairedBondForLoss` obtains the escrow, then `pairedBondOf` obtains it
  again before and after debit (`contracts/CuratorRegistry.sol:617-629`); and
- `_requireCanonicalBondEscrow` validates one escrow, then `pairedBondOf`
  performs another factory lookup (`contracts/CuratorRegistry.sol:1445-1456`).

The factory candidate uses the first `isFactoryVault` result as the sole
primary classification, then searches only approved extras after a false
answer. This closes the false-then-true path that can currently admit a vault
as non-primary and skip primary-only checks. It also changes behavior for a
reverting, gas-sensitive, malformed, or nondeterministic second answer. The
hostile-factory differential boundary is pinned, but this is an intentional
admission-policy choice rather than exact equivalence. The paired-escrow reuse
candidate is artifact-rejected independently of its semantics.

### M3 — pack Registry-local metadata

**Status: isolated measurement complete 2026-09-21; no canonical M3 edit.**
The post-M1 baseline is 48,087 bytes creation and 24,522 bytes runtime. The
combined metadata-plus-unbond candidate is 48,343/24,778 (+256/+256), which is
202 bytes above EIP-170. Metadata-only is 48,338/24,773 (+251/+251), 197 bytes
above EIP-170. Unbond-only is 48,093/24,528 (+6/+6), leaving 48 bytes of
headroom but worsening the canonical margin by 6 bytes. All three preserve the
complete ABI and method identifiers exactly, and all three are rejected because
neither creation nor runtime margin improves. See
`docs/CURATOR-REGISTRY-STAGE7-M3-MEASUREMENT.md`.

The measured metadata candidate packs `lastRampReset`, `lastDeclareTime`,
`lastAllowanceCheckpoint`, `isListed`, `incentivesEnabled`, `rankDirty`,
`redemptionExposed`, and `_phiVault` into one twenty-nine-byte internal word.
The independent unbond candidate reorders `pendingUnbond` from three value
words to two and preserves its public tuple through an explicit getter. The
manual getter and packed-access code cost more runtime than the layouts save.

M3 measurement was allowed independently of the unresolved M2A admission-policy
choice. The earlier sequencing language was too categorical: an owner decision
was required before selecting or applying a policy-bearing candidate, not before
measuring this fresh-deployment storage candidate. No candidate was selected or
applied, and runtime proof stopped after the hard artifact-size rejection.

### M4 — bounded `approvedFactory` derivation

`approvedFactory` and `extraFactories` are written together by `addFactory`,
and the array is capped at eight (`contracts/CuratorRegistry.sol:493-507`). An
explicit getter can scan the array and preserve the truth set while removing
one mapping/write. This replaces an O(1) getter with a bounded loop, shifts
layout, and may grow runtime. It is a low-priority measurement candidate.

### Higher-risk architecture candidates

The largest isolated body is listing. A separate admission probe could move the
bounded factory walk, ownerless/wiring probes, escrow validation, and redemption
classification while leaving the wrapper, state commits, events, and invariant
check in Registry. That changes call/failure behavior and adds an implementation
surface. It is an architectural option only after the small candidates fail and
requires owner review before canonical selection.

Moving legacy CDT bond/unbond/loss into a facet is similarly material but
touches token custody, ordinary Registry storage, transfer ordering, and
RevDistributor failure behavior. Moving declared-rate/APR storage into the phi
namespace is value-bearing and must preserve long/short-window integration,
remainder, saturation, notice maturity, pagination restart, and phi interaction.
Neither is approved by this source map.

## Rejected shortcuts

- Do not derive stored listing classifications from live factory/vault calls.
- Do not derive `trackedAum`, `redemptionExposure`, `_lastAvoidanceRate`, or
  `totalBonded` from another organ or token balance.
- Do not remove compatibility selectors or move the canonical bucket/avoidance
  surface to a lens. This was evaluated and rejected because state-changing
  consumers, RedemptionEngine, and Cdp use it (`docs/LENS-MIGRATION-MAP.md:85-96`).
- Do not delete `rankDirty` under exact equivalence. It is publicly observable
  and tested even though Registry has no enforcement reader
  (`contracts/CuratorRegistry.sol:293,811,1092,1165,1328`;
  `test/CuratorAllocator.t.sol:488-490`).
- Do not delete `_reportLossToPoints` expecting runtime savings. It has no
  caller and the optimizer already excludes it.
- Do not restore vault-authored AUM or the deleted thirty-day AUM high-water.
  Both created competing authorities and were explicitly rejected by the
  settled carry design.

## Verification gap — closed before M1 certification

The pre-M1 suite still modeled declared-rate bucket ordering even though
production redemption and avoidance had moved to effective observed/phi rates.
It also lacked live Transmuter exposure publication in its handler. The
interface, Registry comments, and verbose architecture spec retained the same
stale declared-rate and seven-day-unbond descriptions. Those stale tests and
descriptions were corrected before M1 measurement; the correction changed no
production rate behavior.

The current harness checks live-exposure membership, observed-rate
quantization, bounded band/index state, swap-pop reverse indexes, selected-AUM
conservation, declaration/payment neutrality, and atomic exposure rollback
(`test/invariants/CuratorRegistryInvariants.t.sol:319-435,967-980`). Its
targeted 12-mutant campaign has no survivors or runner errors
(`mutation_campaign/CuratorRegistryObservedInvariants/REPORT.md`). The
interface and architecture descriptions now match the fourteen-day unbond and
observed-funded ranking model (`contracts/interfaces/ICuratorRegistry.sol:12-28`;
`specs/verbose/00-protocol-architecture.md:1694,2286-2294`).

## Measurement and proof gate

For each candidate, from one frozen baseline and with one compiler lane:

1. reproduce the source/dependency hashes, compiler settings, complete ABI,
   runtime/creation/initcode, immutable references, and storage layout;
2. change one candidate only and require exact 116 functions, 43 errors, 30
   events, method IDs, tuple shapes, and raw returndata;
3. compare exact revert bytes and precedence, events/order, external call
   targets/count/gas caps, state roots, balances, and callback snapshots across
   success and every malformed/reverting dependency;
4. run Registry, APR, Stage-4 rate, phi, factory/provenance/exposure, bond,
   payment-wiring, incentives, RedemptionEngine, Transmuter, and corrected
   invariant suites;
5. add candidate-specific mutants for omitted auth, reordered validation,
   weakened exact-return checks, swallowed facet reverts, stale publication,
   checkpoint reordering, and history written after live state;
6. require a material positive runtime and creation-code margin, deploy
   conformance, spec/selector gates, and fresh independent refutation.

Gas and byte savings remain evidence. They never override correctness,
historical evidence, authorization, provenance, or failure containment.
