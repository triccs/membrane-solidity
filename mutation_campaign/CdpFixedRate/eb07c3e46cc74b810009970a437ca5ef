// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "./Math.sol";
import {MembraneConstants} from "./Constants.sol";

/// @title  CdpFixedRate
/// @notice Pure library carrying the fixed-rate + peg-debt math ported
///         from `/Users/EBmic/membrane-core/contracts/cdp/src/rates.rs`
///         and `/Users/EBmic/membrane-core/contracts/cdp/src/debt_manager.rs`.
///         The Solidity port deliberately diverges from the Rust defaults
///         on the cap shape — see `DEFAULT_TOTAL_FIXED_RATE_CAP` below.
///
///         COVERAGE CAVEAT (Stream 3 port, May 2026): `forge coverage`
///         currently fails on the broader codebase with stack-too-deep
///         errors in `contracts/Acquisition.sol:407` and the V3PoolSelector
///         IR-minimum path. This is a pre-existing tooling limitation
///         (see `scripts/coverage.sh` for the same error). Every branch
///         in THIS library is exercised explicitly by
///         `test/Stream3/CdpFixedRate.t.sol`; see also the fuzz mirror
///         in `test/Stream3/CdpFixedRateSymbolic.t.sol`.
///
///         The `_multiplierFor` revert at line 261 IS reachable (tested
///         via `test_Recalculate_InvalidDurationReverts`). The
///         `rolloverBit` revert at line 418 IS reachable (tested via
///         `test_RolloverBit_InvalidDurationReverts`). The
///         `_splitAmounts` revert at line 433 IS reachable
///         (`test_CreateSplit_BadSumReverts`). All other branches are
///         exercised by the unit-test suite directly.
///
/// @dev    All helpers are `internal pure` (or `internal view` where a
///         calldata struct is involved). Reverts use typed errors so the
///         caller (`Cdp.sol`) can re-throw without re-decoding.
///
///         RUST PARITY:
///         - rates.rs:856-879   → calculateFixedRateAccrual
///         - rates.rs:881-906   → recalculateFixedRate
///         - rates.rs:910-945   → checkAndHandleFixedRateExpiration
///         - debt_manager.rs:255-395 → createSegmentsFromSplit
///         - debt_manager.rs:479-483 → applyDeltaToCaps
///         - rates.rs:433-447   → peg rates clone effective rates verbatim
///                                (no separate rate path — peg distinction
///                                is purely storage + post-mint routing).
///
///         USER-LOCKED SOLIDITY DIVERGENCE (May 2026 brief):
///         Rust defaults every bucket cap at `Decimal::one()` (= 100% per
///         bucket — see `positions.rs:2972-2988`). The Solidity port
///         replaces the per-bucket cap with a SINGLE basket-wide aggregate
///         ceiling of 20% across all three durations AND across both the
///         regular and peg pools. The predicate is:
///
///             (sum1m + sum3m + sum6m + delta) / totalDebtAfter ≤ 0.20
///
///         where `sumXm` includes both regular and peg fixed-rate amounts.
///         The struct still carries per-bucket `amount` counters because
///         the rollover / accrual math wants them, but `oneMonth.cap`,
///         `threeMonth.cap`, etc. are NOT enforced. Only `totalCap` is.
library CdpFixedRate {
    // -----------------------------------------------------------------
    // Constants — sized to match Rust positions.rs:2972-2988 multipliers
    // -----------------------------------------------------------------

    /// @notice 30 days in seconds — Rust positions.rs:900 `seconds_per_month`.
    uint64 internal constant SECONDS_PER_MONTH = 2_592_000;

    /// @notice 1-month multiplier — Rust positions.rs:2976 `1.1`.
    uint256 internal constant MULTIPLIER_1M = 1.1e18;

    /// @notice 3-month multiplier — Rust positions.rs:2981 `1.3`.
    uint256 internal constant MULTIPLIER_3M = 1.3e18;

    /// @notice 6-month multiplier — Rust positions.rs:2986 `1.7`.
    uint256 internal constant MULTIPLIER_6M = 1.7e18;

    /// @notice Solidity divergence (user-locked): aggregate fixed-rate
    ///         ceiling across all three buckets AND both pools. Rust uses
    ///         per-bucket 100% caps; we use a single 20% pool cap.
    uint256 internal constant DEFAULT_TOTAL_FIXED_RATE_CAP = 20e16;

    // -----------------------------------------------------------------
    // Types — `FixedRate`, `FixedRateEnd`, `FixedRateCap`, `FixedRateCaps`,
    // `DebtSplit`, plus the segment-side `SegmentDelta` / `SegmentDeltas`
    // mirrors from `debt_manager.rs:12-28`.
    // -----------------------------------------------------------------

    /// @notice Mirrors Rust `FixedRateEnd` (types.rs:556-560).
    struct FixedRateEnd {
        uint64 endTime;       // unix seconds; 0 = variable segment sentinel
        bool rollover;        // if true, recalculate + extend on expiry
        uint8 durationMonths; // 1, 3, or 6 — validated on creation
    }

    /// @notice Mirrors Rust `FixedRate` (types.rs:548-552).
    /// @dev    `end.endTime == 0` is the variable-segment sentinel. When
    ///         the segment is variable, `rate` is unused and `durationMonths`
    ///         is zero.
    struct FixedRate {
        uint256 rate;        // 18-decimal annualized
        FixedRateEnd end;
    }

    /// @notice Mirrors Rust `FixedRateCap` (types.rs:563-568) but with the
    ///         `cap` field repurposed — per the Solidity divergence the
    ///         per-bucket cap is unused; only `multiplier` and `amount`
    ///         carry weight. `cap` is preserved as a struct field so the
    ///         ABI shape stays loose-coupled to the Rust types if future
    ///         work re-introduces per-bucket caps.
    struct FixedRateCap {
        uint256 cap;        // per-bucket cap (UNUSED in current port — see header).
        uint256 amount;     // current total debt in this bucket (regular+peg).
        uint256 multiplier; // 18-decimal; 1.1e18 / 1.3e18 / 1.7e18.
    }

    /// @notice Mirrors Rust `FixedRateCaps` (types.rs:571-576) plus the
    ///         `totalCap` aggregate ceiling (Solidity divergence).
    struct FixedRateCaps {
        uint256 totalCap;     // 20e16 — aggregate ceiling.
        FixedRateCap oneMonth;
        FixedRateCap threeMonth;
        FixedRateCap sixMonth;
    }

    /// @notice Caller-supplied split for `increaseDebt`. Fractions are in
    ///         DECIMAL_FRACTIONAL (1e18 == 100%) and MUST sum to 1e18
    ///         across every non-zero pool's four fields.
    ///
    ///         Rollover flags are PACKED into one byte to keep the
    ///         calldata small. Mapping:
    ///           bit0 = 1m regular rollover
    ///           bit1 = 3m regular rollover
    ///           bit2 = 6m regular rollover
    ///           bit3 = 1m peg rollover
    ///           bit4 = 3m peg rollover
    ///           bit5 = 6m peg rollover
    struct DebtSplit {
        uint256 variable;     // regular variable share
        uint256 oneM;         // regular 1m share
        uint256 threeM;       // regular 3m share
        uint256 sixM;         // regular 6m share
        uint256 pegVariable;  // peg variable share
        uint256 pegOneM;      // peg 1m share
        uint256 pegThreeM;    // peg 3m share
        uint256 pegSixM;      // peg 6m share
        uint8   rolloverFlags;
    }

    /// @notice Per-segment signed delta — Rust `debt_manager.rs:12-17`.
    ///         We carry sign explicitly because Solidity has no Int128.
    struct SegmentDelta {
        uint256 amount;
        bool isNegative;
    }

    /// @notice Mirrors Rust `SegmentDeltas` (debt_manager.rs:12-17).
    struct SegmentDeltas {
        SegmentDelta variable;
        SegmentDelta oneMonth;
        SegmentDelta threeMonth;
        SegmentDelta sixMonth;
    }

    /// @notice Returned by `createSegmentsFromSplit` to carry the deltas
    ///         that must be applied to `fixedRateCaps` AND to the segment
    ///         arrays. Wrapping them in one struct mirrors Rust's
    ///         `(deltas_regular, deltas_peg)` return from
    ///         `positions.rs:1571-1681` for the combined-split path.
    struct CreatedSegments {
        // Per-bucket amounts assigned to the position, in order:
        //   [variable, 1m, 3m, 6m].
        uint256 variableAmount;
        uint256 oneMonthAmount;
        uint256 threeMonthAmount;
        uint256 sixMonthAmount;
        // Computed end-times + rate for each fixed bucket. For buckets
        // with zero amount the values are arbitrary (caller skips them).
        uint256 oneMonthRate;
        uint256 threeMonthRate;
        uint256 sixMonthRate;
        uint64  oneMonthEndTime;
        uint64  threeMonthEndTime;
        uint64  sixMonthEndTime;
        bool    oneMonthRollover;
        bool    threeMonthRollover;
        bool    sixMonthRollover;
    }

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error InvalidDurationMonths(uint8 supplied);
    error SplitDoesNotSumToOne(uint256 totalScaled);
    error CapUnderflow();
    error FixedRateCapExceeded();

    // -----------------------------------------------------------------
    // Defaults — seed values used by Cdp.sol on basket bootstrap
    // -----------------------------------------------------------------

    /// @notice Default FixedRateCaps — mirror of Rust `positions.rs:2972-2988`
    ///         multipliers, with the Solidity-divergent aggregate `totalCap`.
    function defaultFixedRateCaps() internal pure returns (FixedRateCaps memory caps) {
        caps.totalCap = DEFAULT_TOTAL_FIXED_RATE_CAP;
        caps.oneMonth = FixedRateCap({cap: 0, amount: 0, multiplier: MULTIPLIER_1M});
        caps.threeMonth = FixedRateCap({cap: 0, amount: 0, multiplier: MULTIPLIER_3M});
        caps.sixMonth = FixedRateCap({cap: 0, amount: 0, multiplier: MULTIPLIER_6M});
    }

    /// @notice Sentinel value: an empty / variable-only `FixedRate`. Used
    ///         when appending a variable rate segment.
    function emptyFixedRate() internal pure returns (FixedRate memory fr) {
        // endTime == 0 is the variable-segment sentinel.
        fr.rate = 0;
        fr.end = FixedRateEnd({endTime: 0, rollover: false, durationMonths: 0});
    }

    // -----------------------------------------------------------------
    // calculate_fixed_rate_accrual — rates.rs:856-879
    // -----------------------------------------------------------------

    /// @notice Interest accrued by a FIXED rate segment over `elapsed`
    ///         seconds. Returns `amount × rate × elapsed / SECONDS_PER_YEAR`
    ///         (floor-rounded via MembraneMath.accrueInterest).
    /// @dev    For VARIABLE segments the caller should use the normal
    ///         per-position index delta path; this helper handles the
    ///         direct-rate path only.
    /// @custom:cite rates.rs:856-879 `calculate_fixed_rate_accrual`.
    function calculateFixedRateAccrual(uint256 amount, uint256 rate, uint256 elapsed)
        internal
        pure
        returns (uint256)
    {
        if (amount == 0 || rate == 0 || elapsed == 0) return 0;
        return MembraneMath.accrueInterest(amount, rate, elapsed);
    }

    // -----------------------------------------------------------------
    // recalculate_fixed_rate — rates.rs:881-906
    // -----------------------------------------------------------------

    /// @notice Recompute the fixed rate for a given duration. Returns
    ///         `(newRate, newEndTime)`. The new rate is the
    ///         collateral-weighted variable rate scaled by the bucket
    ///         multiplier, clamped to MAX_INTEREST_RATE_BPS.
    /// @custom:cite rates.rs:881-906 `recalculate_fixed_rate`.
    function recalculateFixedRate(
        FixedRateCaps memory caps,
        uint8 durationMonths,
        uint256 collateralWeightedRate,
        uint64 currentTime
    ) internal pure returns (uint256 newRate, uint64 newEndTime) {
        uint256 multiplier = _multiplierFor(caps, durationMonths);
        // [STEP 1: newRate = multiplier × collateralWeightedRate, clamped.]
        newRate = MembraneMath.mulRatio(
            multiplier, collateralWeightedRate, MembraneConstants.DECIMAL_FRACTIONAL
        );
        if (newRate > MembraneConstants.MAX_INTEREST_RATE_BPS) {
            newRate = MembraneConstants.MAX_INTEREST_RATE_BPS;
        }
        // [/STEP 1]

        // [STEP 2: newEndTime = currentTime + months × 30 days.]
        // Rust uses `seconds_per_month = 2_592_000`. uint64 arithmetic
        // overflow is precluded for any realistic currentTime by the
        // additive bound (6 × 30d = 180d ≪ 2^64).
        newEndTime = currentTime + (SECONDS_PER_MONTH * uint64(durationMonths));
        // [/STEP 2]
    }

    function _multiplierFor(FixedRateCaps memory caps, uint8 durationMonths)
        private
        pure
        returns (uint256)
    {
        if (durationMonths == 1) return caps.oneMonth.multiplier;
        if (durationMonths == 3) return caps.threeMonth.multiplier;
        if (durationMonths == 6) return caps.sixMonth.multiplier;
        revert InvalidDurationMonths(durationMonths);
    }

    // -----------------------------------------------------------------
    // check_and_handle_fixed_rate_expiration — rates.rs:910-945
    // -----------------------------------------------------------------

    /// @notice Outcome of an expiration check. Used by the caller to
    ///         rewrite a storage segment and emit cap deltas. We return a
    ///         struct rather than mutate a `memory` segment in place so
    ///         the caller controls the storage write (Solidity has no
    ///         &mut Vec-style ergonomics).
    struct ExpirationOutcome {
        bool wasFixed;            // segment WAS fixed before this call.
        uint8 durationBefore;     // duration_months pre-call (0 if variable).
        bool convertedToVariable; // segment flipped fixed→variable.
        bool rolledOver;          // rate + endTime recomputed.
        FixedRate newFixedRate;   // new state to write into the segment.
    }

    /// @notice Check whether `seg` has expired and, if so, either rollover
    ///         (recompute rate + endTime) or flip to variable.
    /// @dev    The caller writes `outcome.newFixedRate` back into the
    ///         segment. We never mutate the input.
    /// @custom:cite rates.rs:910-945 `check_and_handle_fixed_rate_expiration`.
    function checkAndHandleFixedRateExpiration(
        FixedRate memory fr,
        FixedRateCaps memory caps,
        uint256 collateralWeightedRate,
        uint64 currentTime
    ) internal pure returns (ExpirationOutcome memory outcome) {
        // Variable segment — no-op.
        if (fr.end.endTime == 0) {
            outcome.newFixedRate = fr;
            return outcome;
        }

        outcome.wasFixed = true;
        outcome.durationBefore = fr.end.durationMonths;

        // Pre-expiry: pass through unchanged.
        if (currentTime < fr.end.endTime) {
            outcome.newFixedRate = fr;
            return outcome;
        }

        // Post-expiry. Branch on rollover.
        if (fr.end.rollover) {
            (uint256 newRate, uint64 newEndTime) = recalculateFixedRate(
                caps, fr.end.durationMonths, collateralWeightedRate, currentTime
            );
            outcome.rolledOver = true;
            outcome.newFixedRate = FixedRate({
                rate: newRate,
                end: FixedRateEnd({
                    endTime: newEndTime,
                    rollover: true,
                    durationMonths: fr.end.durationMonths
                })
            });
        } else {
            // Flip to variable. Amount is preserved on the caller side;
            // here we just emit the variable-rate sentinel.
            outcome.convertedToVariable = true;
            outcome.newFixedRate = emptyFixedRate();
        }
    }

    // -----------------------------------------------------------------
    // apply_delta_to_caps — debt_manager.rs:479-483
    // -----------------------------------------------------------------

    /// @notice Apply a signed `deltas` adjustment to the per-bucket
    ///         `amount` fields on `caps`. Reverts on signed underflow.
    /// @dev    The pool ledger is SHARED between regular and peg debt
    ///         in this port — both flows accumulate on the same caps.
    /// @custom:cite debt_manager.rs:479-494 `apply_delta_to_caps`,
    ///              `apply_int128_delta`.
    function applyDeltaToCaps(FixedRateCaps storage caps, SegmentDeltas memory deltas) internal {
        _applyDelta(caps.oneMonth, deltas.oneMonth);
        _applyDelta(caps.threeMonth, deltas.threeMonth);
        _applyDelta(caps.sixMonth, deltas.sixMonth);
        // `variable` is not tracked on caps — variable debt is accounted
        // for in the position-level segments and Debt.basket.cdt_minted.
    }

    function _applyDelta(FixedRateCap storage bucket, SegmentDelta memory d) private {
        if (d.amount == 0) return;
        if (d.isNegative) {
            if (bucket.amount < d.amount) revert CapUnderflow();
            unchecked {
                bucket.amount -= d.amount;
            }
        } else {
            bucket.amount += d.amount;
        }
    }

    // -----------------------------------------------------------------
    // Cap predicate at increaseDebt — Solidity-divergent aggregate path
    // -----------------------------------------------------------------

    /// @notice True iff the aggregate fixed-rate share (regular + peg,
    ///         across all three durations) plus the deltas in `incoming`
    ///         stays at or under `caps.totalCap` of `totalDebtAfter`.
    /// @dev    Includes:
    ///         - existing amounts in `caps.oneMonth.amount + threeMonth +
    ///           sixMonth` (these already sum regular + peg per the
    ///           shared-pool model);
    ///         - the NEW deltas in `incoming` for both regular and peg.
    ///         Predicate: `(existing + delta) ≤ totalCap × totalDebtAfter`.
    function fixedRateAggregateCapHolds(
        FixedRateCaps memory caps,
        SegmentDeltas memory incomingRegular,
        SegmentDeltas memory incomingPeg,
        uint256 totalDebtAfter
    ) internal pure returns (bool) {
        if (caps.totalCap == 0) return true; // disabled
        if (totalDebtAfter == 0) {
            // No outstanding debt and no incoming fixed share ⇒ vacuously holds.
            // Any positive incoming fixed delta with zero total debt is a
            // mathematical impossibility (the delta is part of the total),
            // so this branch is reachable only when nothing is being added.
            return _sumIncomingFixed(incomingRegular) + _sumIncomingFixed(incomingPeg) == 0;
        }
        uint256 ceilingAbs = MembraneMath.mulRatio(
            caps.totalCap, totalDebtAfter, MembraneConstants.DECIMAL_FRACTIONAL
        );
        uint256 existing = caps.oneMonth.amount + caps.threeMonth.amount + caps.sixMonth.amount;
        uint256 incoming = _sumIncomingFixed(incomingRegular) + _sumIncomingFixed(incomingPeg);
        // Underflow guard: incoming deltas can carry negative components
        // (during accrual fixed→variable conversions), but the
        // increaseDebt cap predicate is called with positive-only deltas
        // (a fresh split), so we treat negatives as zero contributions.
        return existing + incoming <= ceilingAbs;
    }

    function _sumIncomingFixed(SegmentDeltas memory d) private pure returns (uint256 total) {
        if (!d.oneMonth.isNegative) total += d.oneMonth.amount;
        if (!d.threeMonth.isNegative) total += d.threeMonth.amount;
        if (!d.sixMonth.isNegative) total += d.sixMonth.amount;
    }

    // -----------------------------------------------------------------
    // create_segments_from_split — debt_manager.rs:255-395
    // -----------------------------------------------------------------

    /// @notice Read the rollover bit for `durationMonths` (1/3/6) from
    ///         the packed `rolloverFlags`. `isPeg` selects between the
    ///         regular (bits 0-2) and peg (bits 3-5) sub-byte.
    function rolloverBit(uint8 flags, uint8 durationMonths, bool isPeg)
        internal
        pure
        returns (bool)
    {
        uint8 offset = isPeg ? 3 : 0;
        uint8 bit = durationMonths == 1 ? 0 : durationMonths == 3 ? 1 : durationMonths == 6 ? 2 : 99;
        if (bit == 99) revert InvalidDurationMonths(durationMonths);
        return (flags >> (offset + bit)) & 1 == 1;
    }

    /// @notice Validate that the four fractions in a single pool sum to
    ///         exactly 1e18. Returns the four amounts after splitting
    ///         `totalDelta` by each fraction.
    function _splitAmounts(
        uint256 variableFrac,
        uint256 oneMFrac,
        uint256 threeMFrac,
        uint256 sixMFrac,
        uint256 totalDelta
    ) private pure returns (uint256 v, uint256 m1, uint256 m3, uint256 m6) {
        uint256 sum = variableFrac + oneMFrac + threeMFrac + sixMFrac;
        if (sum != MembraneConstants.DECIMAL_FRACTIONAL) revert SplitDoesNotSumToOne(sum);
        v = MembraneMath.mulRatio(variableFrac, totalDelta, MembraneConstants.DECIMAL_FRACTIONAL);
        m1 = MembraneMath.mulRatio(oneMFrac, totalDelta, MembraneConstants.DECIMAL_FRACTIONAL);
        m3 = MembraneMath.mulRatio(threeMFrac, totalDelta, MembraneConstants.DECIMAL_FRACTIONAL);
        m6 = MembraneMath.mulRatio(sixMFrac, totalDelta, MembraneConstants.DECIMAL_FRACTIONAL);
        // Account for floor-rounding residue by dumping into the variable
        // segment — this mirrors Rust's behaviour where the residue lives
        // wherever the last floor-floor accumulation lands. Critically the
        // total assigned must equal totalDelta exactly so the basket
        // ledger doesn't drift.
        uint256 assigned = v + m1 + m3 + m6;
        if (assigned < totalDelta) {
            v += (totalDelta - assigned);
        }
    }

    /// @notice Build the segment-creation outcome from a single-pool
    ///         split. Used twice by the caller: once for the regular
    ///         pool, once for the peg pool. `isPeg` only affects which
    ///         bits in `rolloverFlags` are consulted.
    /// @custom:cite debt_manager.rs:255-395 `create_segments_from_split`.
    function createSegmentsFromSplit(
        FixedRateCaps memory caps,
        uint256 variableFrac,
        uint256 oneMFrac,
        uint256 threeMFrac,
        uint256 sixMFrac,
        uint8 rolloverFlags,
        bool isPeg,
        uint256 totalDelta,
        uint256 collateralWeightedRate,
        uint64 currentTime
    ) internal pure returns (CreatedSegments memory out, SegmentDeltas memory deltas) {
        if (totalDelta == 0) return (out, deltas);

        (uint256 v, uint256 m1, uint256 m3, uint256 m6) =
            _splitAmounts(variableFrac, oneMFrac, threeMFrac, sixMFrac, totalDelta);

        out.variableAmount = v;
        out.oneMonthAmount = m1;
        out.threeMonthAmount = m3;
        out.sixMonthAmount = m6;

        if (v > 0) {
            deltas.variable = SegmentDelta({amount: v, isNegative: false});
        }
        if (m1 > 0) {
            (out.oneMonthRate, out.oneMonthEndTime) =
                recalculateFixedRate(caps, 1, collateralWeightedRate, currentTime);
            out.oneMonthRollover = rolloverBit(rolloverFlags, 1, isPeg);
            deltas.oneMonth = SegmentDelta({amount: m1, isNegative: false});
        }
        if (m3 > 0) {
            (out.threeMonthRate, out.threeMonthEndTime) =
                recalculateFixedRate(caps, 3, collateralWeightedRate, currentTime);
            out.threeMonthRollover = rolloverBit(rolloverFlags, 3, isPeg);
            deltas.threeMonth = SegmentDelta({amount: m3, isNegative: false});
        }
        if (m6 > 0) {
            (out.sixMonthRate, out.sixMonthEndTime) =
                recalculateFixedRate(caps, 6, collateralWeightedRate, currentTime);
            out.sixMonthRollover = rolloverBit(rolloverFlags, 6, isPeg);
            deltas.sixMonth = SegmentDelta({amount: m6, isNegative: false});
        }
    }

    // -----------------------------------------------------------------
    // SegmentDeltas arithmetic — used by the property tests + verification
    // -----------------------------------------------------------------

    /// @notice Add two `SegmentDeltas` componentwise. Underflow on the
    ///         signed combination reverts.
    function combineDeltas(SegmentDeltas memory a, SegmentDeltas memory b)
        internal
        pure
        returns (SegmentDeltas memory out)
    {
        out.variable = _combine(a.variable, b.variable);
        out.oneMonth = _combine(a.oneMonth, b.oneMonth);
        out.threeMonth = _combine(a.threeMonth, b.threeMonth);
        out.sixMonth = _combine(a.sixMonth, b.sixMonth);
    }

    function _combine(SegmentDelta memory a, SegmentDelta memory b)
        private
        pure
        returns (SegmentDelta memory out)
    {
        if (a.isNegative == b.isNegative) {
            out.amount = a.amount + b.amount;
            out.isNegative = a.isNegative;
            return out;
        }
        // Opposite signs — magnitude difference.
        if (a.amount >= b.amount) {
            out.amount = a.amount - b.amount;
            out.isNegative = a.isNegative;
        } else {
            out.amount = b.amount - a.amount;
            out.isNegative = b.isNegative;
        }
    }

    // -----------------------------------------------------------------
    // Total fixed-share — used by the post-op invariant in Cdp.sol
    // -----------------------------------------------------------------

    /// @notice Aggregate fixed-rate amount in the cap pool (regular + peg).
    function totalFixedAmount(FixedRateCaps memory caps) internal pure returns (uint256) {
        return caps.oneMonth.amount + caps.threeMonth.amount + caps.sixMonth.amount;
    }
}
