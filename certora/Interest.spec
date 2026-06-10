/*
 * Interest.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/InterestAccrual.lean
 *   - theorem `accrued_additive`:
 *       accrued(p, r, t1) + accrued(p, r, t2) <= accrued(p, r, t1 + t2)
 *     (floor-rounded sum-of-parts is sub-additive).
 *   - theorem `accrued_zero`: accrued(p, r, 0) == 0
 *   - theorem `accrued_mono_elapsed`:
 *       t1 <= t2  =>  accrued(p, r, t1) <= accrued(p, r, t2)
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.accrueInterest
 *           interest = mulDiv(principal * ratePerYear, elapsed,
 *                             DECIMAL_FRACTIONAL * SECONDS_PER_YEAR)
 *
 * Harness: certora/harnesses/MathHarness.sol :: accrueInterest
 *
 * Note: accrueInterest takes a non-folded `principal * ratePerYear`
 *       product before mulDiv. To stay within uint256 inside the spec,
 *       the rules bound principal and rate so the product cannot
 *       overflow. mulDiv internally uses 512-bit intermediates so the
 *       library itself does not overflow at runtime.
 */

methods {
    function accrueInterest(uint256 principal, uint256 ratePerYear, uint256 elapsed)
        external returns (uint256) envfree;
    function SECONDS_PER_YEAR() external returns (uint256) envfree;
}

/// @notice accrued_additive: floor-rounded sum-of-parts is at most the
///         floor of the combined accrual.
///         Bound to prevent the un-protected `principal * ratePerYear`
///         multiplication from overflowing uint256 inside the library.
rule accrued_additive(uint256 principal, uint256 ratePerYear, uint256 t1, uint256 t2) {
    require principal < 2^96;
    require ratePerYear < 2^96;
    // (t1 + t2) must remain inside uint256 for the third call; bound t1, t2.
    require t1 < 2^32;
    require t2 < 2^32;
    uint256 a = accrueInterest(principal, ratePerYear, t1);
    uint256 b = accrueInterest(principal, ratePerYear, t2);
    uint256 c = accrueInterest(principal, ratePerYear, t1 + t2);
    assert to_mathint(a) + to_mathint(b) <= to_mathint(c);
}

/// @notice accrued_zero: no time elapsed -> no interest.
rule accrued_zero(uint256 principal, uint256 ratePerYear) {
    require principal < 2^128;
    require ratePerYear < 2^128;
    uint256 r = accrueInterest(principal, ratePerYear, 0);
    assert r == 0;
}

/// @notice accrued_mono_elapsed: longer intervals never decrease accrual.
rule accrued_mono_elapsed(uint256 principal, uint256 ratePerYear, uint256 t1, uint256 t2) {
    require principal < 2^96;
    require ratePerYear < 2^96;
    require t1 < 2^64;
    require t2 < 2^64;
    require t1 <= t2;
    uint256 a = accrueInterest(principal, ratePerYear, t1);
    uint256 b = accrueInterest(principal, ratePerYear, t2);
    assert a <= b;
}

/// @notice Zero principal -> zero accrual.
rule accrued_zero_principal(uint256 ratePerYear, uint256 elapsed) {
    require ratePerYear < 2^128;
    require elapsed < 2^128;
    uint256 r = accrueInterest(0, ratePerYear, elapsed);
    assert r == 0;
}
