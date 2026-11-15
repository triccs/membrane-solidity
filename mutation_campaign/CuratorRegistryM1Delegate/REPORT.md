# Mutation campaign — CuratorRegistry M1 delegate helper

- **Date:** 2026-09-21
- **Mutators:** wrong immutable target, `call` for `delegatecall`, generic revert
- **Test scope:** `test/CuratorPhiIntegration.t.sol` and
  `test/invariants/CuratorRegistryInvariants.t.sol`
- **Runner:** preserved at
  `/private/tmp/CuratorRegistryM1DelegateNegativeControls/run_campaign.sh`;
  it mutated only the isolated candidate, then restored and hash-checked the
  candidate source and test fixtures

## Result

| Metric | Value |
|---|---:|
| Generated mutants | 4 |
| Compile-valid mutants | 4 |
| Compile-only kills | 0 |
| Broad runtime kills | 4 |
| **Broad runtime kill rate** | **4 / 4 = 100%** |
| Killed by a requested exact named test | 3 |
| **Strict named-test kill rate** | **3 / 4 = 75%** |
| Strict named-test survivors | 1 |
| Runner errors | 0 |

## Detector matrix

| ID | Exact source fault | Runtime evidence | Classification |
|---|---|---|---|
| M1 | Always delegate to `_rateFacet` | Phi integration reverts in `setUp`; `test_handler_publishes_live_exposure_and_observed_funded_membership` fails | Broad runtime killed; strict named-test survivor |
| M2 | Always delegate to `_curatorPhiFacet` | `test_exposure_validation_failure_rolls_every_authority_back` receives no expected facet error | Strict named-test killed |
| M3 | Execute `target.call(callData)` | Phi setup fails with `DirectFacetCall()`; named exposure rollback receives the wrong selector | Strict named-test killed |
| M4 | Replace returned revert bytes with `BondEscrowReadFailed()` | Production Phi route and named exposure rollback both receive the wrong error | Strict named-test killed |

The production Phi exact-error oracle is
`test_PhiRevenueRouteFailureRollsBackRealUnderServiceAtomically`
(`test/CuratorPhiIntegration.t.sol:812-857`). The rate exact-error oracle is
`test_exposure_validation_failure_rolls_every_authority_back`
(`test/invariants/CuratorRegistryInvariants.t.sol:967-980`). A standalone Phi
harness is not counted as production-path proof.

## Strict survivor

M1 is not equivalent. Routing every delegatecall to `_rateFacet` breaks the
production Phi integration artifact during setup and prevents a funded observed
rate from being published. It is nevertheless a strict named-test survivor:
the named exposure rollback test still passes, while the Phi artifact cannot
reach its named test. The report preserves both numbers instead of relabeling a
setup failure as an exact named-test kill.

## Restoration and control result

The source and both test files were restored from byte-for-byte backups. The
before and after SHA-256 manifests are identical, and the restoration diff is
empty. The restored focused suites pass 25/25 Registry invariant tests and
22/22 production Phi integration tests. The parent subsequently cold-built the
canonical tree at `/private/tmp/m1-canonical-out.BcAJPs` and passed the invariant
suite 25/25 plus the five-suite adjacent gate 172/172.

The original candidate-adjacent test evidence seeded from baseline cache was
discarded because the deploying test artifacts embedded baseline Registry
initcode. It contributes no passing count to this report.

## Relationship to the observed-rate campaign

`mutation_campaign/CuratorRegistryObservedInvariants/` kills 12/12 selected
observed-rate faults. That campaign is an M1 regression gate, not a sensitivity
campaign for the delegate helper. The four mutants recorded here supply the
candidate-specific sensitivity evidence.

## Limits

The helper adds 6 gas to measured checkpoint paths and 15 gas to the measured
full redemption route, so a theoretical caller at that exact near-out-of-gas
boundary can differ. Runtime codehash changes. Direct source inspection proves
that M1 changes no state declaration or declaration order; there is no claimed
storage-layout artifact proof and no arbitrary-storage-corruption proof.

## Evidence

- Machine-readable result: `results.tsv`
- Frozen run metadata and hashes: `run-meta.json`
- Exact helper source mutants: `diffs/`
- Raw logs, test diffs, backups, and runner:
  `/private/tmp/CuratorRegistryM1DelegateNegativeControls/`
- Preserved canonical invariant and adjacent logs:
  `/private/tmp/CuratorRegistryM1CanonicalLogs/`
