# Stage 2 synchronous recall provenance measurement

Date: 2026-09-21

Status: measured and rejected from canonical code. No architecture was selected.

## Question

The Carry redemption loop gives each deployment-vault withdrawal a fixed
200,000-gas child frame. The ordinary ERC-4626 withdrawal already exceeds that
frame, while removing the ordinary caller restriction without replacing it
would let an unauthenticated caller move CuratorVault-owned assets. This pass
measured two owner-neutral authentication shapes without changing the fixed
child stipend or weakening the authenticated withdrawal accounting:

1. exact live primary-factory provenance on every child withdrawal; and
2. a nondiscretionary immutable proof cache with hot-path revalidation.

The candidates remain isolated under `/private/tmp`; canonical production
source was not changed.

## Fixed correctness boundary

Every measured shape retained the existing parent behavior:

- a 200,000-gas delegate frame per venue;
- balance-delta measurement of served assets;
- exact share-burn measurement;
- authenticated basis, donation, gain, and loss journaling;
- atomic rollback when the journal fails;
- venue-address-specific failure isolation and the 12-hour retry mark; and
- no gas-driven weakening of value accounting.

The child transition retained coverage accrual, rate assurance, ERC-4626 share
pricing and burn, principal retirement, venue payout, buffer refill, standard
events, and the terminal invariant check.

## Baseline

The exact canonical source used for the comparison was
`/Users/EBmic/membrane-solidity/.claude/worktrees/curator-incentives-integration`.

| Artifact | Runtime bytes | Initcode bytes |
|---|---:|---:|
| `DeploymentVault4626` | 22,141 | 22,372 |
| `CuratorRedemptionFacet` | 8,638 | 8,704 |

The existing generic deployment-vault withdrawal used 204,202 gas in the
cold-state harness. The raw external venue withdrawal lower bound used 43,106
gas. Neither figure is a proposed correctness shortcut; they bracket the cost
that the authenticated child path must absorb.

Evidence: `/private/tmp/recall-baseline-build.log`, SHA-256
`c82e94b0455f5dfc61d68712bc906155e795504d3494b73ac19a1efa248190f2`.

## Candidate A1: exact live provenance and exact child recheck

Isolated root:
`/private/tmp/recall-live-provenance-candidate-a.pOrr4v`

Ordered candidate diff SHA-256:
`7763e8b84f9906d62eff22d4662936496b7cf59ce473f67e252a20cea372e5db`

Candidate manifest SHA-256:
`6cc4244a193a6b0c75605a0e7ce7f4b844ea0ff51bae2d27ffa951aa1c6e2dd8`

The child derives authority from its factory-wired Transmuter, the
Transmuter's canonical Registry, the Registry's current primary factory, live
Registry listing, and primary-factory recognition. It then repeats the exact
child-local `maxWithdraw` check before previewing and burning shares.

| Artifact | Runtime bytes | Delta from baseline |
|---|---:|---:|
| `DeploymentVault4626` | 22,841 | +700 |
| `CuratorRedemptionFacet` | 8,623 | -15 |

The direct cold-state authenticated transition used **232,450 gas**, which is
**32,450 gas over** the fixed frame. The test deliberately fails on that hard
gate while confirming the expected share burn and paired-asset payout.

The benchmark cools the child, external venue, paired asset, draw seam,
Registry, and primary factory, but leaves the CDP and CDT dependencies warm.
The 232,450 result is therefore conservative evidence of failure: making every
dependency cold cannot rescue the 200,000-gas cap. The isolated harness also
does not implement the entire hostile differential matrix proposed in
`CANDIDATE_A_TEST_PLAN.md`; further differential work is unnecessary after the
hard gas rejection.

Verdict: rejected. The exact live proof and exact child liquidity recheck do
not fit the fixed child frame.

Evidence:

- `/private/tmp/recall-a1-size.log`, SHA-256
  `40d82a954061e0bcb0a3037a42ac5301b489191366c4caaf51a4ff235bb0ac58`;
- `/private/tmp/recall-a1-gas.log`, SHA-256
  `67dd800ad4b187cded8a4be521aa9ab5aef72b52f317c5aeb6484ea2ed8aea3f`.

## Candidate A2: unselected single-snapshot policy variant

Isolated root:
`/private/tmp/recall-live-provenance-a2-snapshot.eQpRDF`

Ordered candidate diff SHA-256:
`2a803f460f992a6858748d68f5cf7ada59299eb19c6cf5e8059f6a5b8a3ac44d`

Candidate manifest SHA-256:
`5ab6a96c9173c0cd2c8567b226a5053ab1475f1d636e27367caae59e43154d57`

This variant makes the parent's immediately preceding `maxWithdraw` answer
authoritative and omits the child's second liquidity observation. It still
checks that the resulting share burn cannot exceed the caller's balance. This
is a policy change because a hostile, reverting, malformed, gas-sensitive, or
state-dependent second liquidity answer is no longer observed before payout.

| Artifact | Runtime bytes | Delta from baseline |
|---|---:|---:|
| `DeploymentVault4626` | 22,834 | +693 |
| `CuratorRedemptionFacet` | 8,623 | -15 |

The direct cold-state transition used **220,384 gas**, saving 12,066 gas versus
A1 but remaining **20,384 gas over** the fixed frame.

Verdict: rejected under the current frame. Because the policy shortcut still
does not meet the target, no owner ruling on the second observation is needed
for this candidate family.

Evidence:

- `/private/tmp/recall-a2-size.log`, SHA-256
  `3916fdf2af2b74b27bc7c13b34210cd8fcc3b63cff0a88ed61a434dc865db641`;
- `/private/tmp/recall-a2-gas.log`, SHA-256
  `9cc95dafdf9e67537f9ff5055fbe0bd23e3c5768e15661f9c0755f942bb90ce1`.

## Candidate B: immutable proof cache

Isolated root:
`/private/tmp/recall-immutable-proof-candidate.5gEfsK`

Ordered four-file manifest SHA-256:
`cf2deca9b7f63b672320dfe60483ba5706815f64bc81d3448c5db156fac486fb`

This shape automatically records the creating DeploymentVaultFactory and its
code hash, lets a caller latch only a proof derived from its Registry and the
Registry's primary factory, binds that primary factory back to the creating
DeploymentVaultFactory, and revalidates the cached relationship before the
withdrawal. It has no owner setter or per-vault allowlist.

| Artifact | Runtime bytes | Delta from baseline | EIP-170 margin |
|---|---:|---:|---:|
| `DeploymentVault4626` | 24,689 | +2,548 | **-113** |
| `CuratorRedemptionFacet` | 9,040 | +402 | +15,536 |

The isolated child/facet size build completes, but `DeploymentVault4626`
exceeds EIP-170 by 113 bytes. This is a new deployment blocker rather than one
of the repository's known oversized organs. The broader integrated Carry build
also fails compilation: Candidate B changes
`CuratorRedemptionFacet.measuredWithdraw` from five parameters to six without
updating the delegatecall encoder in `CuratorIncentiveFacet.sol:388`.

Verdict: compile- and artifact-rejected before runtime tests. Correctness tests
cannot make an unintegrated, undeployable child architecture acceptable.

Evidence:

- `/private/tmp/recall-b-build.log`, SHA-256
  `f13e0e414d686e7181a4c8c73f27de87564067e8a3ba1924e8c959dcb8e14178`;
- `/private/tmp/recall-b-integration-build.log`, SHA-256
  `ce441f743d91fea1f54c1eee45fa52d0c270062910722de203ea946309727f1b`.

## Independent checkpoint defect found and repaired

During this measurement,
`test_Correctness_HealthyOneRealOwnerlessChild` reverted with
`RateCheckpointFailed(..., 10, 0)` on both the then-canonical source and
Candidate A1 before reaching the venue transition. A nested trace established
that this was a real production stipend regression rather than a fixture bug:
the first persistent-cold maturity checkpoint simultaneously expired bootstrap
band 10 to band 0 and inserted newly eligible AUM into the avoidance tree,
using 464,268 gas inside a 400,000-gas Registry call frame.

Canonical `RedemptionEngine.RATE_CHECKPOINT_GAS` now uses 525,000, with a
production-route instance regression, a direct compound-transition class
detector, and a killed 400,000-gas negative control. See
`mutation_campaign/RedemptionRateCheckpointGasBudget/REPORT.md`. This follow-up
does not alter either candidate verdict: A1 and A2 independently exceed the
separate fixed 200,000-gas child frame, and Candidate B remains integration-
compile- and EIP-170-red.

## Result and deferred owner boundary

No candidate enters canonical production:

```text
exact live proof + exact liquidity recheck  -> 232,450 gas -> reject
exact live proof + single liquidity quote   -> 220,384 gas -> reject
immutable proof cache                       -> compile red + 24,689 B -> reject
```

Any further attempt requires a different architecture or an owner policy
change, such as changing the fixed child stipend, moving authenticated work
across contract boundaries, or defining a smaller immutable trust root. Those
choices are deliberately deferred. Later work must not recover gas by removing
share-burn, basis, donation, loss, rollback, or venue-failure correctness.

Fresh-eyes Sol review reproduced A1's compile and gas result, the canonical and
Candidate B size delta, and Candidate B's integration compile failure against
canonical `c1821153`. It found no additional verified authorization defect.
