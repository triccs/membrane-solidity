// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// L7 kill tests for the money-paths-2 CapController campaign
// (scripts/targeted-mut-capcontroller.sh, docs/MUT2-MONEY-PATHS-REPORT.md).
// The existing suite asserts only directional properties (cap > 0, cap
// monotone, cap <= 1). These tests pin VALUES: the external-ratio TWAP and
// the exact cap step the control law produces, so arithmetic mutants that keep
// the direction right still go red.
//
// Time advances with an explicit accumulator (`ts += ...; vm.warp(ts)`):
// under via_ir, repeated `vm.warp(block.timestamp + N)` is CSE-folded.

import {Test} from "forge-std/Test.sol";
import {CapController} from "../contracts/CapController.sol";

contract CapControllerKillTest is Test {
    CapController internal cc;
    address internal constant TM = address(0x1);
    uint256 internal ts;

    uint256 internal constant SUPPLY = 1_000_000e18;
    uint256 internal constant HOUR = 3600;
    uint256 internal constant YEAR = 31_536_000;
    uint256 internal constant WEEK = 604_800;

    function setUp() public {
        cc = new CapController(TM);
        ts = block.timestamp;
    }

    function _obs(uint256 cdtInTransmuter, uint256 dt) internal {
        ts += dt;
        vm.warp(ts);
        vm.prank(TM);
        cc.updateOnSwap(cdtInTransmuter, SUPPLY);
    }

    /// @dev Age the protocol past MIN_PROTOCOL_AGE, then fill the 4320-slot
    ///      baseline window hourly at a constant external ratio.
    function _activate(uint256 externalBps) internal {
        ts += 180 days + 1;
        vm.warp(ts);
        uint256 inTm = SUPPLY - (SUPPLY * externalBps) / 10_000;
        for (uint256 i = 0; i < 4320; i++) {
            _obs(inTm, HOUR);
        }
    }

    /// @notice Kills CC01 (external ratio computed from the IN-Transmuter
    ///         share) and CC03 (cumulative not weighted by elapsed time). The
    ///         fast TWAP of a constant 20% external ratio is exactly 0.2e18.
    function test_Kill_Twap_EqualsConstantExternalRatio() public {
        _activate(2_000);
        (, uint256 fast, uint256 baseline,,) = cc.getStateView();
        assertEq(fast, 0.2e18, "fast TWAP = 20% external");
        assertEq(baseline, 0.2e18, "baseline TWAP = 20% external");
    }

    /// @notice Kills CC08 (gap = target, not target - cap), CC12 (per-week
    ///         instead of per-year rate) and CC14 (`/ (totalElapsed + 1)`).
    ///         From cap 0 with a 20% ratio and a 1-hour step, the level term is
    ///         0.2/yr, so the first step is exactly 0.2e18 * 3600 / YEAR.
    function test_Kill_FirstCapStep_ExactLevelTerm() public {
        _activate(2_000);
        uint256 capAfterFill = cc.currentCap();
        // The fill's own post-activation steps already moved the cap; take one
        // more hourly step and check it against the closed form.
        uint256 inTm = SUPPLY - (SUPPLY * 2_000) / 10_000;
        _obs(inTm, HOUR);
        uint256 cap = cc.currentCap();
        uint256 expectedDelta = ((0.2e18 - capAfterFill) * HOUR) / YEAR;
        assertEq(cap - capAfterFill, expectedDelta, "one-hour level step = gap * 1h / 1y");
    }

    /// @notice Kills CC07 (MIN_EXTERNAL_THRESHOLD gate dropped). Below a 10%
    ///         baseline external ratio the cap never moves.
    function test_Kill_BelowMinExternalThreshold_CapStaysZero() public {
        _activate(500); // 5% external
        _obs(SUPPLY - (SUPPLY * 500) / 10_000, HOUR);
        assertEq(cc.currentCap(), 0, "5% < 10% threshold: inert");
    }

    /// @notice Kills CC06 (activation gated on the FAST window slot count).
    ///         After the protocol is old enough but with only ~31 days of
    ///         observations (> fast 720 slots, < baseline 4320 slots), the
    ///         controller must still be inert.
    function test_Kill_BaselineWindowMustFillBeforeActivation() public {
        ts += 180 days + 1;
        vm.warp(ts);
        uint256 inTm = SUPPLY - (SUPPLY * 5_000) / 10_000; // 50% external
        for (uint256 i = 0; i < 750; i++) {
            _obs(inTm, HOUR);
        }
        assertEq(cc.currentCap(), 0, "baseline window not full: inert");
    }

    /// @notice Kills CC05 (MIN_PROTOCOL_AGE gate reduced to deploy time).
    ///         Dedup allows at most one observation per hour, so the 4320-slot
    ///         baseline can fill no earlier than deploy + 4319 h = 180 d - 1 h.
    ///         At that instant the age gate is the ONLY thing holding the cap.
    function test_Kill_MinProtocolAge_GatesTheLastHourBeforeDay180() public {
        uint256 inTm = SUPPLY - (SUPPLY * 5_000) / 10_000; // 50% external
        _obs(inTm, 0); // first observation at deploy time
        for (uint256 i = 1; i < 4320; i++) {
            _obs(inTm, HOUR);
        }
        assertEq(cc.count(), 4320, "precondition: baseline window full");
        assertLt(ts, cc.deployTimestamp() + 180 days, "precondition: younger than 180 days");
        assertEq(cc.currentCap(), 0, "age gate holds the cap at 0");
    }

    /// @notice Kills CC10 (7-day elapsed clamp dropped). A 30-day gap between
    ///         observations must advance the cap as if only 7 days passed:
    ///         step <= max rate (level 1/yr + derivative 1/yr) * 7 d / 1 y.
    function test_Kill_LargeGap_ElapsedClampedToSevenDays() public {
        _activate(10_000);
        uint256 before = cc.currentCap();
        _obs(0, 30 days); // 100% external, huge elapsed
        uint256 step = cc.currentCap() - before;
        assertGt(step, 0, "precondition: the controller moves");
        assertLe(step, (2e18 * 7 days) / YEAR, "elapsed clamped to 7 days");
    }

    /// @notice Kills CC02 (same-hour bucket dedup dropped). A second update in
    ///         the same hour bucket is a no-op: no new observation and no cap
    ///         movement.
    function test_Kill_SameBucket_NoSecondStep() public {
        _activate(2_000);
        uint256 inTm = SUPPLY - (SUPPLY * 2_000) / 10_000;
        _obs(inTm, HOUR);
        uint256 cap = cc.currentCap();
        uint256 head = cc.head();
        _obs(inTm, 60); // same hour bucket
        assertEq(cc.head(), head, "no new ring slot");
        assertEq(cc.currentCap(), cap, "no cap step");
    }

    /// @notice Kills CC04 (control law reads the post-write
    ///         `lastUpdateTimestamp`, freezing `elapsed` at 0).
    function test_Kill_ControlLaw_UsesPreWriteTimestamp() public {
        _activate(2_000);
        assertGt(cc.currentCap(), 0, "activated controller ratchets");
    }
}
