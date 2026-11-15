# CuratorRegistry Stage-7 M1 delegate-helper measurement

**Date:** 2026-09-21 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Measure and certify the Stage-7 M1 replacement of the two private
facet-specific delegatecall helpers with one target-parameterized helper. This
record covers that mechanical consolidation only; it does not approve another
size candidate or alter any economic rule.

## Verdict

**Accepted.** The canonical implementation passes the focused invariant and
adjacent suites and reduces `CuratorRegistry` creation and deployed bytecode by
19 bytes each. Deployed bytecode is 24,522 bytes, leaving 54 bytes below the
24,576-byte EIP-170 limit.

The implementation replaces `_delegatePhi` and `_delegateRate` with
`_delegate(address target, bytes callData)`. Each of the five Phi call sites
passes `address(_curatorPhiFacet)`, and each of the four rate call sites passes
`address(_rateFacet)` (`contracts/CuratorRegistry.sol:834-840,1000-1009`;
`contracts/CuratorRegistry.sol:1044-1078,1114-1158`;
`contracts/CuratorRegistry.sol:1313-1331,1367-1376`). The shared helper still
performs `target.delegatecall(callData)` and bubbles the complete returned
revert payload (`contracts/CuratorRegistry.sol:1484-1493`).

## Bytecode and external surface

| Measurement | Frozen baseline | Canonical M1 | Delta |
|---|---:|---:|---:|
| Creation bytecode | 48,106 B | 48,087 B | -19 B |
| Deployed bytecode | 24,541 B | 24,522 B | -19 B |
| EIP-170 headroom | 35 B | 54 B | +19 B |
| Normalized ABI SHA-256 | `ff73272be940e00bf53b318ebc568b41f0af12d5e0b43b2a5232cb4fc61ca5f4` | identical | unchanged |
| Method-identifier SHA-256 | `3180cbe49f02d48f50df0f4a2372a8254fe01e1ab5f40e8ee0fd5165f7e4e236` | identical | unchanged |

No state declaration is part of the M1 patch. Direct source inspection of the
baseline and candidate confirms that the state declarations and their order are
unchanged. This is deliberately **not** described as a storage-layout artifact
proof: the compared Foundry artifact did not contain a meaningful independent
storage-layout result.

## Canonical verification

The first candidate-adjacent run was invalid because the candidate build cache
contained test artifacts whose embedded Registry initcode came from the
baseline. That evidence was discarded. The parent then compiled the canonical
tree from a cold output root at
`/private/tmp/m1-canonical-out.BcAJPs` and ran the following serial gates with
`FOUNDRY_JOBS=1`, `--offline`, and `--threads 1`:

| Gate | Result |
|---|---:|
| `test/invariants/CuratorRegistryInvariants.t.sol` | 25 / 25 |
| Registry + Stage-4 + Phi + Phi integration + factory adjacent suites | 172 / 172 |

The rate-side rollback oracle compares the full
`ExposureCheckpointMismatch(50e18, 50e18 + 1)` payload and checks that Registry,
RateIndex, and ledger state all roll back together
(`test/invariants/CuratorRegistryInvariants.t.sol:415-435,967-980`). The real
production Phi route checks exact bubbling of the RevenueDistributor's
`NotAuthorized` error and the complete state rollback across the Transmuter,
vault, escrow, venue, engine cursor, and lender balances
(`test/CuratorPhiIntegration.t.sol:812-857`). A separate Phi harness is not
treated as production-path proof.

## Negative controls

Two campaigns answer different questions and must remain separate.

### Observed-rate regression gate

`mutation_campaign/CuratorRegistryObservedInvariants/` killed 12/12 selected
observed-rate faults with zero survivors or runner errors. This confirms the
aligned observed-rate invariant harness remains live after M1. It does **not**
measure sensitivity to the delegate-helper consolidation itself.

### Delegate-helper sensitivity gate

The dedicated campaign in
`mutation_campaign/CuratorRegistryM1Delegate/` applied four compile-valid
faults to the helper:

| ID | Fault | Broad runtime result | Requested exact named-test result |
|---|---|---|---|
| M1 | Ignore `target`; always delegate to `_rateFacet` | Killed during production Phi integration setup and by the funded-observation test | Survivor: the named exposure rollback test still passes and Phi never reaches its named test |
| M2 | Ignore `target`; always delegate to `_curatorPhiFacet` | Killed | Killed by the named exposure rollback test |
| M3 | Replace `delegatecall` with `call` | Killed with `DirectFacetCall()` and rate-state failures | Killed by the named exposure rollback test |
| M4 | Replace exact revert bubbling with a generic Registry error | Killed | Killed by both named exact-error tests |

All four faults compile and are killed by runtime behavior in the two
production-path artifacts. Three of four are killed by at least one of the two
requested exact named tests. M1 is honestly retained as a strict named-test
survivor because the Phi artifact fails in setup before the named Phi test can
execute; its broad runtime kill is not reclassified as a named-test kill.

## Gas observations and limits

The candidate adds 6 gas to measured cold/warm checkpoint paths and 15 gas to
the measured full redemption route. Gas is secondary evidence and has no
authority over correctness. The increase could change behavior for a caller
whose supplied gas sits within that narrow near-out-of-gas boundary.

The helper consolidation also changes Registry runtime codehash. This record
does not prove equivalence under arbitrary storage corruption, hostile
off-domain facet replacement, or every possible gas boundary. Facet targets
remain immutable, and the accepted claim is limited to the canonical source,
compiler settings, focused tests, and negative controls described here.

## Preserved raw evidence

| Evidence | Path |
|---|---|
| Frozen baseline | `/private/tmp/curator-registry-m1-delegate.baseline.9pqlhX` |
| Isolated candidate | `/private/tmp/curator-registry-m1-delegate.candidate.qoXAc7` |
| Observed-rate mutation sandbox | `/private/tmp/membrane-registry-observed-invariants.J6l8n5` |
| Delegate negative controls | `/private/tmp/CuratorRegistryM1DelegateNegativeControls` |
| Cold canonical output | `/private/tmp/m1-canonical-out.BcAJPs` |
| Preserved canonical test logs | `/private/tmp/CuratorRegistryM1CanonicalLogs` |

The raw temporary roots are supporting evidence. The durable result, mutant
matrix, run metadata, and concise exact source diffs live in
`mutation_campaign/CuratorRegistryM1Delegate/`.
