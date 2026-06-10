// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title  MembraneMath
/// @notice The seven Lean-proved arithmetic helpers used across the Membrane
///         protocol port. Each function maps 1:1 to a theorem in
///         `specs/lean/MembraneSpec/Arithmetic/`.
/// @dev    Pinned Mathlib commit: d7317655e2826dc1f1de9a0c138db2775c4bb841.
///         Theorems verified clean per `specs/LEAN_STATUS.md` (7/7).
///
///         Function | Lean theorem
///         ---------|--------------
///         mulRatio          | DecimalMulRatio.multiplyRatio_le
///         feeSplit          | FeeSplit.fee_split_exact
///         accrueInterest    | InterestAccrual.accrued_additive
///         isqrt             | IsqrtMonotone.isqrt_bounds + isqrt_le_isqrt
///         liqFeeCap         | LiqFeeCap.liq_fee_cap_safe
///         calcVT/calcBase   | VTRate.roundtrip_le
///         trancheWaterfall  | TrancheWaterfall.bounds
library MembraneMath {
    // -----------------------------------------------------------------
    // Decimal constants. These match `pure val DECIMAL_FRACTIONAL` and
    // related constants in the Quint spec (`specs/quint/lib/`).
    // -----------------------------------------------------------------

    /// @notice 1e18 — the protocol's fixed-point scale (cosmwasm-std `Decimal`).
    uint256 internal constant DECIMAL_FRACTIONAL = 1e18;

    /// @notice 1e16 — one percent in DECIMAL_FRACTIONAL units.
    uint256 internal constant ONE_PERCENT_RAW = 1e16;

    /// @notice 31_536_000 — seconds per (non-leap) year. Used for interest accrual.
    uint256 internal constant SECONDS_PER_YEAR = 31_536_000;

    /// @notice 1_000_000 — initial vault-token-per-base ratio for new vaults.
    uint256 internal constant DEFAULT_VT_PER_BASE = 1_000_000;

    // -----------------------------------------------------------------
    // 1. mulRatio
    // -----------------------------------------------------------------

    /// @notice Floor of `n * num / den`.
    /// @dev    Lean theorem: `DecimalMulRatio.multiplyRatio_le`
    ///         `multiplyRatio(n, num, den) ≤ n * num / den` exactly when
    ///         `den > 0`. OZ `mulDiv` with `Floor` rounding implements the
    ///         same Euclidean floor used by the Quint `multiply_ratio` def.
    /// @param  n   numerator-in
    /// @param  num multiplier
    /// @param  den divisor (must be > 0)
    /// @return floor((n * num) / den)
    function mulRatio(uint256 n, uint256 num, uint256 den) internal pure returns (uint256) {
        return OZMath.mulDiv(n, num, den);
    }

    // -----------------------------------------------------------------
    // 2. feeSplit
    // -----------------------------------------------------------------

    /// @notice Splits `n` into a `(fee, remainder)` pair where `fee = n * d / 1e18`.
    /// @dev    Lean theorem: `FeeSplit.fee_split_exact` —
    ///         `fee + (n - fee) == n` for any `d ≤ DECIMAL_FRACTIONAL`.
    ///         The contract MUST reject `d > DECIMAL_FRACTIONAL` at the
    ///         caller site (hard-cap check), but this helper does not
    ///         enforce that bound to stay branch-free.
    /// @param  d ratio in DECIMAL_FRACTIONAL units (e.g. 5e16 == 5%)
    /// @param  n amount to split
    /// @return fee       d-share of n (floored)
    /// @return remainder n - fee (exact complement)
    function feeSplit(uint256 d, uint256 n) internal pure returns (uint256 fee, uint256 remainder) {
        fee = OZMath.mulDiv(n, d, DECIMAL_FRACTIONAL);
        // `fee ≤ n` whenever d ≤ 1e18 (Lean precondition). Caller-enforced.
        unchecked {
            remainder = n - fee;
        }
    }

    // -----------------------------------------------------------------
    // 3. accrueInterest
    // -----------------------------------------------------------------

    /// @notice Computes simple-interest accrual `principal * rate * t / SECONDS_PER_YEAR`,
    ///         where `rate` is in DECIMAL_FRACTIONAL units (e.g. 5e16 == 5%/yr).
    /// @dev    Lean theorem: `InterestAccrual.accrued_additive` —
    ///         the floor-based accrual is sub-additive over disjoint
    ///         time intervals: `accrue(p,r,a) + accrue(p,r,b) ≤ accrue(p,r,a+b)`.
    ///         Enforced by mulDiv flooring.
    /// @param  principal   debt principal
    /// @param  ratePerYear annual rate (DECIMAL_FRACTIONAL)
    /// @param  elapsed     seconds since last accrual
    /// @return interest    floor(principal * ratePerYear * elapsed / (1e18 * SECONDS_PER_YEAR))
    function accrueInterest(uint256 principal, uint256 ratePerYear, uint256 elapsed)
        internal
        pure
        returns (uint256 interest)
    {
        // mulDiv handles the 512-bit intermediate; combined denominator is 1e18 * 31_536_000.
        interest = OZMath.mulDiv(principal * ratePerYear, elapsed, DECIMAL_FRACTIONAL * SECONDS_PER_YEAR);
    }

    // -----------------------------------------------------------------
    // 4. isqrt
    // -----------------------------------------------------------------

    /// @notice Integer square root: largest `k` with `k*k ≤ n`.
    /// @dev    Lean theorems:
    ///         - `IsqrtMonotone.isqrt_bounds`: `isqrt(n)² ≤ n < (isqrt(n)+1)²`
    ///         - `IsqrtMonotone.isqrt_le_isqrt`: `a ≤ b → isqrt(a) ≤ isqrt(b)`
    ///         OZ implements Newton's method with both properties verified.
    ///         Used by Governance quadratic voting; constant-gas-bounded.
    /// @param  n input
    /// @return floor(sqrt(n))
    function isqrt(uint256 n) internal pure returns (uint256) {
        return OZMath.sqrt(n);
    }

    // -----------------------------------------------------------------
    // 5. liqFeeCap
    // -----------------------------------------------------------------

    /// @notice Caps the caller liquidation fee so the fee in collateral
    ///         units cannot exceed the available collateral. Returns the
    ///         capped DECIMAL_FRACTIONAL fee and a flag indicating cap-hit.
    /// @dev    Lean theorem: `LiqFeeCap.liq_fee_cap_safe` —
    ///         after capping, `cappedFee.mulRatio(repay, 1e18) ≤ collateral`.
    ///         This means the post-cap fee is always payable from the
    ///         current collateral position.
    /// @param  callerFee proposed caller fee (DECIMAL_FRACTIONAL)
    /// @param  protoFee  protocol fee (DECIMAL_FRACTIONAL); subtracted from headroom
    /// @param  repay     debt amount being repaid (in debt-asset units)
    /// @param  coll      available collateral (in debt-asset units; oracle-converted)
    /// @return capped    callerFee, lowered iff necessary so that
    ///                    capped*repay/1e18 ≤ coll - protoFee*repay/1e18
    /// @return clipped   true if `capped < callerFee` (informational)
    function liqFeeCap(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll)
        internal
        pure
        returns (uint256 capped, bool clipped)
    {
        if (repay == 0) {
            return (callerFee, false);
        }
        uint256 protoTake = OZMath.mulDiv(protoFee, repay, DECIMAL_FRACTIONAL);
        uint256 headroomColl = coll > protoTake ? coll - protoTake : 0;
        // maxCallerFee = headroomColl * 1e18 / repay, floored.
        uint256 maxCallerFee = OZMath.mulDiv(headroomColl, DECIMAL_FRACTIONAL, repay);
        if (callerFee <= maxCallerFee) {
            return (callerFee, false);
        }
        return (maxCallerFee, true);
    }

    // -----------------------------------------------------------------
    // 6. calcVT / calcBase  (vault-token roundtrip)
    // -----------------------------------------------------------------

    /// @notice Converts base-asset amount to vault-token amount.
    /// @dev    `vt = base * vtSupply / vaultBalance` when `vaultBalance > 0`,
    ///         else `vt = base * DEFAULT_VT_PER_BASE`. Mirrors the Quint
    ///         `cdt_to_vt` / `disco_base_to_vt` definitions.
    /// @param  base         base-asset amount in
    /// @param  vtSupply     total vault-token supply
    /// @param  vaultBalance total base-asset held by the vault
    /// @return vt amount of vault tokens
    function calcVT(uint256 base, uint256 vtSupply, uint256 vaultBalance) internal pure returns (uint256 vt) {
        if (vaultBalance == 0) {
            return base * DEFAULT_VT_PER_BASE;
        }
        vt = OZMath.mulDiv(base, vtSupply, vaultBalance);
    }

    /// @notice Converts vault-token amount back to base-asset amount.
    /// @dev    `base = vt * vaultBalance / vtSupply` when `vtSupply > 0`,
    ///         else `base = vt / DEFAULT_VT_PER_BASE`.
    ///         Lean theorem: `VTRate.roundtrip_le` —
    ///         `calcBase(calcVT(x, s, v), s, v) ≤ x` for all valid (x,s,v).
    ///         Floor on the inner mulDiv is what makes the inequality safe.
    /// @param  vt           vault-token amount in
    /// @param  vtSupply     total vault-token supply
    /// @param  vaultBalance total base-asset held by the vault
    /// @return base base-asset amount
    function calcBase(uint256 vt, uint256 vtSupply, uint256 vaultBalance) internal pure returns (uint256 base) {
        if (vtSupply == 0) {
            return vt / DEFAULT_VT_PER_BASE;
        }
        base = OZMath.mulDiv(vt, vaultBalance, vtSupply);
    }

    // -----------------------------------------------------------------
    // 7. trancheWaterfall
    // -----------------------------------------------------------------

    /// @notice Splits a loss `amount` across (junior, senior) tranches:
    ///         junior absorbs first, senior takes the overflow.
    /// @dev    Lean theorem: `TrancheWaterfall.bounds` —
    ///         when `amount ≤ junior + senior`, the returned losses
    ///         satisfy `juniorLoss + seniorLoss == amount` exactly,
    ///         `juniorLoss ≤ junior`, and `seniorLoss ≤ senior`.
    ///         When `amount > junior + senior`, both tranches drain
    ///         and `juniorLoss + seniorLoss == junior + senior`
    ///         (the overflow is lost — caller's responsibility to
    ///         track via bad-debt accumulator).
    /// @param  amount loss to absorb
    /// @param  junior junior tranche balance
    /// @param  senior senior tranche balance
    /// @return juniorLoss share absorbed by junior
    /// @return seniorLoss share absorbed by senior
    function trancheWaterfall(uint256 amount, uint256 junior, uint256 senior)
        internal
        pure
        returns (uint256 juniorLoss, uint256 seniorLoss)
    {
        juniorLoss = amount <= junior ? amount : junior;
        uint256 remaining;
        unchecked {
            remaining = amount - juniorLoss;
        }
        seniorLoss = remaining <= senior ? remaining : senior;
    }
}
