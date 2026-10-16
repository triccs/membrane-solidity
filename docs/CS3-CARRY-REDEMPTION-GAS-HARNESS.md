# CS-3 Carry Redemption Gas and Failure Harness

**Date:** 2026-09-11

**Baseline:** `c1821153` plus the in-flight carry integration worktree

**Harness:** `test/CarryRedemptionGasHarness.t.sol`

## Question

Can the share-only carry redemption path service real, factory-created,
ownerless `DeploymentVault4626` children within the `RedemptionEngine` gas
budget, and can it make progress when several child venues fail together?

The fixture uses the production `CuratorVaultFactory`, `CuratorRegistry`,
`RedemptionEngine`, `DeploymentVaultFactory`, `CuratorVault`, and
`DeploymentVault4626` contracts. Every child is created through the factory,
has ownership and upgrades renounced, and is admitted through the production
factory checks. Before AUM admission, ordinary scenarios declare a 0.1% annual
rate and the keeper scenario declares 10%; each fixture funds the exact
`requiredBondForAum` and `requiredBridgeForAum` amounts from the creator.
Fixture creation and reserve funding are excluded from gas metering; the
measured numbers cover the redemption calls.

## Controlled scalar-read measurement — 2026-10-15

Baseline `b20f62e2` and the direct scalar-read candidate retain the same gas
caps, child stipends and assertions. The candidate Engine pins the Registry's
code-bearing RateIndex, validates its backlink and exhausted-cursor selector
probe, then reads candidates directly through `bandMemberAtOrNone`
(`contracts/RedemptionEngine.sol:126-138,246`;
`contracts/CuratorRateIndex.sol:639-650`). Ranking, freshness and checkpoint
semantics are unchanged. Candidate code is indexed by
`CV.port.redemption_scalar_cursor` in `specs/SPEC_MAP.md`.

| Metered redemption route | Baseline gas | Direct scalar gas | Saving |
|---|---:|---:|---:|
| One healthy child | 1,357,590 | 1,344,544 | 13,046 |
| Five healthy children, first call | 1,660,019 | 1,642,178 | 17,841 |
| Ten healthy children, first call | 1,679,972 | 1,662,131 | 17,841 |
| Ten children, idle liquidity | 970,190 | 957,144 | 13,046 |

Baseline evidence: `/private/tmp/carry-scalar-baseline.log:50,66,74,99,181`,
SHA-256 `6e245fe1325042fced95a5af70fe8a8844f3e1e643c6604a9ef680232b2a6b13`.
Candidate evidence: `/private/tmp/carry-scalar-direct-core.log:318,334,342,367,797`,
SHA-256 `d3d2612fa927ddceef09cc83f5f80c2f1a659a16c7c66e775081ce88436288d4`.
The baseline harness is 19 passing / six failing. The candidate core run spans
11 suites and 304 tests: 298 passing / the same six architecture-ceiling failures.
These savings do not close those ceilings. Related suites pass tracker 25/25,
phi 22/22, live route 4/4, and corrected revenue wiring 8/8. The revenue fixture
waits the existing seven-day notice and executes permissionless activation.
It retains the exact prior allowance, cap, and arrears assertions. It does not
test lazy segmented activation. Revenue evidence:
`/private/tmp/carry-scalar-corrected-RealCuratorRevenueWiring.t.log:116`.

Forensic scalar checkpoint (2026-10-15): original R15/R22 suites retain four passes and six failures on both candidate
and frozen baseline. Failure names, reverts, and the current fuzz counterexample
are identical. R15 expects an immediate 10% declared-rate precondition and still
describes obsolete declared-rate ranking. R22's admitting factory fixture lacks
`bondEscrowOf`, so real paired-loss processing fails the canonical factory probe
and the wrapper retains its `PendingCuratorLoss()` guard
(`test/regression/R22AllocatorCostBasis.t.sol:73`;
`test/mocks/MockDeploymentVaultProvenance.sol:77`;
`contracts/CuratorRegistry.sol:602-612`;
`contracts/vaults/CuratorIncentiveFacet.sol:583-587`;
`contracts/vaults/CuratorVault.sol:876-877,1191-1195`). These are existing test fixture
failures, not green suites or added candidate failures. Meaningful observed-rate
R15 preconditions and real-factory R22 wiring need separate repair without
weakening accounting assertions or bypassing the loss guard. These fixture
repairs are outside this scalar change; their runtime validation remains
separate. Raw comparison:
`/private/tmp/carry-scalar-remaining-regressions.log:90-118` and
`/private/tmp/carry-scalar-baseline-R15-R22.log:90-118`.

Parent `DeployFullSystem` conformance simulation passes with guard exit zero.
Raw evidence: `/private/tmp/carry-scalar-deploy-conformance.log:22`, SHA-256
`400e767131619063c34df3bd9d1ac99cc13e70d0c44c64daedf600d544be572e`.
This was a local simulation without RPC or broadcast. No production activation
or economic decision follows. Gas remains diagnostic, without correctness
authority; the six architecture ceilings remain red.

The intermediate Registry scalar wrapper was rejected: its 24,760-byte runtime
added 238 bytes and exceeded EIP-170 by 184. Final runtime lengths and creation
bytecode lengths plus encoded constructor arguments are measured directly from
the compiled artifacts. The evidence records all six baseline/candidate artifact
paths and hashes, with creation and runtime lengths:
`/private/tmp/carry-scalar-size-comparison.json`, SHA-256
`aed4cbfff5908bf4f850d7e3ed9c884ed82afbb0d543a3d588dc8dffe11be2e9`.
These size measurements are separate from the gas logs above.

| Contract | Final runtime bytes | Runtime delta | Initcode including arguments, bytes |
|---|---:|---:|---:|
| CuratorRegistry | 24,522 | 0 | 48,379 |
| CuratorRateIndex | 13,850 | +181 | 14,076 |
| RedemptionEngine | 7,701 | −266 | 9,217 |

This is code-only evidence. The new Engine requires a freshly deployed compatible
RateIndex; unsupported older indexes fail construction. No production wiring or
activation follows from these measurements. Earlier dated measurements below
remain historical evidence rather than the controlled baseline for this change.


### Regression fixture refresh — 2026-10-15, integrated local regressions

Parent combined validation passes 11/11 across three suites: three modern R15
instances, one retained legacy wallet-payment telemetry test and seven R22
tests. R22 fuzz properties complete 256 and 257 runs. There are zero failures
or skips (`/private/tmp/carry-final-R15-R22.log:107-127`).

`R15ObservedExposureTest` replaces the two obsolete declared-rank instances
with positive authenticated observed-rate coverage. It uses real Cdp,
allocator, Transmuter and factory children. Venue markdown cannot inflate the
published rate. Partial exit reduces principal/AUM without retiring live draw
exposure. Full exit zeros child shares/bases and tracked AUM while preserving
the observed exposure-seconds denominator, with exact physical CuratorVault/idle
residue and zero explicit fee ledgers
(`test/regression/R15ObservedExposure.t.sol:40-155,157-272`, integrated source).
Modern source SHA-256 is
`4491d6d1659de9e2c187db3fefe191d50fd596a96cc1377d9a9e22af767748ce`.

The R22 fixture supplies the actual Transmuter to the Engine and uses real
ownerless factory admission and paired-bond loss processing. Its twelve-cycle
case applies one 99% markdown after each fresh allocation, requires impaired
preview and loss above backed bond, retains all strict payout/book/share
assertions, and checks `completedCycles == 12`. R22 source SHA-256 is
`5766f55ba83d3f533a5edf7c92d93e9659b7622949c10ca91843ea46ee96ec8f`.
The retained telemetry test and `MarkableVenue` body remain unchanged.
Scratch legacy-retirement source SHA-256 is
`d9a06b11c71379fad9a8f6602b99af71e03780ae4ce61e0fff9550583c2fc6e6`.
Exact temporary input hashes are in `/private/tmp/carry-final-regression-inputs.json`.

The original four-pass/six-fail report remains forensic baseline evidence.
An intermediate R22 constructor mismatch and later cycle-precondition failures
were fixture failures. Double markdown produced incidental overflow in the
unchanged venue test double; bounded supply correctly retained funds idle
(`/private/tmp/carry-r22-fresh-loss-cycle-trace.log:5215-5226,5233-5239`).
The final successful stimulus avoids that overflow without changing mock math,
production guards or gas budgets. No accounting assertion is skipped or lowered.

The exact tested sources are integrated locally on
`test/carry-observed-rate-regressions`; commit and publication remain pending.
The two obsolete declared-rank instances are replaced, with the retained
telemetry and Markable dependency preserved. These ordinary full/partial-exit
tests do not repair the E1 same-position debt-retirement gap. This regression
group selects no economic policy and establishes neither full Carry acceptance
nor closure of the six architecture gas ceilings.

## Result

The current harness has 25 tests: 19 correctness and bounded-liveness checks
pass, while six deliberately red tests preserve the unresolved architecture
ceilings. The full harness was rerun after the maturity and replacement-retry
regressions were added. The gas assertions do not authorize
weaker accounting, provenance, rollback, rate publication, or failure isolation.

| Scenario | Current measurement | Correctness result | Ceiling status |
|---|---:|---|---|
| First-maturity cold rate checkpoint | 464,311 gas | bootstrap expiry and first avoidance-tree insertion complete | 525,000 frame passes |
| Maximum reachable maturity deque + phi expiry + first positive avoidance insertion | 463,566 gas | 604,800 timestamp-distinct lots remain bounded | 525,000 frame passes |
| 1 healthy ownerless child | 1,395,035 gas | 1,000 / 1,000 served in one call | 525,000 aspiration red |
| 5 healthy ownerless children | 1,680,608 first-call gas | exact conservation; completes in five calls | one-call aspiration red |
| 10 healthy ownerless children | 1,700,561 first-call gas | exact conservation; completes in ten calls | five-first-call aspiration red |
| 10 admitted children; 10,000 paired asset idle in CuratorVault | 970,190 gas after zero-weight-root shortcut (same-source baseline: 975,724) | full amount served; children untouched | 300,000 aspiration red |
| 3 quote reverts, 3 malformed quotes, 3 zero-progress withdrawals, 1 healthy | 917,073 gas | exact failures remain venue-local; completes in two calls | 600,000 aspiration red |
| 9 honest empty heads, 1 healthy tail | 1,045,055 cumulative at the production 1.2m service frame | healthy tail reached in two calls, no false timeout | 450,000 test frame remains red |
| 5 gain-bearing withdrawal facts | 2,346,258 gas | five exact raw observation lots | 2,460,000 ceiling passes |
| Direct generic child withdrawal / test-only raw venue lower bound | 204,161 / 43,087 gas | isolates wrapper cost without proposing a shortcut | diagnostic only |

The idle case's focused call trace is saved at
`/private/tmp/idle-redemption-trace.log`. Within its 1,007,635-gas draw route,
the first Registry checkpoint consumes 445,643 gas, a retry after the rate-band
move consumes 32,199, vault service consumes 109,202, and the test draw seam's
exposure close consumes 191,103. This is a cold 14-day maturity and bootstrap
transition. A later local `RedemptionEngine` change reuses the successful
checkpoint only if the next candidate is the same vault immediately after its
band move; it retains the first checkpoint and checks any replacement candidate
separately. The idle case measured 975,724 gas after that retry change, 31,911
below the earlier trace; that historical comparison was not an isolated
same-source A/B. A subsequent same-source A/B of `CuratorRateIndex.avoidanceRate()`
measured 975,724 before and 970,190 after returning zero when the selected AUM
is nonzero and the weighted root is zero, saving 5,534 gas. Root conservation
implies all indexed AUM is then in band zero; positive-weight roots still use
the original descent. The 300,000-gas target remains red. Three focused maturity/replacement
regressions, the idle correctness case, and the RedemptionEngine integration
suite pass; fresh independent review found no concrete one-retry correctness
issue. Trace generation used a 100m test gas limit for fixture construction
without changing contract gas ceilings.

The new maturation regression creates two factory vaults with 40/60 live
exposure on a forward-moving timeline. Both initially occupy one live-AUM
band; seven days after the first deposit, its bootstrap rate expires while the
younger vault stays on that rung. Genuine Registry checkpoints preserve 40/60
live exposure and assign exact 40/60 live AUM to the resulting bands. The
fixture publishes exposure through the authorized draw-address test seam; it
does not execute a lender draw or prove a same-band 20/30 redemption split.

The Registry checkpoint has its own 525,000-gas frame. The one-lot first
maturity transition remains the measured high point at 464,311 gas. A separate
storage-layout-pinned detector composes lazy phi expiry and first positive
avoidance insertion with the natural maximum maturity-search depth. Because
same-timestamp top-ups coalesce and the maturation horizon is seven days, at
most 604,800 timestamp-distinct lots remain searchable; that composed path uses
463,566 gas. The Engine reserves the EIP-150 forwarding margin plus its full
service and post-service tail before attempting the checkpoint.

The production child withdrawal frame remains 200,000 gas and the vault retains
its accounting tail. Generic nested `DeploymentVault4626` recall is still too
expensive to meet the intended scale targets, so the six red tests stay red
rather than relaxing their thresholds. Correlated execution failures remain
local to the exact child address, while honest zero liquidity advances the
persistent cursor without opening a venue timeout.

## Keeper and asynchronous exit coverage

The current CuratorVault protocol-payment settlement is permissionless, but
the caller receives neither paired asset nor CDT. The harness pins that behavior.

DeploymentVault yield intents already pay a user-selected keeper from realized
yield, and the focused regression confirms the productive keeper is paid once
while a no-op replay pays nothing. The existing USDe adapter has the required
two-call asynchronous exit lifecycle:

1. a permissionless keeper starts the cooldown (115,081 gas);
2. after maturity, a permissionless keeper claims the unstake (39,231 gas).

Those two USDe lifecycle calls currently pay no keeper compensation. A
curator-funded execution reserve or another explicit two-call compensation
mechanism therefore remains backlog; the existing yield-intent keeper fee does
not compensate async start/finalize calls.

## Reproduction

```bash
FOUNDRY_JOBS=1 FOUNDRY_TEST=test/CarryRedemptionGasHarness.t.sol \
  forge test --offline --threads 1 --gas-limit 30000000 \
  --match-path test/CarryRedemptionGasHarness.t.sol -vv

FOUNDRY_JOBS=1 forge test --offline --threads 1 --gas-limit 30000000 \
  --match-path test/DeploymentVault/Intents.t.sol \
  --match-test test_fulfill_distribute_productiveKeeperPaidExactlyOnceAndReplayPreservesState -vv

FOUNDRY_JOBS=1 forge test --offline --threads 1 --gas-limit 30000000 \
  --match-path test/DeploymentVault/USDe.t.sol \
  --match-test 'test_(Gas_startCooldown_permissionlessDivestedCrank|Gas_claimUnstake_permissionlessMatureCrank|delayedExit_arbitraryKeepersProgressExactlyOnceAndConserveAccounting)' -vv
```

Current result: 19/25 harness tests pass and the six named architecture targets
remain intentionally red. The adjacent real RedemptionEngine integration suite
passes 8/8 after its Transmuter metadata seam was brought back into conformance.
The last focused keeper evidence remains 1/1 for DeploymentVault intents and
3/3 for the USDe async-exit lifecycle.
