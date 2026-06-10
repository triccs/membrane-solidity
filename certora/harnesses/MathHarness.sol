// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "../../contracts/lib/Math.sol";

/// @title  MathHarness
/// @notice Thin caller that exposes the internal helpers of `MembraneMath`
///         as external `pure` functions so Certora can verify each Lean
///         theorem against an addressable contract entry point.
/// @dev    One harness method per Lean-theorem-bearing function. The
///         constants are re-exported as `pure` getters for use inside the
///         spec rules.
contract MathHarness {
    // -----------------------------------------------------------------
    // Constants (mirrored from MembraneMath so spec rules can refer to
    // them without reading library state).
    // -----------------------------------------------------------------

    function DECIMAL_FRACTIONAL() external pure returns (uint256) {
        return 1e18;
    }

    function ONE_PERCENT_RAW() external pure returns (uint256) {
        return 1e16;
    }

    function SECONDS_PER_YEAR() external pure returns (uint256) {
        return 31_536_000;
    }

    function DEFAULT_VT_PER_BASE() external pure returns (uint256) {
        return 1_000_000;
    }

    // -----------------------------------------------------------------
    // 1. mulRatio  (DecimalMulRatio.multiplyRatio_le)
    // -----------------------------------------------------------------

    function mulRatio(uint256 n, uint256 num, uint256 den) external pure returns (uint256) {
        return MembraneMath.mulRatio(n, num, den);
    }

    // -----------------------------------------------------------------
    // 2. feeSplit  (FeeSplit.fee_split_exact)
    // -----------------------------------------------------------------

    function feeSplit(uint256 d, uint256 n) external pure returns (uint256 fee, uint256 remainder) {
        return MembraneMath.feeSplit(d, n);
    }

    // -----------------------------------------------------------------
    // 3. accrueInterest  (InterestAccrual.accrued_additive)
    // -----------------------------------------------------------------

    function accrueInterest(uint256 principal, uint256 ratePerYear, uint256 elapsed)
        external
        pure
        returns (uint256)
    {
        return MembraneMath.accrueInterest(principal, ratePerYear, elapsed);
    }

    // -----------------------------------------------------------------
    // 4. isqrt  (IsqrtMonotone.isqrt_bounds + isqrt_le_isqrt)
    // -----------------------------------------------------------------

    function isqrt(uint256 n) external pure returns (uint256) {
        return MembraneMath.isqrt(n);
    }

    // -----------------------------------------------------------------
    // 5. liqFeeCap  (LiqFeeCap.liq_fee_cap_safe)
    // -----------------------------------------------------------------

    function liqFeeCap(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll)
        external
        pure
        returns (uint256 capped, bool clipped)
    {
        return MembraneMath.liqFeeCap(callerFee, protoFee, repay, coll);
    }

    // -----------------------------------------------------------------
    // 6. calcVT / calcBase  (VTRate.roundtrip_le)
    // -----------------------------------------------------------------

    function calcVT(uint256 base, uint256 vtSupply, uint256 vaultBalance) external pure returns (uint256) {
        return MembraneMath.calcVT(base, vtSupply, vaultBalance);
    }

    function calcBase(uint256 vt, uint256 vtSupply, uint256 vaultBalance) external pure returns (uint256) {
        return MembraneMath.calcBase(vt, vtSupply, vaultBalance);
    }

    // -----------------------------------------------------------------
    // 7. trancheWaterfall  (TrancheWaterfall.bounds)
    // -----------------------------------------------------------------

    function trancheWaterfall(uint256 amount, uint256 junior, uint256 senior)
        external
        pure
        returns (uint256 juniorLoss, uint256 seniorLoss)
    {
        return MembraneMath.trancheWaterfall(amount, junior, senior);
    }
}
