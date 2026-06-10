// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CdpFixedRate} from "../../contracts/lib/CdpFixedRate.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneMath} from "../../contracts/lib/Math.sol";

/// @notice Fuzz mirror of the symbolic anchors in `halmos/CdpFixedRate.t.sol`.
///
/// @dev    Halmos uses `check_*` prefix; Foundry uses `test_*`. We carry
///         both surfaces so coverage remains complete whether or not
///         halmos is installed locally. The symbolic spec is the
///         canonical one — these tests act as a fast smoke run + fuzz
///         coverage when halmos isn't available.
///
///         Halmos can be wired in CI via:
///             pipx install halmos
///             halmos --match-contract CdpFixedRate
contract CdpFixedRateSymbolicTest is Test {
    CdpFixedRate.FixedRateCaps internal _caps;

    function setUp() public {
        _caps = CdpFixedRate.defaultFixedRateCaps();
        vm.warp(365 days);
    }

    function test_Fuzz_RecalculateClampMonotone(uint256 weighted) public view {
        weighted = bound(weighted, 0, type(uint128).max);
        uint8[3] memory durs = [uint8(1), uint8(3), uint8(6)];
        for (uint256 i = 0; i < 3; ++i) {
            (uint256 rate, ) = CdpFixedRate.recalculateFixedRate(_caps, durs[i], weighted, uint64(block.timestamp));
            assertLe(rate, MembraneConstants.MAX_INTEREST_RATE_BPS, "clamp");
        }
    }

    function test_Fuzz_ApplyDeltaInverse(uint256 amount) public {
        amount = bound(amount, 0, type(uint128).max);
        uint256 before_ = _caps.oneMonth.amount;
        CdpFixedRate.SegmentDeltas memory pos;
        pos.oneMonth = CdpFixedRate.SegmentDelta({amount: amount, isNegative: false});
        CdpFixedRate.applyDeltaToCaps(_caps, pos);
        CdpFixedRate.SegmentDeltas memory neg;
        neg.oneMonth = CdpFixedRate.SegmentDelta({amount: amount, isNegative: true});
        CdpFixedRate.applyDeltaToCaps(_caps, neg);
        assertEq(_caps.oneMonth.amount, before_);
    }

    function test_Fuzz_CapPredicateCorrectness(uint256 existing, uint256 delta, uint256 totalDebtAfter)
        public
    {
        existing = bound(existing, 0, 1e30);
        delta = bound(delta, 0, 1e30);
        totalDebtAfter = bound(totalDebtAfter, 1, 1e36);
        _caps.oneMonth.amount = existing;
        _caps.threeMonth.amount = 0;
        _caps.sixMonth.amount = 0;
        CdpFixedRate.SegmentDeltas memory incoming;
        incoming.oneMonth = CdpFixedRate.SegmentDelta({amount: delta, isNegative: false});
        CdpFixedRate.SegmentDeltas memory empty;
        bool got = CdpFixedRate.fixedRateAggregateCapHolds(_caps, incoming, empty, totalDebtAfter);
        uint256 ceiling = MembraneMath.mulRatio(_caps.totalCap, totalDebtAfter, MembraneConstants.DECIMAL_FRACTIONAL);
        bool expected = (existing + delta) <= ceiling;
        assertEq(got, expected);
    }

    function test_Fuzz_SegmentSplitSumsConserved(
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
        (CdpFixedRate.CreatedSegments memory c, ) = CdpFixedRate.createSegmentsFromSplit(
            _caps, vFrac, m1Frac, m3Frac, m6Frac, 0, false, totalDelta, 5e16, uint64(block.timestamp)
        );
        uint256 sumOut = c.variableAmount + c.oneMonthAmount + c.threeMonthAmount + c.sixMonthAmount;
        assertEq(sumOut, totalDelta);
    }

    function test_Fuzz_RolloverBitPacking(uint8 flags) public pure {
        bool r1 = CdpFixedRate.rolloverBit(flags, 1, false);
        bool r3 = CdpFixedRate.rolloverBit(flags, 3, false);
        bool r6 = CdpFixedRate.rolloverBit(flags, 6, false);
        bool p1 = CdpFixedRate.rolloverBit(flags, 1, true);
        bool p3 = CdpFixedRate.rolloverBit(flags, 3, true);
        bool p6 = CdpFixedRate.rolloverBit(flags, 6, true);
        uint8 recon = uint8(
            (r1 ? 1 : 0) | (r3 ? 2 : 0) | (r6 ? 4 : 0)
                | (p1 ? 8 : 0) | (p3 ? 16 : 0) | (p6 ? 32 : 0)
        );
        assertEq(recon, flags & 0x3F);
    }
}
