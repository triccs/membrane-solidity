// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CdpFixedRate} from "../contracts/lib/CdpFixedRate.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

/// @notice Symbolic / property checks anchoring the math-heavy ports.
///         These tests use `check_*` prefix so Halmos picks them up
///         (`halmos --match-contract CdpFixedRate`). They also run under
///         standard `forge test` as fuzz tests (the same harness as
///         `test/Stream3/CdpFixedRate.t.sol`).
///
/// @dev    To run under Halmos:
///             halmos --match-contract CdpFixedRate
///
///         To run as fuzz tests:
///             forge test --match-path 'halmos/CdpFixedRate.t.sol' \
///                 --fuzz-runs 1000
contract CdpFixedRateSymbolic is Test {
    CdpFixedRate.FixedRateCaps internal _caps;

    function setUp() public {
        _caps = CdpFixedRate.defaultFixedRateCaps();
        vm.warp(365 days);
    }

    // -----------------------------------------------------------------
    // check_recalculateFixedRate_clampMonotone
    // Property: for any (durationMonths ∈ {1,3,6}, weighted_rate),
    // output rate ≤ MAX_INTEREST_RATE_BPS and ≥ 0.
    // -----------------------------------------------------------------
    function check_recalculateFixedRate_clampMonotone(uint8 durationMonths, uint256 collateralWeightedRate, uint64 currentTime)
        public
        view
    {
        // Bound to the valid domain.
        vm.assume(durationMonths == 1 || durationMonths == 3 || durationMonths == 6);
        vm.assume(collateralWeightedRate <= type(uint128).max);
        vm.assume(currentTime <= type(uint64).max - (180 days));

        (uint256 rate, ) = CdpFixedRate.recalculateFixedRate(
            _caps, durationMonths, collateralWeightedRate, currentTime
        );
        assertLe(rate, MembraneConstants.MAX_INTEREST_RATE_BPS, "rate exceeds cap");
        // rate ≥ 0 is implicit (uint256).
    }

    // -----------------------------------------------------------------
    // check_applyDeltaToCaps_inverse
    // Property: apply(+delta) then apply(-delta) returns to original.
    // -----------------------------------------------------------------
    function check_applyDeltaToCaps_inverse(uint256 amount) public {
        amount = bound(amount, 0, type(uint128).max);
        uint256 beforeAmount = _caps.oneMonth.amount;

        CdpFixedRate.SegmentDeltas memory pos;
        pos.oneMonth = CdpFixedRate.SegmentDelta({amount: amount, isNegative: false});
        CdpFixedRate.applyDeltaToCaps(_caps, pos);

        CdpFixedRate.SegmentDeltas memory neg;
        neg.oneMonth = CdpFixedRate.SegmentDelta({amount: amount, isNegative: true});
        CdpFixedRate.applyDeltaToCaps(_caps, neg);

        assertEq(_caps.oneMonth.amount, beforeAmount, "inverse not identity");
    }

    // -----------------------------------------------------------------
    // check_capPredicate_correctness
    // Property: predicate returns true iff (existing + delta) ≤
    // totalCap × totalDebtAfter.
    // -----------------------------------------------------------------
    function check_capPredicate_correctness(
        uint256 existing,
        uint256 delta,
        uint256 totalDebtAfter
    ) public {
        // Domain bounds: keep arithmetic well within uint256.
        existing = bound(existing, 0, 1e30);
        delta = bound(delta, 0, 1e30);
        totalDebtAfter = bound(totalDebtAfter, 1, 1e36);

        // Set up a known existing bucket and a positive incoming delta.
        _caps.oneMonth.amount = existing;
        _caps.threeMonth.amount = 0;
        _caps.sixMonth.amount = 0;

        CdpFixedRate.SegmentDeltas memory incoming;
        incoming.oneMonth = CdpFixedRate.SegmentDelta({amount: delta, isNegative: false});

        CdpFixedRate.SegmentDeltas memory empty;
        bool got = CdpFixedRate.fixedRateAggregateCapHolds(_caps, incoming, empty, totalDebtAfter);

        uint256 ceiling = MembraneMath.mulRatio(_caps.totalCap, totalDebtAfter, MembraneConstants.DECIMAL_FRACTIONAL);
        bool expected = (existing + delta) <= ceiling;
        assertEq(got, expected, "predicate disagrees with ceiling check");
    }

    // -----------------------------------------------------------------
    // check_segmentSplit_sumsConserved
    // Property: for any valid split where fractions sum to 1e18, the
    // four output amounts sum to exactly totalDelta.
    // -----------------------------------------------------------------
    function check_segmentSplit_sumsConserved(
        uint256 totalDelta,
        uint256 vFrac,
        uint256 m1Frac,
        uint256 m3Frac
    ) public view {
        totalDelta = bound(totalDelta, 1, 1e30);
        vFrac = bound(vFrac, 0, 1e18);
        m1Frac = bound(m1Frac, 0, 1e18 - vFrac);
        m3Frac = bound(m3Frac, 0, 1e18 - vFrac - m1Frac);
        uint256 m6Frac = 1e18 - vFrac - m1Frac - m3Frac;

        (CdpFixedRate.CreatedSegments memory c,) =
            CdpFixedRate.createSegmentsFromSplit(
                _caps,
                vFrac, m1Frac, m3Frac, m6Frac,
                /*rolloverFlags=*/ 0,
                /*isPeg=*/ false,
                totalDelta,
                /*collateralWeightedRate=*/ 5e16,
                uint64(block.timestamp)
            );
        uint256 sumOut = c.variableAmount + c.oneMonthAmount + c.threeMonthAmount + c.sixMonthAmount;
        assertEq(sumOut, totalDelta, "split does not conserve total");
    }

    // -----------------------------------------------------------------
    // check_emptyFixedRate_isVariable
    // Property: empty sentinel has endTime == 0 (variable).
    // -----------------------------------------------------------------
    function check_emptyFixedRate_isVariable() public pure {
        CdpFixedRate.FixedRate memory v = CdpFixedRate.emptyFixedRate();
        assertEq(v.end.endTime, 0);
        assertEq(v.rate, 0);
    }

    // -----------------------------------------------------------------
    // check_rolloverBit_packing
    // Property: each (duration, isPeg) maps to a unique bit position
    // 0..5; the function recovers it correctly for any flag byte.
    // -----------------------------------------------------------------
    function check_rolloverBit_packing(uint8 flags) public pure {
        bool r1 = CdpFixedRate.rolloverBit(flags, 1, false);
        bool r3 = CdpFixedRate.rolloverBit(flags, 3, false);
        bool r6 = CdpFixedRate.rolloverBit(flags, 6, false);
        bool p1 = CdpFixedRate.rolloverBit(flags, 1, true);
        bool p3 = CdpFixedRate.rolloverBit(flags, 3, true);
        bool p6 = CdpFixedRate.rolloverBit(flags, 6, true);
        // Reconstruct the byte from the bits and confirm it matches the
        // low 6 bits of `flags`.
        uint8 recon = uint8(
            (r1 ? 1 : 0)
                | (r3 ? 2 : 0)
                | (r6 ? 4 : 0)
                | (p1 ? 8 : 0)
                | (p3 ? 16 : 0)
                | (p6 ? 32 : 0)
        );
        assertEq(recon, flags & 0x3F, "rolloverBit packing mismatch");
    }
}
