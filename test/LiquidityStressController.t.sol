// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidityStressController} from "../contracts/LiquidityStressController.sol";

contract LscMockBase {
    uint256 public avoidanceRate = 0.03e18;

    function set(uint256 r) external {
        avoidanceRate = r;
    }
}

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

    function shortfall() external {
        lastShortfallAt = uint64(block.timestamp);
    }
}

/// @notice LiquidityStressController: shared gate (util AND shortfall),
///         points-first lead, P-growth, cap, hold-until-released, decay.
///         Time is tracked in a local (via-IR caches block.timestamp reads).
contract LiquidityStressControllerTest is Test {
    LscMockBase base;
    LscMockTransmuter tr;
    LscMockEngine eng;
    LiquidityStressController c;
    uint256 t;

    uint256 constant DAY = 1 days;

    function setUp() public {
        t = 1_000_000;
        vm.warp(t);
        base = new LscMockBase();
        tr = new LscMockTransmuter();
        eng = new LscMockEngine();
        c = new LiquidityStressController(address(base), address(tr), address(eng));
    }

    function _at(uint256 dt) internal {
        t += dt;
        vm.warp(t);
    }

    // ---- gate ------------------------------------------------------

    function test_gate_needsUtilAndShortfall() public {
        tr.setUtil(1e18);
        assertFalse(c.stressed(), "util alone must not open the gate (recallable book)");
        tr.setUtil(0.5e18);
        eng.shortfall();
        assertFalse(c.stressed(), "shortfall alone must not open the gate");
        tr.setUtil(0.95e18);
        assertTrue(c.stressed());
        _at(3 days + 1);
        assertFalse(c.stressed(), "stale shortfall closes the gate");
    }

    // ---- ordering: points before rates (R15) -------------------------

    function test_pointsLead_surchargeFrozenThenGrows() public {
        tr.setUtil(1e18); // excess 0.10
        eng.shortfall();
        c.poke(); // gate opens now
        _at(1 days);
        eng.shortfall();
        assertEq(c.currentSurcharge(), 0, "inside the points-first lead: no rate move");
        c.poke();
        _at(1 days); // lead (2d) just ends
        eng.shortfall();
        assertEq(c.currentSurcharge(), 0);
        c.poke();
        _at(1 days); // one day past the lead
        // K_P=1/day × excess 0.10 × 1 day = 0.10 (10%/yr)
        assertApproxEqAbs(c.currentSurcharge(), 0.10e18, 1);
        assertApproxEqAbs(c.avoidanceRate(), 0.03e18 + 0.10e18, 1, "Cdp destination = base + surcharge");
    }

    function test_surcharge_scalesWithSeverity_andCaps() public {
        tr.setUtil(0.92e18); // excess 0.02
        eng.shortfall();
        c.poke();
        _at(2 days + 10 days);
        eng.shortfall();
        assertApproxEqAbs(c.currentSurcharge(), 0.20e18, 1); // 0.02 × 10 days
        tr.setUtil(1e18);
        c.poke();
        _at(100 days);
        eng.shortfall();
        assertEq(c.currentSurcharge(), c.OWNER_TBD_S_MAX_WAD(), "capped");
    }

    // ---- release / hold / decay -------------------------------------

    function test_holdsUntilReleased_thenDecays() public {
        tr.setUtil(1e18);
        eng.shortfall();
        c.poke();
        _at(4 days); // 2 days of growth past the lead ⇒ 0.20
        eng.shortfall();
        c.poke();
        uint256 s0 = c.surchargeWad();
        assertApproxEqAbs(s0, 0.20e18, 1);

        // Util dips below the gate but the shortfall is still recent: hold.
        tr.setUtil(0.88e18);
        _at(1 days);
        assertEq(c.currentSurcharge(), s0, "closed-but-not-released holds");
        c.poke();

        // Released: no shortfall for the window AND util < 85%. The last
        // shortfall (day 4) ages out at day 7; this checkpoint is day 8, so
        // exactly one day of decay is due — NOT the 3 days since the last
        // poke (the state was held until expiry).
        tr.setUtil(0.5e18);
        _at(3 days);
        c.poke();
        uint256 s1 = s0 - s0 / 5; // 20%/day × 1 day
        assertApproxEqAbs(c.surchargeWad(), s1, 1, "decay only from shortfall expiry");
        _at(1 days);
        assertApproxEqAbs(c.currentSurcharge(), s1 - s1 / 5, 1);
        assertEq(c.gateOpenedAt(), 0, "released stretch resets the lead");
    }

    /// @dev Release needs BOTH conditions (F-3). Shortfall aged out but util
    ///      still between U_RELEASE (85%) and the gate (90%): hold, no decay.
    function test_noDecayUntilUtilBelowRelease() public {
        tr.setUtil(1e18);
        eng.shortfall();
        c.poke();
        _at(4 days);
        eng.shortfall();
        c.poke();
        uint256 s0 = c.surchargeWad();
        tr.setUtil(0.88e18);
        _at(10 days); // shortfall long expired, util still 88%
        c.poke();
        assertEq(c.surchargeWad(), s0, "util >= release level: hold");
    }

    /// @dev Two-sided (N10): borrowers want the surcharge LOW (a missed
    ///      escalation strands lenders, the Kelp failure); a spurious rise
    ///      without proof of failed recall overcharges borrowers. Assert it
    ///      never rises without a recent shortfall, and never exceeds S_MAX.
    function testFuzz_noRiseWithoutShortfall(uint64 utilBp, uint32 dt) public {
        uint256 u = bound(utilBp, 0, 10_000) * 1e14;
        tr.setUtil(u);
        c.poke();
        _at(bound(dt, 1, 365 days));
        assertEq(c.currentSurcharge(), 0, "no shortfall => no surcharge, at any util");
        eng.shortfall();
        _at(bound(dt, 1, 365 days));
        assertLe(c.currentSurcharge(), c.OWNER_TBD_S_MAX_WAD());
    }
}
