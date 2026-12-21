// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidityStressController} from "../contracts/LiquidityStressController.sol";

contract LscMockTransmuter {
    uint256 public tvl = 100e18;
    uint256 public paired = 50e18;

    function setUtil(uint256 utilWad) external {
        paired = tvl - (tvl * utilWad) / 1e18;
    }

    function vaultInfoForAcquisition() external view returns (uint256, uint256) {
        return (tvl, paired);
    }
}

contract LscMockEngine {
    uint64 public lastShortfallAt;

    function shortfallAt(uint256 ts) external {
        lastShortfallAt = uint64(ts);
    }
}

contract LscMockAcquisition {
    uint64 public capReachedAt;
    function setCapAt(uint256 ts) external {
        capReachedAt = uint64(ts);
    }
}

contract LscRevertingAcquisition {
    function capReachedAt() external pure returns (uint64) {
        revert("down");
    }
}

/// @notice LiquidityStressController (R16): shared gate (util AND shortfall,
///         either arriving second), points-first lead = min(2d, acquisition
///         bucket full), P-growth with cap, hold-until-released, decay, and an
///         EXACT cumulative ∫ s dt index. Time is a local (via-IR caches
///         block.timestamp reads across vm.warp).
contract LiquidityStressControllerTest is Test {
    LscMockTransmuter tr;
    LscMockEngine eng;
    LiquidityStressController c;
    uint256 t;

    uint256 constant DAY = 1 days;

    function setUp() public {
        t = 1_000_000;
        vm.warp(t);
        tr = new LscMockTransmuter();
        eng = new LscMockEngine();
        c = new LiquidityStressController(address(tr), address(eng));
    }

    function _at(uint256 dt) internal {
        t += dt;
        vm.warp(t);
    }

    function _shortfallNow() internal {
        eng.shortfallAt(t);
    }

    // ---- gate ------------------------------------------------------

    function test_gate_needsUtilAndShortfall() public {
        tr.setUtil(1e18);
        assertFalse(c.stressed(), "util alone must not open the gate (recallable book)");
        tr.setUtil(0.5e18);
        _shortfallNow();
        assertFalse(c.stressed(), "shortfall alone must not open the gate");
        tr.setUtil(0.95e18);
        assertTrue(c.stressed());
        _at(3 days + 1);
        assertFalse(c.stressed(), "stale shortfall closes the gate");
    }

    /// Q (R16): what opens the gate when util is the condition that arrives
    /// SECOND? The first checkpoint that observes both (every Cdp accrual
    /// checkpoints). The lead is measured from that observation.
    function test_gate_utilArrivesSecond_opensAtFirstObservation() public {
        _shortfallNow(); // redemption shortfall first, util still low
        c.checkpoint();
        assertEq(c.gateOpenedAt(), 0);
        _at(1 days);
        tr.setUtil(0.95e18); // util crosses later
        c.checkpoint();
        assertEq(c.gateOpenedAt(), t, "gate opens when both are first observed");
    }

    // ---- ordering: points before rates ------------------------------

    function test_pointsLead_maxTwoDays_thenGrows() public {
        tr.setUtil(1e18); // excess 0.10 ⇒ +0.10/day
        _shortfallNow();
        c.checkpoint();
        uint256 opened = t;
        _at(2 days);
        _shortfallNow();
        c.checkpoint();
        assertEq(c.surchargeWad(), 0, "frozen through the 2-day lead");
        assertEq(c.cumulativeWadSeconds(), 0);
        _at(1 days);
        _shortfallNow();
        c.checkpoint();
        assertEq(c.surchargeWad(), 0.1e18, "one day of growth after the lead");
        assertEq(c.cumulativeWadSeconds(), 0.1e18 * DAY / 2, "triangle integral");
        assertEq(c.gateOpenedAt(), opened);
    }

    function test_pointsLead_endsWhenAcquisitionCapReached() public {
        LscMockAcquisition acq = new LscMockAcquisition();
        c.setAcquisition(address(acq));
        tr.setUtil(1e18);
        _shortfallNow();
        c.checkpoint();
        acq.setCapAt(t + 6 hours); // bucket fills 6h in
        _at(1 days);
        c.checkpoint();
        assertEq(c.surchargeWad(), 0.1e18 * 18 hours / DAY, "growth from cap time, not 2d");
    }

    function test_pointsLead_capBeforeGateIgnored_andRevertingAcqFallsBack() public {
        LscRevertingAcquisition acq = new LscRevertingAcquisition();
        c.setAcquisition(address(acq));
        tr.setUtil(1e18);
        _shortfallNow();
        c.checkpoint();
        assertEq(c.leadEndsAt(uint64(t)), t + 2 days, "reverting acquisition => 2d max");
    }

    function test_pointsLead_staleCapFromEarlierStretchIgnored() public {
        LscMockAcquisition acq = new LscMockAcquisition();
        c.setAcquisition(address(acq));
        acq.setCapAt(t); // earlier stretch
        _at(1 days);
        assertEq(c.leadEndsAt(uint64(t)), t + 2 days);
    }

    // ---- growth cap -------------------------------------------------

    /// Owner ruling 2026-12-18 (board Q227): the surcharge is capped at 30 points a year.
    /// Direction an attacker or a fault profits from: UP (borrowers overcharged past the cap).
    function test_cap_isThirtyPoints() public view {
        assertEq(c.S_MAX_WAD(), 0.30e18);
    }

    function test_growth_capsAtSMax_withExactKinkIntegral() public {
        tr.setUtil(1e18); // 0.10/day ⇒ 3 days to S_MAX (30 points)
        _shortfallNow();
        c.checkpoint();
        _at(2 days);
        _shortfallNow();
        c.checkpoint();
        _at(1 days); // keep the shortfall fresh across the 12-day stretch
        for (uint256 i; i < 11; ++i) {
            _shortfallNow();
            c.checkpoint();
            _at(1 days);
        }
        _shortfallNow();
        c.checkpoint();
        assertEq(c.surchargeWad(), c.S_MAX_WAD());
        // 12 days of growth after the 2-day lead: a 3-day ramp to the cap, then 9 flat days.
        uint256 expected = 0.3e18 * 3 * DAY / 2 + 0.3e18 * 9 * DAY;
        assertApproxEqAbs(c.cumulativeWadSeconds(), expected, 1e6);
    }

    /// One checkpoint gap that straddles the cap: the integral must take the
    /// trapezoid up to S_MAX plus the flat remainder (sparse touches still
    /// charge exactly what continuous touches would).
    function test_growth_singleGapAcrossCap_matchesDense() public {
        tr.setUtil(1e18);
        _shortfallNow();
        c.checkpoint();
        _at(2 days);
        _shortfallNow();
        c.checkpoint();
        _at(12 days);
        _shortfallNow();
        c.checkpoint();
        assertEq(c.surchargeWad(), c.S_MAX_WAD());
        assertEq(c.cumulativeWadSeconds(), 0.3e18 * 3 * DAY / 2 + 0.3e18 * 9 * DAY);
    }

    // ---- hold / release / decay ------------------------------------

    function _stressOneDayPastLead() internal {
        tr.setUtil(1e18);
        _shortfallNow();
        c.checkpoint();
        _at(3 days);
        _shortfallNow();
        c.checkpoint(); // s = 0.1
    }

    function test_hold_whenClosedButNotReleased() public {
        _stressOneDayPastLead();
        uint256 s0 = c.surchargeWad();
        uint256 cum0 = c.cumulativeWadSeconds();
        tr.setUtil(0.87e18); // below gate, above release
        _at(5 days);
        c.checkpoint();
        assertEq(c.surchargeWad(), s0, "held");
        assertEq(c.cumulativeWadSeconds(), cum0 + s0 * 5 days);
    }

    function test_noDecayUntilUtilBelowRelease() public {
        _stressOneDayPastLead();
        uint256 s0 = c.surchargeWad();
        tr.setUtil(0.88e18);
        _at(10 days); // shortfall stale, util still above release
        c.checkpoint();
        assertEq(c.surchargeWad(), s0);
    }

    function test_decay_startsAtShortfallExpiry_linearToZero() public {
        _stressOneDayPastLead();
        uint256 s0 = c.surchargeWad();
        uint256 cum0 = c.cumulativeWadSeconds();
        uint256 sfAt = t;
        tr.setUtil(0.5e18);
        _at(3 days + 5 days + 1 days); // window expiry + 5d to zero + 1d idle
        c.checkpoint();
        assertEq(c.surchargeWad(), 0);
        assertEq(c.gateOpenedAt(), 0, "released stretch resets the lead");
        uint256 holdUntil = sfAt + 3 days;
        uint256 expected = cum0 + s0 * (holdUntil - sfAt) + s0 * 5 days / 2;
        assertApproxEqAbs(c.cumulativeWadSeconds(), expected, 1e6);
    }

    // ---- index -----------------------------------------------------

    function test_cumulativeNow_matchesCheckpoint() public {
        _stressOneDayPastLead();
        _at(1 days);
        _shortfallNow();
        uint256 view_ = c.cumulativeNow();
        assertEq(c.checkpoint(), view_);
        assertEq(c.currentSurcharge(), c.surchargeWad());
    }

    function testFuzz_cumulativeMonotone(uint32 dt1, uint32 dt2, uint64 u) public {
        uint256 util = bound(u, 0, 1e18);
        tr.setUtil(util);
        _shortfallNow();
        uint256 a = c.checkpoint();
        _at(bound(dt1, 0, 30 days));
        uint256 b = c.checkpoint();
        tr.setUtil(0);
        _at(bound(dt2, 0, 30 days));
        uint256 d = c.checkpoint();
        assertLe(a, b);
        assertLe(b, d);
        assertLe(c.surchargeWad(), c.S_MAX_WAD());
    }

    // ---- auth ------------------------------------------------------

    function test_setAcquisition_deployerOnly_setOnce() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(LiquidityStressController.NotDeployer.selector);
        c.setAcquisition(address(1));
        vm.expectRevert(LiquidityStressController.ZeroAddress.selector);
        c.setAcquisition(address(0));
        c.setAcquisition(address(1));
        vm.expectRevert(LiquidityStressController.AlreadySet.selector);
        c.setAcquisition(address(2));
    }
}
