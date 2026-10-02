# Targeted mutation campaign — RedemptionEngine rate-checkpoint gas budget

Date: 2026-09-21

Target: `contracts/RedemptionEngine.sol::RATE_CHECKPOINT_GAS`

Defect class: a bounded cross-organ call uses a historical gas measurement and
turns a valid state transition into a production-path revert after the callee's
state work grows.

## Instance

At the first mature lender redemption, one Registry checkpoint must perform two
state changes together:

1. expire the vault's first-draw bootstrap rate, moving redemption membership
   from band 10 to band 0; and
2. move fully matured Transmuter exposure from zero indexed AUM to positive
   indexed AUM, including the first avoidance-tree insertion.

The persistent-cold transition currently uses 464,311 gas. The prior
400,000-gas call
frame exhausted gas inside `CuratorRateIndex.syncVault`; the compiler trace
reported `ReentrancySentryOOG`, and `RedemptionEngine` wrapped the failed
Registry call as `RateCheckpointFailed(vault, 10, 0)`. The `10` is the captured
redemption bucket, not a timestamp.

## Fix

`RATE_CHECKPOINT_GAS` is 525,000. This leaves 60,689 gas above the measured
compound transition. `_hasCheckpointAndServiceGas` already derives the larger
EIP-150 forwarding margin from that constant and retains the unchanged
1,200,000 service frame, 350,000 post-service reserve, and call overhead.

No rate, maturity, rank, settlement, or failure-isolation rule changes.

## Three bug-to-hardening artifacts

1. **Instance regression:**
   `test_Regression_FirstMaturityCheckpointDoesNotRevertEngineRoute` exercises
   the lender-facing engine route at first maturity. It requires the bounded
   checkpoint to complete, exact `served + unused == input` conservation, some
   available idle service, and expired ordinary bootstrap authority.
2. **Class detector:**
   `test_Gas_ScanFreeFirstMaturityCheckpointPersistentColdState` directly
   measures the persistent-cold compound transition and requires it to remain
   below the production `RATE_CHECKPOINT_GAS` frame. It is deliberately
   unprimed, so a keeper call cannot hide the boundary.
   `test_Gas_MaximumMaturityCardinalityWithPhiExpiryFitsCheckpointFrame`
   closes the history-cardinality question without 604,800 setup transactions:
   it storage-layout-pins the exact cold nodes the production binary search
   reads at the natural maximum one-lot-per-second seven-day horizon, composes
   lazy phi expiry and the first positive avoidance insertion, and measures
   463,566 gas. Same-timestamp exposure increases coalesce, so 604,800 is the
   largest reachable search cardinality.
3. **Wiring:** all three tests live in
   `test/CarryRedemptionGasHarness.t.sol` and run under ordinary `forge test`.

## Negative control

The production constant was temporarily restored to 400,000 while both tests
were run together. Both detectors failed:

```text
test_Gas_ScanFreeFirstMaturityCheckpointPersistentColdState
  464,268 >= 400,000

test_Regression_FirstMaturityCheckpointDoesNotRevertEngineRoute
  RateCheckpointFailed(vault, 10, 0)
```

The 400,000 mutation log is
`/private/tmp/rate-checkpoint-negative-400k.log`, SHA-256
`f86d17a699ef187f9915e10f161fd7683817b24e0cf4cb796868eb92102da446`.
The worktree now includes the isolated, defensive reproduction command
`scripts/check-redemption-rate-checkpoint-negative-control.sh`. It copies only
the local contracts/tests/deploy scripts into a temporary sandbox, changes the
checkpoint constant there, and requires all three detectors to reject 400,000.
Its verified log is `/private/tmp/rate-checkpoint-reproducible-negative.log`,
SHA-256
`9e1d518cce9ee5423f4554df445431714a4285dac9f6730cbfa9408ece826546`.

After restoring 525,000, both tests pass. The targeted post-fix log is
`/private/tmp/rate-checkpoint-after-targeted.log`, SHA-256
`0771742acf9b26e10b168819552f77604120228e2c3481a67d2104e4ce3c4cb1`.
The final three-detector rerun, including maximum cardinality, is
`/private/tmp/rate-checkpoint-final-targeted.log`, SHA-256
`421cb7fddfa0585093f8cf08553269ce3716609679b6724d5daf3668dd6871f8`.

## Adjacent verification

- Full Carry redemption harness: 16 passed and 6 deliberately red architecture
  targets. Every healthy correctness path now crosses first maturity; remaining
  reds are the already-open child-call, scale, correlated-failure, cursor, and
  aspirational gas targets. Log:
  `/private/tmp/rate-checkpoint-final-full-harness.log`, SHA-256
  `f181fb2a4e5d95838f77d707d4ae3258685e4ba0a58093048c204924b47eb8ac`.
- `RedemptionEngineTest`: 36/36.
- `RedemptionEngineNativeDecimalsTest`: 11/11.
- `TransmuterShareRedemptionTest`: 24/24.
- `CuratorPhiIntegrationTest`: 22/22.
- `RedemptionEngineIntegrationTest`: 8/8 after its test-only `DrawSeam` was
  brought back into the production factory's paired-asset metadata contract
  (`pairedAsset`, `pairedAssetDecimals`, and `pairedScale`).

## Verdict

The literal-budget mutation is killed by the production-route instance
regression and the direct compound-transition class detector. The additional
maximum-cardinality detector closes the fixed-frame search-depth concern at the
largest timestamp-distinct deque reachable in the seven-day horizon. The fix
restores lender-redemption liveness without weakening accounting or raising the
separate 200,000-gas child venue frame.
