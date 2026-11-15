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
