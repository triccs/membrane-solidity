# CuratorRegistry Stage-7 M2 measurement

## Status

M2 was measured in isolated copies of the post-M1 tree. No M2 production edit
has been applied to the canonical worktree.

- **M2B, paired-escrow reuse: rejected.** Reusing the already validated escrow
  for paired-bond reads increased both creation and runtime by 96 bytes. Runtime
  rose from 24,522 to 24,618 bytes, 42 bytes above EIP-170.
- **M2A, one primary-factory snapshot: verified candidate awaiting an explicit
  owner decision.** Removing the second primary-factory probe reduces both
  creation and runtime by 122 bytes, to 47,965 and 24,400 bytes. That leaves
  176 bytes of EIP-170 runtime headroom.

M2A changes the failure boundary and is therefore not an exact-equivalence
cleanup. Byte and gas savings do not authorize it.

## Exact M2A change

`list()` already asks the primary factory whether the vault is recognized and
retains that result as `primary`. The current `_factoryRecognized()` helper asks
the primary factory a second time whenever the retained result is false. M2A
deletes only that repeated call:

```diff
 function _factoryRecognized(address vault) internal view returns (bool) {
-    if (IFactoryView(vaultFactory).isFactoryVault(vault)) return true;
     uint256 n = extraFactories.length;
```

The first result remains the sole primary classification. A false primary
answer then permits only the bounded approved-extra-factory search. A vault is
rejected unless one of those extras recognizes it.

This closes the current false-then-true trace. Today a primary factory can
return false to the first probe and true to the second; `list()` then admits the
vault while retaining `primary == false`. That skips the primary-only canonical
wiring, bond, and incentive checks. Under M2A the same trace is rejected unless
an approved extra factory independently recognizes the vault.

The intended tradeoff is explicit: M2A stops honoring a second inconsistent
answer from an arbitrary, gas-sensitive, malformed, or reverting primary
factory. No universal primary-factory determinism is claimed. The concrete
factory can consult the vault's selected Registry, and factories can create
foreign-Registry vaults, so the proof is deliberately limited to the
deploy-conformant canonical-wired getter path and the tested hostile boundary.

## Isolated artifacts

Baseline root:
`/private/tmp/curator-registry-m2a-baseline.Avur3t`

Candidate root:
`/private/tmp/curator-registry-m2a-factory.gfVy82`

M2B root:
`/private/tmp/curator-registry-m2b-escrow.9TL657`

| Artifact | Baseline | Candidate |
|---|---:|---:|
| Registry source SHA-256 | `e66bbcbe21dfe291e0a2b2042ea12753184bae4f438e94d1e7017eafc1a4073a` | `990a0459ab85521f81e1fa4f42fa38e7c7e5a296932524b7b0f645edf11d28a4` |
| Creation bytes | 48,087 | 47,965 |
| Runtime bytes | 24,522 | 24,400 |
| EIP-170 headroom | 54 | 176 |
| Normalized ABI SHA-256 | `ff73272be940e00bf53b318ebc568b41f0af12d5e0b43b2a5232cb4fc61ca5f4` | unchanged |
| Method identifiers SHA-256 | `3180cbe49f02d48f50df0f4a2372a8254fe01e1ab5f40e8ee0fd5165f7e4e236` | unchanged |

The shared differential harness SHA-256 is
`5d993dfff959834896ab0bfae8d42606127938c238fd632e27eea7462814b1a8`.
It runs in baseline mode with `M2_SINGLE_SNAPSHOT` unset and candidate mode
with `M2_SINGLE_SNAPSHOT=1`.

Foundry's required `dynamic_test_linking = true` can otherwise make a test
artifact appear to use the wrong implementation. The final deploying-test
artifacts were therefore inspected directly. The 48,087-byte baseline Registry
initcode occurs exactly once in the baseline test's initcode and once in its
runtime; the 47,965-byte candidate Registry initcode occurs exactly once in the
candidate test's initcode and once in its runtime. Deploying-test artifact
SHA-256 values are:

- baseline: `54660c5c9a93bb3a0b85037ca4c5321a9aab217fb73fadcfc0ad428e0b04ec5f`;
- candidate: `3d091cd6a51232d88d803cf975dd391588932ae5c2fef23484581ad569c9bf8e`.

## Differential and regression evidence

The final baseline and candidate differential runs each pass 11/11. The
harness covers:

- primary acceptance and short-circuiting before a reverting extra;
- primary false followed by extra-factory acceptance;
- exact all-false `NotFactoryVault` rollback;
- ordered extra-factory traversal and suffix short-circuiting;
- earlier-extra revert propagation;
- first-primary revert and malformed returndata;
- false-then-true classification divergence;
- false-then-revert and false-then-malformed second probes followed by a valid
  extra factory;
- Registry `list()` reentry blocked by its reentrancy guard; and
- the exact primary call-count change from two to one on the false path.

Final evidence preserved at `/private/tmp/CuratorRegistryM2AMeasurement/`:

| Run | Result | SHA-256 |
|---|---:|---|
| Baseline differential | 11/11 | `902b70f93816b007d6120bfc7711d18e9dd4edf68aaae6a955fcef0ff2ef1736` |
| Candidate differential | 11/11 | `7fbd6bfbba342f19b39320b733aff4e2fd899a5ce3c53056d5cfdf687be0e014` |
| Candidate stateful invariants | 25/25, 256 x 50, zero handler reverts | `4ba92275d971508037fceea8edf58f704dbbdd44795daad4b6570854465728bc` |
| Candidate adjacent suites | 172/172 | `3893fc455006fcb24ce9e363c6dc7b037bc32538465ef13604d338549c07607c` |

The adjacent total is 91 Registry, 15 Stage 4, 18 Phi unit, 22 real Phi
integration, and 26 factory tests.

An independent Astra refutation reviewed the final hashes and evidence and
found no blocking correctness defect within this scope. It independently
confirmed the exact baseline/candidate initcode embeddings and identified the
same semantic boundary: canonical factory provenance alone does not make every
answer deterministic because a vault may be constructed against a foreign
Registry. It therefore recommends presenting M2A for an explicit owner
decision, not calling it universal equivalence. If accepted, the stale
`_factoryRecognized` NatSpec that still says primary-or-extra must be corrected
with the production edit. The reviewer inspected the preserved runs but did
not independently execute them; the parent runs above remain the execution
evidence.

## Decision boundary

M2B is closed as rejected. M2A has sufficient isolated evidence to present one
concrete owner choice: whether one authoritative primary-factory snapshot is
the intended admission rule. Until that choice is approved, the canonical
Registry remains at the verified M1 state. Independent, isolated M1-based M3
measurement may proceed because metadata packing does not select factory
admission semantics; no M3 candidate may be selected or applied canonically
until the M2A and extra-factory architecture decisions are resolved. If M2A is
later accepted, any M3 candidate must be rebased and remeasured in composition
before landing.
