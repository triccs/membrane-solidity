# CapController activation-latch negative control

Date: 2026-10-15

Target: `contracts/CapController.sol::_evaluateControlLaw` and `getStateView`.

The old state view reported activation from protocol age and observation count
alone. It could report `true` when the baseline external-CDT ratio remained
below the 10% activation threshold. The declared activation event was not
emitted. The correction stores a one-way latch after all three gates pass and
emits `MechanismActivated` on that transition only.

## Three artifacts

1. **Instance regressions:** `test_activationLatch_BelowThreshold` and
   `test_activationLatch_ThresholdCrossingEmitsExactlyOnce` in
   `test/CapController.t.sol` reject the former view and event behavior.
2. **Class detector:** `testFuzz_activationLatch_MatchesBaselineThreshold`
   varies the external ratio across the full `[0, 1e18]` range. Mixed-history
   tests distinguish a baseline-window decision from a spot-ratio decision.
3. **Wiring:** these tests run in the standard `forge test` suite without a
   special CI configuration.

## Detector negative control

Temporarily replaced the initial-activation guard
`if (baselineTWAP < MIN_EXTERNAL_THRESHOLD) return;` with
`if (false) return;`. Both the deterministic below-threshold regression and
the fuzz class detector failed. The original source was restored immediately.
The negative-control log is `/private/tmp/carry-cap-activation-mutant.log`
(SHA-256 `f40f5d45461d272a07ad21412f8e65778073eb517a43d1c3be61cb06c8ae6f0a`).

After restoration, `forge test --offline --match-path test/CapController.t.sol -vv`
passed **29/29** tests. The final log is
`/private/tmp/carry-cap-activation-post-mutant.log`
(SHA-256 `7a85f2979ddec0fe71f71f959adc5bb5261a95d0c1489bac7b32ae52c181742e`).
The new Quint model typechecks and its activation invariant passed 1,000
bounded simulation samples. The compiled CapController runtime increased from
2,247 to 2,297 bytes. `forge script script/DeployFullSystem.s.sol --offline
--sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38` completed its
deployment conformance simulation. The whole test suite was not run.

The default online Forge invocation crashed in the host's macOS system-proxy
initialization after compilation, before test results. Offline mode avoided
that environment failure; no test assertion was bypassed.
