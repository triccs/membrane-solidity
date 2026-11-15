# Phi redemption trigger hardening

## Scope

The instance defects were:

1. `RedemptionEngine` called `recordPhiBreach` after every positive assignment,
   including full service.
2. `CuratorRegistry.redemptionBucketOf` interpreted a released
   `phiRankRate == 0` sentinel as bucket zero instead of using the ordinary rate.

The affected class is a consequence state machine triggered by assignment rather
than measured failure, plus a cleared override sentinel being treated as data.

## Detectors and wiring

- Instance regressions:
  `test_Phi_OnlyUnderServiceTriggers_FullPartialAndZero`,
  `test_PhiReindexPreservesSwapPopCursorReplacement`, and
  `test_AfterPhiReleaseRedemptionRankFallsBackToOrdinaryRate`.
- Real-route regressions:
  `test_PartialServiceThroughRealRouteTripsPhiAndUpdatesExactLedgers`,
  `test_ZeroServiceThroughRealRouteTripsPhiAndRoutesExactFundedCharge`, and
  `test_PhiRevenueRouteFailureRollsBackRealUnderServiceAtomically` traverse
  Transmuter, Engine, Registry, escrow, and paired-revenue custody.
- Class detector:
  `testFuzz_PhiTriggerIffPositiveAssignmentIsUnderServed` varies actual service
  from zero through the complete positive assignment and asserts that the
  Registry incident hook is called exactly once iff service is short.
- Wiring: all detectors are ordinary Foundry tests under `test/` and therefore
  run through the repository's standard `forge test` CI gate.

## Negative control

Before the source correction, the focused suite compiled and failed four
regressions: full service recorded one incident, the fuzz detector reduced to a
full-service counterexample, the full/partial/zero matrix failed its full-service
case, and the nonzero-bucket cursor was not persisted across a phi swap-pop.
After the correction, the same focused suite passes. Restoring the unconditional
incident call makes the class detector fail whenever `actual == requested`.

## Result

The detector kills the unconditional-call mutant and the zero-sentinel release
regression. A separate full campaign is unnecessary for these two single-branch
mutants because their negative controls were exercised directly by the focused
suite.
