// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CdpFixedRate} from "../../contracts/lib/CdpFixedRate.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneMath} from "../../contracts/lib/Math.sol";

/// @notice Tiny harness that re-exports the library so external callers
///         can invoke `internal pure` helpers. Each method delegates 1:1.
contract CdpFixedRateHarness {
    CdpFixedRate.FixedRateCaps internal _caps;

    constructor() {
        _caps = CdpFixedRate.defaultFixedRateCaps();
    }

    function caps() external view returns (CdpFixedRate.FixedRateCaps memory) {
        return _caps;
    }

    function setBucketAmount(uint8 duration, uint256 amount) external {
        if (duration == 1) _caps.oneMonth.amount = amount;
        else if (duration == 3) _caps.threeMonth.amount = amount;
        else if (duration == 6) _caps.sixMonth.amount = amount;
    }

    function setTotalCap(uint256 v) external {
        _caps.totalCap = v;
    }

    function defaultCaps() external pure returns (CdpFixedRate.FixedRateCaps memory) {
        return CdpFixedRate.defaultFixedRateCaps();
    }

    function calculateFixedRateAccrual(uint256 amount, uint256 rate, uint256 elapsed)
        external
        pure
        returns (uint256)
    {
        return CdpFixedRate.calculateFixedRateAccrual(amount, rate, elapsed);
    }

    function recalculateFixedRate(
        uint8 durationMonths,
        uint256 collateralWeightedRate,
        uint64 currentTime
    ) external view returns (uint256 newRate, uint64 newEndTime) {
        return CdpFixedRate.recalculateFixedRate(_caps, durationMonths, collateralWeightedRate, currentTime);
    }

    function applyDeltaToCaps(CdpFixedRate.SegmentDeltas memory d) external {
        CdpFixedRate.applyDeltaToCaps(_caps, d);
    }

    function checkAndHandleFixedRateExpiration(
        CdpFixedRate.FixedRate memory fr,
        uint256 collateralWeightedRate,
        uint64 currentTime
    ) external view returns (CdpFixedRate.ExpirationOutcome memory) {
        return CdpFixedRate.checkAndHandleFixedRateExpiration(
            fr, _caps, collateralWeightedRate, currentTime
        );
    }

    function createSegmentsFromSplit(
        uint256 variableFrac,
        uint256 oneMFrac,
        uint256 threeMFrac,
        uint256 sixMFrac,
        uint8 rolloverFlags,
        bool isPeg,
        uint256 totalDelta,
        uint256 collateralWeightedRate,
        uint64 currentTime
    )
        external
        view
        returns (CdpFixedRate.CreatedSegments memory, CdpFixedRate.SegmentDeltas memory)
    {
        return CdpFixedRate.createSegmentsFromSplit(
            _caps,
            variableFrac, oneMFrac, threeMFrac, sixMFrac,
            rolloverFlags, isPeg, totalDelta,
            collateralWeightedRate, currentTime
        );
    }

    function fixedRateAggregateCapHolds(
        CdpFixedRate.SegmentDeltas memory r,
        CdpFixedRate.SegmentDeltas memory p,
        uint256 totalDebtAfter
    ) external view returns (bool) {
        return CdpFixedRate.fixedRateAggregateCapHolds(_caps, r, p, totalDebtAfter);
    }

    function rolloverBit(uint8 flags, uint8 durationMonths, bool isPeg) external pure returns (bool) {
        return CdpFixedRate.rolloverBit(flags, durationMonths, isPeg);
    }

    function combineDeltas(
        CdpFixedRate.SegmentDeltas memory a,
        CdpFixedRate.SegmentDeltas memory b
    ) external pure returns (CdpFixedRate.SegmentDeltas memory) {
        return CdpFixedRate.combineDeltas(a, b);
    }

    function totalFixedAmount() external view returns (uint256) {
        return CdpFixedRate.totalFixedAmount(_caps);
    }

    function emptyFixedRate() external pure returns (CdpFixedRate.FixedRate memory) {
        return CdpFixedRate.emptyFixedRate();
    }
}

contract CdpFixedRateTest is Test {
    CdpFixedRateHarness internal h;

    function setUp() public {
        h = new CdpFixedRateHarness();
        // Foundry defaults block.timestamp to 1; advance so post-expiry
        // tests can pick a `t - 1` end-time without underflow.
        vm.warp(365 days);
    }

    // -----------------------------------------------------------------
    // recalculateFixedRate — rates.rs:881-906
    // -----------------------------------------------------------------

    function test_Recalculate_OneMonth() public view {
        uint64 t = uint64(block.timestamp);
        (uint256 rate, uint64 end) = h.recalculateFixedRate(1, 5e16, t);
        // 1.1× × 5% = 5.5%
        assertEq(rate, 55e15, "1m multiplier");
        assertEq(end, t + 30 days, "1m endTime");
    }

    function test_Recalculate_ThreeMonth() public view {
        uint64 t = uint64(block.timestamp);
        (uint256 rate, uint64 end) = h.recalculateFixedRate(3, 5e16, t);
        // 1.3× × 5% = 6.5%
        assertEq(rate, 65e15, "3m multiplier");
        assertEq(end, t + 90 days, "3m endTime");
    }

    function test_Recalculate_SixMonth() public view {
        uint64 t = uint64(block.timestamp);
        (uint256 rate, uint64 end) = h.recalculateFixedRate(6, 5e16, t);
        // 1.7× × 5% = 8.5%
        assertEq(rate, 85e15, "6m multiplier");
        assertEq(end, t + 180 days, "6m endTime");
    }

    function test_Recalculate_ClampsAtMax() public view {
        // weighted rate near max ⇒ output clamps to MAX_INTEREST_RATE_BPS.
        (uint256 rate, ) = h.recalculateFixedRate(6, 9e17, uint64(block.timestamp));
        assertEq(rate, MembraneConstants.MAX_INTEREST_RATE_BPS, "clamp");
    }

    function test_Recalculate_InvalidDurationReverts() public {
        vm.expectRevert();
        h.recalculateFixedRate(2, 5e16, uint64(block.timestamp));
    }

    // -----------------------------------------------------------------
    // calculateFixedRateAccrual — rates.rs:856-879
    // -----------------------------------------------------------------

    function test_Accrual_Zero_Amount() public view {
        assertEq(h.calculateFixedRateAccrual(0, 5e16, 365 days), 0);
    }

    function test_Accrual_Zero_Rate() public view {
        assertEq(h.calculateFixedRateAccrual(1000e18, 0, 365 days), 0);
    }

    function test_Accrual_Zero_Elapsed() public view {
        assertEq(h.calculateFixedRateAccrual(1000e18, 5e16, 0), 0);
    }

    function test_Accrual_FullYear5Pct() public view {
        // 1000 × 5% × 1yr = 50.
        uint256 i = h.calculateFixedRateAccrual(1000e18, 5e16, 365 days);
        assertEq(i, 50e18);
    }

    function test_Accrual_PartialPeriod() public view {
        // 1000 × 5% × 0.5yr = 25.
        uint256 i = h.calculateFixedRateAccrual(1000e18, 5e16, 365 days / 2);
        // floor-rounded: 1000e18 * 5e16 * (365 days / 2) / (1e18 * 31_536_000).
        // 365 days / 2 = 15_768_000.
        // ⇒ 50e18 * 15_768_000 / 31_536_000 = 25e18.
        assertEq(i, 25e18);
    }

    // -----------------------------------------------------------------
    // checkAndHandleFixedRateExpiration — rates.rs:910-945
    // -----------------------------------------------------------------

    function _fixedAt(uint64 endTime, bool rollover, uint8 d) internal pure returns (CdpFixedRate.FixedRate memory) {
        return CdpFixedRate.FixedRate({
            rate: 55e15,
            end: CdpFixedRate.FixedRateEnd({endTime: endTime, rollover: rollover, durationMonths: d})
        });
    }

    function test_Expiration_VariableSegment_NoOp() public view {
        CdpFixedRate.FixedRate memory v = h.emptyFixedRate();
        CdpFixedRate.ExpirationOutcome memory o = h.checkAndHandleFixedRateExpiration(v, 5e16, uint64(block.timestamp));
        assertEq(o.wasFixed, false);
        assertEq(o.rolledOver, false);
        assertEq(o.convertedToVariable, false);
    }

    function test_Expiration_PreExpiry_NoOp() public view {
        uint64 t = uint64(block.timestamp);
        CdpFixedRate.FixedRate memory fr = _fixedAt(t + 1 days, true, 1);
        CdpFixedRate.ExpirationOutcome memory o =
            h.checkAndHandleFixedRateExpiration(fr, 5e16, t);
        assertEq(o.wasFixed, true);
        assertEq(o.rolledOver, false);
        assertEq(o.convertedToVariable, false);
        assertEq(o.newFixedRate.end.endTime, t + 1 days);
    }

    function test_Expiration_PostExpiry_Rollover_Recalculates() public view {
        uint64 t = uint64(block.timestamp);
        CdpFixedRate.FixedRate memory fr = _fixedAt(t - 1, true, 1);
        CdpFixedRate.ExpirationOutcome memory o =
            h.checkAndHandleFixedRateExpiration(fr, 5e16, t);
        assertEq(o.rolledOver, true, "rolledOver flag");
        assertEq(o.convertedToVariable, false);
        assertEq(o.durationBefore, 1);
        // New rate = 1.1 × 5% = 5.5%; new endTime = t + 30 days.
        assertEq(o.newFixedRate.rate, 55e15);
        assertEq(o.newFixedRate.end.endTime, t + 30 days);
        assertEq(o.newFixedRate.end.durationMonths, 1);
        assertEq(o.newFixedRate.end.rollover, true, "rollover preserved");
    }

    function test_Expiration_PostExpiry_NoRollover_FlipsToVariable() public view {
        uint64 t = uint64(block.timestamp);
        CdpFixedRate.FixedRate memory fr = _fixedAt(t - 1, false, 3);
        CdpFixedRate.ExpirationOutcome memory o =
            h.checkAndHandleFixedRateExpiration(fr, 5e16, t);
        assertEq(o.rolledOver, false);
        assertEq(o.convertedToVariable, true, "flip to variable");
        assertEq(o.durationBefore, 3);
        assertEq(o.newFixedRate.end.endTime, 0, "variable sentinel");
        assertEq(o.newFixedRate.rate, 0);
    }

    function test_Expiration_ExactlyAtExpiry_Triggers() public view {
        // Rust uses `>=` ⇒ exact-at-expiry triggers.
        uint64 t = uint64(block.timestamp);
        CdpFixedRate.FixedRate memory fr = _fixedAt(t, true, 1);
        CdpFixedRate.ExpirationOutcome memory o =
            h.checkAndHandleFixedRateExpiration(fr, 5e16, t);
        assertEq(o.rolledOver, true);
    }

    // -----------------------------------------------------------------
    // applyDeltaToCaps — debt_manager.rs:479-494
    // -----------------------------------------------------------------

    function _delta(uint256 a, bool neg) internal pure returns (CdpFixedRate.SegmentDelta memory) {
        return CdpFixedRate.SegmentDelta({amount: a, isNegative: neg});
    }

    function _onlyDelta(uint8 dur, uint256 a, bool neg)
        internal
        pure
        returns (CdpFixedRate.SegmentDeltas memory d)
    {
        if (dur == 1) d.oneMonth = _delta(a, neg);
        else if (dur == 3) d.threeMonth = _delta(a, neg);
        else d.sixMonth = _delta(a, neg);
    }

    function test_ApplyDelta_PositiveAdds() public {
        CdpFixedRate.SegmentDeltas memory d = _onlyDelta(1, 100, false);
        h.applyDeltaToCaps(d);
        CdpFixedRate.FixedRateCaps memory after_ = h.caps();
        assertEq(after_.oneMonth.amount, 100);
    }

    function test_ApplyDelta_NegativeSubtracts() public {
        h.applyDeltaToCaps(_onlyDelta(3, 500, false));
        h.applyDeltaToCaps(_onlyDelta(3, 200, true));
        CdpFixedRate.FixedRateCaps memory after_ = h.caps();
        assertEq(after_.threeMonth.amount, 300);
    }

    function test_ApplyDelta_NegativeUnderflowReverts() public {
        h.applyDeltaToCaps(_onlyDelta(6, 100, false));
        vm.expectRevert(CdpFixedRate.CapUnderflow.selector);
        h.applyDeltaToCaps(_onlyDelta(6, 101, true));
    }

    function test_ApplyDelta_TargetsCorrectBucket() public {
        h.applyDeltaToCaps(_onlyDelta(3, 250, false));
        CdpFixedRate.FixedRateCaps memory after_ = h.caps();
        assertEq(after_.oneMonth.amount, 0);
        assertEq(after_.threeMonth.amount, 250);
        assertEq(after_.sixMonth.amount, 0);
    }

    // -----------------------------------------------------------------
    // createSegmentsFromSplit — debt_manager.rs:255-395
    // -----------------------------------------------------------------

    function test_CreateSplit_AllVariable() public view {
        (CdpFixedRate.CreatedSegments memory c, CdpFixedRate.SegmentDeltas memory d) =
            h.createSegmentsFromSplit(1e18, 0, 0, 0, 0, false, 1000e18, 5e16, uint64(block.timestamp));
        assertEq(c.variableAmount, 1000e18);
        assertEq(c.oneMonthAmount, 0);
        assertEq(d.variable.amount, 1000e18);
        assertEq(d.variable.isNegative, false);
        assertEq(d.oneMonth.amount, 0);
    }

    function test_CreateSplit_AllSixMonth() public view {
        (CdpFixedRate.CreatedSegments memory c, CdpFixedRate.SegmentDeltas memory d) =
            h.createSegmentsFromSplit(0, 0, 0, 1e18, 0, false, 1000e18, 5e16, uint64(block.timestamp));
        assertEq(c.sixMonthAmount, 1000e18);
        assertEq(c.sixMonthRate, 85e15); // 1.7 × 5%
        assertEq(d.sixMonth.amount, 1000e18);
    }

    function test_CreateSplit_Mixed_5050_Variable_OneMonth() public view {
        (CdpFixedRate.CreatedSegments memory c, CdpFixedRate.SegmentDeltas memory d) =
            h.createSegmentsFromSplit(5e17, 5e17, 0, 0, 0, false, 1000e18, 5e16, uint64(block.timestamp));
        assertEq(c.variableAmount, 500e18);
        assertEq(c.oneMonthAmount, 500e18);
        assertEq(d.variable.amount, 500e18);
        assertEq(d.oneMonth.amount, 500e18);
    }

    function test_CreateSplit_PegBranchUsesPegRolloverBits() public view {
        // rolloverFlags: bit3 = peg 1m rollover = true.
        (CdpFixedRate.CreatedSegments memory c,) =
            h.createSegmentsFromSplit(0, 1e18, 0, 0, 1 << 3, /*isPeg=*/ true, 1000e18, 5e16, uint64(block.timestamp));
        assertEq(c.oneMonthRollover, true, "peg-bit propagates");
    }

    function test_CreateSplit_NonPegBranchUsesRegularBits() public view {
        // bit0 = regular 1m rollover = true. (peg bit clear)
        (CdpFixedRate.CreatedSegments memory c,) =
            h.createSegmentsFromSplit(0, 1e18, 0, 0, 1 << 0, /*isPeg=*/ false, 1000e18, 5e16, uint64(block.timestamp));
        assertEq(c.oneMonthRollover, true);
    }

    function test_CreateSplit_BadSumReverts() public {
        vm.expectRevert();
        h.createSegmentsFromSplit(4e17, 4e17, 0, 0, 0, false, 1000e18, 5e16, uint64(block.timestamp));
    }

    function test_CreateSplit_ZeroAmount_NoOp() public view {
        (CdpFixedRate.CreatedSegments memory c, CdpFixedRate.SegmentDeltas memory d) =
            h.createSegmentsFromSplit(1e18, 0, 0, 0, 0, false, 0, 5e16, uint64(block.timestamp));
        assertEq(c.variableAmount, 0);
        assertEq(d.variable.amount, 0);
    }

    function test_CreateSplit_FloorResidueAccumulatesIntoVariable() public view {
        // Use a totalDelta that doesn't divide evenly.
        (CdpFixedRate.CreatedSegments memory c,) =
            h.createSegmentsFromSplit(5e17, 5e17, 0, 0, 0, false, 7, 5e16, uint64(block.timestamp));
        // 5e17 * 7 / 1e18 = 3 (floor), 5e17 * 7 / 1e18 = 3 (floor). Sum=6 ≠ 7.
        // Residue 1 lands in variable.
        assertEq(c.variableAmount + c.oneMonthAmount, 7, "no drift");
        assertEq(c.variableAmount, 4); // 3 + 1 residue
        assertEq(c.oneMonthAmount, 3);
    }

    // -----------------------------------------------------------------
    // fixedRateAggregateCapHolds — Solidity divergence
    // -----------------------------------------------------------------

    function _posDelta(uint256 oneM, uint256 threeM, uint256 sixM)
        internal
        pure
        returns (CdpFixedRate.SegmentDeltas memory d)
    {
        d.oneMonth = _delta(oneM, false);
        d.threeMonth = _delta(threeM, false);
        d.sixMonth = _delta(sixM, false);
    }

    function _emptyDeltas() internal pure returns (CdpFixedRate.SegmentDeltas memory d) {}

    function test_Cap_AtBoundary_Allows() public {
        // Existing 0; incoming = 200 (regular) + 0 (peg). totalDebtAfter = 1000.
        // 200 / 1000 = 20% ⇒ exactly at cap ⇒ allow.
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(200, 0, 0), _emptyDeltas(), 1000);
        assertEq(ok, true);
    }

    function test_Cap_OneWeiOver_Reverts() public {
        // 200 + 1 against 1000 ⇒ > 20%.
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(201, 0, 0), _emptyDeltas(), 1000);
        assertEq(ok, false);
    }

    function test_Cap_AllThreeBucketsAccumulated() public {
        // 70 + 70 + 60 = 200 / 1000 = 20%.
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(70, 70, 60), _emptyDeltas(), 1000);
        assertEq(ok, true);
    }

    function test_Cap_RegularPlusPegPooled() public {
        // Regular 100 + peg 100 = 200 / 1000 = 20%.
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(100, 0, 0), _posDelta(100, 0, 0), 1000);
        assertEq(ok, true);

        // Regular 100 + peg 101 = 201 > 200 ⇒ fail.
        ok = h.fixedRateAggregateCapHolds(_posDelta(100, 0, 0), _posDelta(101, 0, 0), 1000);
        assertEq(ok, false);
    }

    function test_Cap_PreExistingPlusIncoming() public {
        // Pre-existing: 150 in 1m. Incoming: 50 in 3m. Total fixed = 200.
        // totalDebtAfter = 1000 ⇒ at cap exactly.
        h.setBucketAmount(1, 150);
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(0, 50, 0), _emptyDeltas(), 1000);
        assertEq(ok, true);
        ok = h.fixedRateAggregateCapHolds(_posDelta(0, 51, 0), _emptyDeltas(), 1000);
        assertEq(ok, false);
    }

    function test_Cap_DisabledWhenTotalCapZero() public {
        h.setTotalCap(0);
        // Any incoming fixed share is admitted.
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(1000, 0, 0), _emptyDeltas(), 1000);
        assertEq(ok, true);
    }

    function test_Cap_ZeroTotalDebt_OnlyTrueWhenNoIncoming() public view {
        // With totalDebtAfter == 0 and no incoming, predicate holds vacuously.
        bool ok = h.fixedRateAggregateCapHolds(_emptyDeltas(), _emptyDeltas(), 0);
        assertEq(ok, true);
    }

    function test_Cap_ZeroTotalDebt_NonzeroEqualSums_Rejects() public {
        // Adversarial: totalDebtAfter == 0, but both regular and peg legs
        // carry an equal nonzero sum. The predicate must reject — the gate
        // is `both legs are zero`, NOT `the two legs are equal`. Kills the
        // AOR `+ → -` mutant on line 401 of CdpFixedRate.sol (the lone
        // survivor of the 2026-06-09 AOR campaign): under that mutant the
        // expression collapses to `(regular - peg) == 0`, which would
        // accept any equal-nonzero pair.
        bool ok = h.fixedRateAggregateCapHolds(
            _posDelta(100, 0, 0),
            _posDelta(100, 0, 0),
            0
        );
        assertEq(ok, false);

        // Same property across the three duration buckets.
        ok = h.fixedRateAggregateCapHolds(
            _posDelta(0, 50, 0),
            _posDelta(0, 50, 0),
            0
        );
        assertEq(ok, false);

        ok = h.fixedRateAggregateCapHolds(
            _posDelta(0, 0, 7),
            _posDelta(0, 0, 7),
            0
        );
        assertEq(ok, false);
    }

    function test_Cap_ZeroTotalDebt_OnlyRegularLeg_Rejects() public {
        // Coverage: regular > 0, peg == 0. Original returns false (sum != 0);
        // the AOR mutant also returns false here, so this test does not
        // discriminate alone — it is included to pin the predicate's
        // symmetry under asymmetric input.
        bool ok = h.fixedRateAggregateCapHolds(
            _posDelta(1, 0, 0),
            _emptyDeltas(),
            0
        );
        assertEq(ok, false);
    }

    // -----------------------------------------------------------------
    // rolloverBit — packed flags
    // -----------------------------------------------------------------

    function test_RolloverBit_All() public view {
        uint8 f = uint8(0x3F); // bits 0..5 set
        assertTrue(h.rolloverBit(f, 1, false));
        assertTrue(h.rolloverBit(f, 3, false));
        assertTrue(h.rolloverBit(f, 6, false));
        assertTrue(h.rolloverBit(f, 1, true));
        assertTrue(h.rolloverBit(f, 3, true));
        assertTrue(h.rolloverBit(f, 6, true));
    }

    function test_RolloverBit_None() public view {
        uint8 f = 0;
        assertFalse(h.rolloverBit(f, 1, false));
        assertFalse(h.rolloverBit(f, 1, true));
    }

    function test_RolloverBit_InvalidDurationReverts() public {
        vm.expectRevert();
        h.rolloverBit(0xFF, 2, false);
    }

    // -----------------------------------------------------------------
    // combineDeltas — used by property tests
    // -----------------------------------------------------------------

    function test_CombineDeltas_SameSign() public view {
        CdpFixedRate.SegmentDeltas memory a = _posDelta(10, 20, 30);
        CdpFixedRate.SegmentDeltas memory b = _posDelta(1, 2, 3);
        CdpFixedRate.SegmentDeltas memory c = h.combineDeltas(a, b);
        assertEq(c.oneMonth.amount, 11);
        assertEq(c.threeMonth.amount, 22);
        assertEq(c.sixMonth.amount, 33);
        assertEq(c.oneMonth.isNegative, false);
    }

    function test_CombineDeltas_OppositeSigns() public view {
        CdpFixedRate.SegmentDeltas memory a = _posDelta(10, 0, 0);
        CdpFixedRate.SegmentDeltas memory b;
        b.oneMonth = _delta(3, true);
        CdpFixedRate.SegmentDeltas memory c = h.combineDeltas(a, b);
        assertEq(c.oneMonth.amount, 7);
        assertEq(c.oneMonth.isNegative, false);
    }

    function test_CombineDeltas_OppositeSigns_NetNegative() public view {
        CdpFixedRate.SegmentDeltas memory a;
        a.threeMonth = _delta(1, false);
        CdpFixedRate.SegmentDeltas memory b;
        b.threeMonth = _delta(5, true);
        CdpFixedRate.SegmentDeltas memory c = h.combineDeltas(a, b);
        assertEq(c.threeMonth.amount, 4);
        assertEq(c.threeMonth.isNegative, true);
    }

    // -----------------------------------------------------------------
    // defaults
    // -----------------------------------------------------------------

    function test_Defaults_TotalCap20Pct() public view {
        CdpFixedRate.FixedRateCaps memory d = h.defaultCaps();
        assertEq(d.totalCap, 20e16);
        assertEq(d.oneMonth.multiplier, 1.1e18);
        assertEq(d.threeMonth.multiplier, 1.3e18);
        assertEq(d.sixMonth.multiplier, 1.7e18);
        assertEq(d.oneMonth.amount, 0);
    }

    function test_EmptyFixedRate_IsVariableSentinel() public view {
        CdpFixedRate.FixedRate memory v = h.emptyFixedRate();
        assertEq(v.end.endTime, 0);
        assertEq(v.rate, 0);
        assertEq(v.end.durationMonths, 0);
    }

    function test_TotalFixedAmount_SumsBuckets() public {
        h.setBucketAmount(1, 100);
        h.setBucketAmount(3, 200);
        h.setBucketAmount(6, 300);
        assertEq(h.totalFixedAmount(), 600);
    }

    // -----------------------------------------------------------------
    // Branch padding — explicit coverage for the small no-op / edge
    // cases. Without these the branch counter on CdpFixedRate stays
    // below 100% (see coverage caveat in 01-credit-core.md §7.8).
    // -----------------------------------------------------------------

    function test_ApplyDelta_ZeroAmount_NoOp() public {
        CdpFixedRate.SegmentDeltas memory d;
        h.applyDeltaToCaps(d);
        CdpFixedRate.FixedRateCaps memory c = h.caps();
        assertEq(c.oneMonth.amount, 0);
        assertEq(c.threeMonth.amount, 0);
        assertEq(c.sixMonth.amount, 0);
    }

    function test_Cap_ZeroDebtWithNonZeroIncoming_Rejects() public view {
        // totalDebtAfter == 0 but incoming positive ⇒ predicate must
        // return false (the only safe answer).
        bool ok = h.fixedRateAggregateCapHolds(_posDelta(1, 0, 0), _emptyDeltas(), 0);
        assertEq(ok, false);
    }

    function test_Accrual_LongElapsed_DoesNotOverflow() public view {
        // 10-year elapsed at base rate — sanity check (no overflow).
        uint256 i = h.calculateFixedRateAccrual(1_000e18, 5e16, 365 days * 10);
        assertEq(i, 500e18, "10y at 5% on 1000 = 500");
    }

    function test_ApplyDelta_BalancedDeltasAcrossBuckets() public {
        CdpFixedRate.SegmentDeltas memory d;
        d.oneMonth = _delta(10, false);
        d.threeMonth = _delta(20, false);
        d.sixMonth = _delta(30, false);
        h.applyDeltaToCaps(d);
        CdpFixedRate.FixedRateCaps memory c = h.caps();
        assertEq(c.oneMonth.amount, 10);
        assertEq(c.threeMonth.amount, 20);
        assertEq(c.sixMonth.amount, 30);
    }

    function test_RolloverBit_PegOffsetIsolated() public view {
        // bit 3 only ⇒ peg 1m true, all others false (including regular 1m).
        uint8 f = 1 << 3;
        assertFalse(h.rolloverBit(f, 1, false), "regular 1m unaffected by peg bit");
        assertTrue(h.rolloverBit(f, 1, true), "peg 1m set");
    }
}
