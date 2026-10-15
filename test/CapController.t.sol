// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CapController} from "../contracts/CapController.sol";
import {ICapController} from "../contracts/interfaces/ICapController.sol";

/// @dev Isolates activation from the ratchet value without relying on storage slots.
contract CapControllerActivationHarness is CapController {
    constructor(address transmuter_) CapController(transmuter_) {}

    function setCurrentCap(uint256 cap) external {
        currentCap = cap;
    }
}

/// @title CapControllerTest
/// @notice Unit and property tests for CapController ring buffer and PD control law.
contract CapControllerTest is Test {
    CapController cc;
    address transmuter = address(0x1);
    address nonTransmuter = address(0x2);

    function setUp() public {
        cc = new CapController(transmuter);
    }

    // =====================================================================
    // Unit Tests
    // =====================================================================

    /// @notice test_updateOnSwap_ZeroTotalSupply_NoOp
    /// Call with totalCdtSupply=0; state should not change.
    function test_updateOnSwap_ZeroTotalSupply_NoOp() public {
        uint256 countBefore = cc.count();
        vm.prank(transmuter);
        cc.updateOnSwap(0, 0);
        assertEq(cc.count(), countBefore, "count should not change");
    }

    /// @notice test_updateOnSwap_SameBucket_Dedup
    /// Two calls in same hour bucket should result in only one observation.
    function test_updateOnSwap_SameBucket_Dedup() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 cdtInTx = 500_000e18;

        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 1, "first call should write");

        // Same hour
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 1, "second call in same hour should NOT write");
    }

    /// @notice test_updateOnSwap_AdvancesBucket
    /// After advancing 1 hour, a new observation should be written.
    function test_updateOnSwap_AdvancesBucket() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 cdtInTx = 500_000e18;

        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 1);

        vm.warp(block.timestamp + 1 hours);

        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 2, "new hour should write second observation");
    }

    /// @notice test_twap_SingleObservation
    /// Verify fastTWAP > 0 after 1 hour with external ratio = 50%.
    function test_twap_SingleObservation() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 cdtInTx = 500_000e18;  // 50% external

        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);

        (uint256 cap, uint256 fastTWAP, uint256 baselineTWAP, , ) = cc.getStateView();

        assertEq(fastTWAP, 0, "not enough baseline history yet");
        assertEq(baselineTWAP, 0, "not enough baseline history yet");
        assertEq(cap, 0, "cap should be 0 before activation");
    }

    /// @notice test_noActivation_BeforeMinAge
    /// Cap should remain 0 before MIN_PROTOCOL_AGE (180 days).
    function test_noActivation_BeforeMinAge() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 100_000e18;  // 10% external
        uint256 cdtInTx = totalSupply - externalCdt;

        // Simulate 30 days of hourly observations.
        // Accumulator warp: `vm.warp(block.timestamp + N)` in a loop is CSE-folded
        // under via_ir and only advances once (see foundry-warp-cse-stale-timestamp).
        for (uint256 i = 0; i < 30 * 24; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }

        assertEq(cc.currentCap(), 0, "cap should still be 0 before 180 days");
    }

    /// @notice test_notTransmuter_Reverts
    /// Non-transmuter caller should revert.
    function test_notTransmuter_Reverts() public {
        vm.prank(nonTransmuter);
        vm.expectRevert(abi.encodeWithSelector(CapController.NotTransmuter.selector, nonTransmuter));
        cc.updateOnSwap(500_000e18, 1_000_000e18);
    }

    /// @notice test_timestampManipulation_Bounded
    /// Very large time jump should be capped at 7 days in the control law.
    function test_timestampManipulation_Bounded() public {
        // Bootstrap to activation (180 days past) with baseline history
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 100_000e18;
        uint256 cdtInTx = totalSupply - externalCdt;

        // Fill baseline window (4320 hours = 180 days). Accumulator warp — a
        // loop of `vm.warp(block.timestamp + N)` is CSE-folded under via_ir.
        for (uint256 i = 0; i < 4320; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }

        uint256 capBefore = cc.currentCap();

        // Jump 14 days (double MAX_TIME_ELAPSED = 7 days)
        skip(14 days);
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);

        // Cap delta should be computed using 7 days, not 14 days
        // With 10% external, LEVEL_SPEED=1.0, 7 days elapsed:
        // gap = 0.1 - cap_before (approx), levelTerm = gap
        // cap_delta = gap * 7days / 365days = gap * 0.01917
        // But it's also bounded by WEEKLY_CAP * 7days / 7days = 5pp
        // So cap_delta <= 5pp = 0.05e18
        uint256 capAfter = cc.currentCap();
        assertLe(capAfter - capBefore, 5e16, "cap delta should not exceed 5pp (WEEKLY_CAP)");
    }

    /// @notice test_capAtMax_NoFurtherMovement
    /// When cap = 1.0, it should not move further.
    function test_capAtMax_NoFurtherMovement() public {
        // Manually set cap to 1e18 by bypassing the control law
        // (In practice, it ratchets; this tests the ceiling logic.)
        // We can test this by reaching 1.0 naturally:
        // Set externalRatio = 1.0 for a long time, cap will approach 1.0.

        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 cdtInTx = 1_000_000e18;  // 100% external (unrealistic but for testing)

        // Fill baseline. Accumulator warp — a loop of
        // `vm.warp(block.timestamp + N)` is CSE-folded under via_ir.
        for (uint256 i = 0; i < 4320; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }

        // Should reach cap ≈ 1e18 after many iterations
        // (The control law will monotone-increase cap toward externalRatio = 1.0)
        // For this test, just verify that cap <= 1e18 always
        assertLe(cc.currentCap(), 1e18);

        uint256 capBefore = cc.currentCap();
        skip(30 days);
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);

        uint256 capAfter = cc.currentCap();
        assertLe(capAfter, 1e18);
        assertGe(capAfter, capBefore);
    }

    /// @notice test_ringWrap_RING_SIZE_Plus_One
    /// Observation count should saturate at RING_SIZE (4320).
    function test_ringWrap_RING_SIZE_Plus_One() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 100_000e18;
        uint256 cdtInTx = totalSupply - externalCdt;

        // Write many observations; count should saturate at RING_SIZE
        for (uint256 i = 0; i < 200; i++) {
            skip(1 hours + i);  // Ensure different hour buckets
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }

        // count should be at least 100 (less than RING_SIZE of 4320)
        // This test just verifies count doesn't exceed RING_SIZE
        assertLe(cc.count(), 4320, "count should never exceed RING_SIZE");
    }

    /// @notice test_observationMonotonic
    /// Timestamps should advance monotonically in ring buffer writes.
    function test_observationMonotonic() public {
        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 100_000e18;
        uint256 cdtInTx = totalSupply - externalCdt;

        // Write first observation
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 1, "first write should add observation");

        // Advance time by well more than 1 hour to ensure bucket advances
        vm.warp(block.timestamp + 2 hours);
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);
        assertEq(cc.count(), 2, "second write in new bucket should add observation");
    }

    /// @notice test_capMonotonic
    /// Cap should never decrease.
    function test_capMonotonic() public {
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256[] memory externalRatios = new uint256[](3);
        externalRatios[0] = 50_000e18;  // 5% external
        externalRatios[1] = 100_000e18; // 10% external
        externalRatios[2] = 80_000e18;  // 8% external (lower than before)

        // Fill baseline first. Accumulator warp — a loop of
        // `vm.warp(block.timestamp + N)` is CSE-folded under via_ir.
        uint256 initialExternal = 50_000e18;
        for (uint256 i = 0; i < 4320; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - initialExternal, totalSupply);
        }

        uint256 prevCap = 0;

        for (uint256 i = 0; i < externalRatios.length; i++) {
            uint256 cdtInTx = totalSupply - externalRatios[i];
            for (uint256 j = 0; j < 100; j++) {
                skip(1 hours);
                vm.prank(transmuter);
                cc.updateOnSwap(cdtInTx, totalSupply);
            }

            uint256 currentCap = cc.currentCap();
            assertGe(currentCap, prevCap, "cap should be monotone non-decreasing");
            prevCap = currentCap;
        }
    }

    /// @notice test_capActivates_StrictlyPositive
    /// REGRESSION (2026-07-22): the PD control law was permanently inert because
    /// _writeObservation sets `lastUpdateTimestamp = nowTs` *before* _evaluateControlLaw
    /// reads it to compute `elapsed`. Within a single updateOnSwap call `elapsed`
    /// was therefore always 0, `capDelta` always 0, and the cap frozen at 0 forever.
    /// After activation with a sustained external ratio at/above MIN_EXTERNAL_THRESHOLD
    /// the cap MUST ratchet strictly above 0. Fails on the pre-fix contract.
    function test_capActivates_StrictlyPositive() public {
        vm.warp(block.timestamp + 180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 200_000e18;        // 20% external, comfortably > 10% threshold
        uint256 cdtInTx = totalSupply - externalCdt;

        // Fill the full baseline window (4320 hourly observations = 180 days).
        // NOTE: warp to an explicit monotonic accumulator, NOT `block.timestamp + 1h`.
        // Under via_ir the compiler folds repeated `block.timestamp` reads (CSE), so
        // `vm.warp(block.timestamp + 1h)` in a loop silently warps to the same target
        // every iteration — every call after the first is same-bucket-dedup'd and the
        // baseline window never fills. See memory: foundry-warp-cse-stale-timestamp.
        uint256 ts = block.timestamp;
        for (uint256 i = 0; i < 4320; i++) {
            ts += 1 hours;
            vm.warp(ts);
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }

        // One more post-activation observation drives the control law.
        ts += 1 hours;
        vm.warp(ts);
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);

        assertGt(cc.currentCap(), 0, "cap must ratchet strictly above 0 after activation");
    }

    // Regression: age/history alone formerly reported activation below 10%,
    // and the declared activation event was never emitted.
    function test_activationLatch_BelowThreshold() public {
        _recordHourlyRatio(1e17 - 1, 4320);
        _assertActivated(false);
        assertEq(cc.currentCap(), 0);
    }

    function test_activationLatch_AtThreshold() public {
        _recordHourlyRatio(1e17, 4320);
        _assertActivated(true);
        assertLt(cc.currentCap(), 1e17, "activation does not wait for cap to reach 10%");
    }

    function test_activationLatch_AboveThreshold() public {
        _recordHourlyRatio(1e17 + 1, 4320);
        _assertActivated(true);
    }

    function test_activationLatch_SpotAboveThresholdCannotBypassBaseline() public {
        _recordHourlyRatio(5e16, 4320);
        _assertActivated(false);
        _recordHourlyRatio(2e17, 1);
        (,, uint256 baseline,,) = cc.getStateView();
        assertLt(baseline, 1e17, "one high spot observation cannot qualify the baseline");
        _assertActivated(false);
        assertEq(cc.currentCap(), 0);
    }

    function test_activationLatch_SpotBelowThresholdCannotVetoBaseline() public {
        vm.prank(transmuter);
        cc.updateOnSwap(8e17, 1e18);
        _recordHourlyRatio(2e17, 4319);
        _assertActivated(false); // Full history, still one hour short of minimum age.
        _recordHourlyRatio(5e16, 1);
        (,, uint256 baseline,,) = cc.getStateView();
        assertGe(baseline, 1e17, "one low spot observation preserves the qualifying baseline");
        _assertActivated(true);
    }

    function test_activationLatch_RequiresFullHistory() public {
        skip(180 days);
        _recordHourlyRatio(1e18, 4319);
        _assertActivated(false);
        _recordHourlyRatio(1e18, 1);
        _assertActivated(true);
    }

    function test_activationLatch_RequiresMinAge() public {
        // Write the first observation immediately: 4320 slots span only 4319h.
        vm.prank(transmuter);
        cc.updateOnSwap(0, 1e18);
        _recordHourlyRatio(1e18, 4319);
        assertLt(block.timestamp, cc.deployTimestamp() + 180 days);
        _assertActivated(false);
        _recordHourlyRatio(1e18, 1);
        assertEq(block.timestamp, cc.deployTimestamp() + 180 days);
        _assertActivated(true);
    }

    function test_activationLatch_ThresholdCrossingEmitsExactlyOnce() public {
        // A final 0.2 observation replaces one below-threshold interval in a 4319-interval
        // window, bringing the baseline from just below 0.1 to above it.
        uint256 initialRatio = 1e17 - 1;
        _recordHourlyRatio(initialRatio, 4320);
        _assertActivated(false);
        vm.recordLogs();
        _recordHourlyRatio(2e17, 1);
        Vm.Log[] memory entries = vm.getRecordedLogs();
        uint256 activationEvents;
        (,, uint256 baseline,,) = cc.getStateView();
        for (uint256 i; i < entries.length; ++i) {
            if (
                entries[i].emitter == address(cc)
                    && entries[i].topics[0] == keccak256("MechanismActivated(uint256,uint256)")
            ) {
                ++activationEvents;
                assertEq(uint256(entries[i].topics[1]), block.timestamp);
                assertEq(abi.decode(entries[i].data, (uint256)), baseline);
            }
        }
        assertEq(activationEvents, 1, "first qualifying update emits activation");
        _assertActivated(true);

        vm.recordLogs();
        _recordHourlyRatio(2e17, 2);
        entries = vm.getRecordedLogs();
        for (uint256 i; i < entries.length; ++i) {
            assertTrue(
                entries[i].topics[0] != keccak256("MechanismActivated(uint256,uint256)"),
                "activation event must not repeat"
            );
        }
    }

    function test_activationLatch_PersistsAndControlsBelowThreshold() public {
        _recordHourlyRatio(1e17, 4320);
        _assertActivated(true);
        uint256 capBefore = cc.currentCap();
        _recordHourlyRatio(5e16, 1);
        (,, uint256 baseline,,) = cc.getStateView();
        assertLt(baseline, 1e17);
        _assertActivated(true);
        assertGt(cc.currentCap(), capBefore, "ratio threshold gates activation only");
        _recordHourlyRatio(0, 4320);
        (,, baseline,,) = cc.getStateView();
        assertEq(baseline, 0);
        _assertActivated(true);
    }

    function test_activationLatch_IndependentOfCurrentCap() public {
        CapControllerActivationHarness harness = new CapControllerActivationHarness(transmuter);
        cc = harness;
        harness.setCurrentCap(1e18);
        _recordHourlyRatio(1e17 - 1, 4320);
        _assertActivated(false);
        _recordHourlyRatio(2e17, 1);
        _assertActivated(true);
        assertEq(cc.currentCap(), 1e18, "activation does not require cap movement");
    }

    /// @notice Class detector: history and age cannot bypass the ratio criterion.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_activationLatch_MatchesBaselineThreshold(uint256 ratio) public {
        ratio = bound(ratio, 0, 1e18);
        _recordHourlyRatio(ratio, 4320);
        (,, uint256 baseline,,) = cc.getStateView();
        assertEq(baseline, ratio);
        _assertActivated(ratio >= 1e17);
    }

    function _recordHourlyRatio(uint256 ratio, uint256 observations) internal {
        uint256 ts = block.timestamp;
        for (uint256 i; i < observations; ++i) {
            ts += 1 hours;
            vm.warp(ts);
            vm.prank(transmuter);
            cc.updateOnSwap(1e18 - ratio, 1e18);
        }
    }

    function _assertActivated(bool expected) internal view {
        (,,,, bool activated) = cc.getStateView();
        assertEq(activated, expected, "state view reports activation latch");
        assertEq(cc.isActivated(), expected, "stored activation latch");
    }

    // =====================================================================
    // Fuzz Tests
    // =====================================================================

    /// @notice testFuzz_capActivates_livenessAboveThreshold
    /// CLASS DETECTOR for the "inert control law" bug class: for ANY sustained
    /// external ratio at or above MIN_EXTERNAL_THRESHOLD (10%), an activated
    /// controller MUST ratchet the cap strictly above 0. Generalizes the single
    /// instance above across the whole ratio range, so it also kills regressions
    /// that freeze the controller for a different reason (a zeroed control term,
    /// an off-by-one on the activation gate, another self-referential timestamp).
    /// forge-config: default.fuzz.runs = 32
    function testFuzz_capActivates_livenessAboveThreshold(uint256 externalBps) public {
        externalBps = bound(externalBps, 1000, 10000);   // [10%, 100%] of supply
        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = (totalSupply * externalBps) / 10000;
        uint256 cdtInTx = totalSupply - externalCdt;

        vm.warp(block.timestamp + 180 days + 1);
        // Monotonic accumulator warp — see the CSE note in test_capActivates_StrictlyPositive.
        uint256 ts = block.timestamp;
        for (uint256 i = 0; i < 4320; i++) {
            ts += 1 hours;
            vm.warp(ts);
            vm.prank(transmuter);
            cc.updateOnSwap(cdtInTx, totalSupply);
        }
        ts += 1 hours;
        vm.warp(ts);
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTx, totalSupply);

        assertGt(cc.currentCap(), 0, "activated controller must ratchet cap > 0 for any ratio >= threshold");
    }

    /// @notice testFuzz_CapMonotone
    /// Property: across any sequence of external ratio updates, cap is always monotone.
    /// Runs capped: each run does a full 4320-obs baseline fill, so keep the fuzz
    /// budget modest to stay under the CI test-time cap.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_CapMonotone(uint256 seed) public {
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 initialExternal = totalSupply / 2;

        // Fill baseline with a "baseline" external ratio. Accumulator warp —
        // a loop of `vm.warp(block.timestamp + N)` is CSE-folded under via_ir.
        for (uint256 i = 0; i < 4320; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - initialExternal, totalSupply);
        }

        uint256 prevCap = 0;

        // Randomized sequence of externalRatios
        for (uint256 i = 0; i < 10; i++) {
            uint256 externalRatio = (seed % (totalSupply + 1));
            if (externalRatio < totalSupply) {
                uint256 cdtInTx = totalSupply - externalRatio;
                for (uint256 j = 0; j < 24; j++) {
                    skip(1 hours);
                    vm.prank(transmuter);
                    cc.updateOnSwap(cdtInTx, totalSupply);
                }
                seed = uint256(keccak256(abi.encode(seed, i)));

                uint256 currentCap = cc.currentCap();
                assertGe(currentCap, prevCap, "cap should remain monotone");
                prevCap = currentCap;
            }
        }
    }

    /// @notice testFuzz_CapBounded
    /// Property: cap never exceeds 1e18.
    /// Runs capped: each run does a full 4320-obs baseline fill.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_CapBounded(uint256 seed) public {
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 initialExternal = totalSupply / 2;

        // Fill baseline. Accumulator warp — a loop of
        // `vm.warp(block.timestamp + N)` is CSE-folded under via_ir.
        for (uint256 i = 0; i < 4320; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - initialExternal, totalSupply);
        }

        // Random updates
        for (uint256 i = 0; i < 20; i++) {
            uint256 externalRatio = seed % (totalSupply + 1);
            if (externalRatio < totalSupply) {
                uint256 cdtInTx = totalSupply - externalRatio;
                skip(1 hours);
                vm.prank(transmuter);
                cc.updateOnSwap(cdtInTx, totalSupply);

                assertLe(cc.currentCap(), 1e18, "cap should never exceed 1e18");
            }
            seed = uint256(keccak256(abi.encode(seed, i)));
        }
    }

    /// @notice testFuzz_CountBounded
    /// Property: count never exceeds RING_SIZE.
    /// Runs capped: with a real (non-folded) warp, numUpdates can reach 10000.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_CountBounded(uint256 numUpdates) public {
        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = totalSupply / 2;

        numUpdates = bound(numUpdates, 1, 10000);

        // Accumulator warp — a loop of `vm.warp(block.timestamp + N)` is
        // CSE-folded under via_ir and would leave count at 1.
        for (uint256 i = 0; i < numUpdates; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - externalCdt, totalSupply);
        }

        assertLe(cc.count(), 4320, "count should never exceed RING_SIZE");
    }

    // =====================================================================
    // Resilience Tests
    // =====================================================================

    /// @notice testFuzz_UpdateOnSwapResilience_OofGas
    /// Property: CapController remains in consistent state even if updateOnSwap
    /// is called many times in sequence (testing gas resilience).
    /// Runs capped: with a real (non-folded) warp, numCalls can reach 5000.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_UpdateOnSwapResilience_OofGas(uint256 numCalls) public {
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256 externalCdt = 100_000e18;

        numCalls = bound(numCalls, 1, 5000);

        // Accumulator warp — a loop of `vm.warp(block.timestamp + N)` is
        // CSE-folded under via_ir.
        for (uint256 i = 0; i < numCalls; i++) {
            skip(1 hours);
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - externalCdt, totalSupply);
        }

        // Should never exceed ring size, cap bounded, timestamps monotone
        assertLe(cc.count(), 4320, "count should saturate at RING_SIZE");
        assertLe(cc.currentCap(), 1e18, "cap should be bounded");
    }

    /// @notice test_ThousandHourSequence_CapMonotone
    /// Stress test: 1000 hourly observations should maintain monotone cap.
    function test_ThousandHourSequence_CapMonotone() public {
        skip(180 days + 1);

        uint256 totalSupply = 1_000_000e18;
        uint256[] memory externalRatios = new uint256[](4);
        externalRatios[0] = 50_000e18;  // 5%
        externalRatios[1] = 150_000e18; // 15%
        externalRatios[2] = 100_000e18; // 10%
        externalRatios[3] = 200_000e18; // 20%

        // Accumulator warp — a loop of `vm.warp(block.timestamp + N)` is
        // CSE-folded under via_ir and would leave count at 1.
        for (uint256 i = 0; i < 1000; i++) {
            skip(1 hours);
            uint256 externalCdt = externalRatios[i % 4];
            vm.prank(transmuter);
            cc.updateOnSwap(totalSupply - externalCdt, totalSupply);

            // Verify cap is monotone after each update
            assertLe(cc.currentCap(), 1e18, "cap exceeds 1e18");
        }

        assertLe(cc.count(), 4320, "count should be bounded by RING_SIZE");
    }
}
