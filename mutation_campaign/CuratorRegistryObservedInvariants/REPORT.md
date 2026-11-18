# CuratorRegistry observed-invariant targeted negative controls

## Result

The checkpoint-scoped CuratorRegistry invariant harness killed all 12 selected
faults. There were no survivors, compile-only kills, or runner errors in the
accepted result.

| Result | Count |
|---|---:|
| Baseline tests | 25 / 25 |
| Killed mutants | 12 |
| Survived mutants | 0 |
| Runner errors | 0 |

The canonical checkout was never mutated. The runner copied the project into a
unique `/private/tmp` sandbox, applied one exact source replacement at a time,
ran the focused suite with one Foundry compiler lane, and hash-checked the
canonical Registry, rate facet, rate index, and invariant harness after every
run.

## Detector matrix

| Property | Negative control |
|---|---|
| Live membership | invert the stored presence bit |
| Band quantization | shift each positive ordinary observed-rate band by one |
| Swap-pop bijection | omit the moved member's reverse-index repair |
| Abandoned member cleanup | omit the member-array pop |
| Abandoned live-band cleanup | omit the old band's live-AUM debit |
| Avoidance-tree conservation | reuse old indexed AUM as the new tree amount |
| Independent exposure authority | write Registry exposure as `next + 1` while ledger/index retain `next` |
| Declaration neutrality | inject the declared obligation into RateIndex membership |
| Pending-activation neutrality | inject the activated declaration into RateIndex membership |
| Primary-payment neutrality | inject the primary payment amount into RateIndex membership |
| Atomic-settlement neutrality | inject the settled amount into RateIndex membership |
| Exposure publication atomicity | remove the post-checkpoint live-exposure mismatch revert |

The first rank-injection attempt was discarded: `vm.prank(address(registry))`
was consumed while Solidity evaluated `registry.rateIndex()` and the test failed
with `OnlyRegistry` before reaching the rank oracle. The accepted rank run
cached the index address, live exposure, and injected rate before the prank.
All four corrected mutants then failed `rankPurchaseViolations` as intended.
They are the only rank results counted above.

## Evidence

- Runner: `scripts/targeted-mut-curator-registry-observed-invariants.sh`
- Exact accepted diffs: `mutation_campaign/CuratorRegistryObservedInvariants/diffs/`
- Machine-readable result: `mutation_campaign/CuratorRegistryObservedInvariants/results.tsv`
- Frozen hashes and raw sandbox roots: `mutation_campaign/CuratorRegistryObservedInvariants/run-meta.txt`

The campaign is intentionally targeted. It proves that the five newly
catalogued L5 properties reject representative faults in their load-bearing
state transitions; it is not a full mutation score for `CuratorRegistry.sol` or
`CuratorRateIndex.sol`.
