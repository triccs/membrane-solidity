/*
 * MulRatio.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/DecimalMulRatio.lean
 *   - theorem `multiplyRatio_le`:
 *       multiplyRatio(n, num, den) <= (n * num) / den
 *     when den > 0; equal in fact under floor semantics.
 *   - theorem `multiplyRatio_eq_div`:
 *       multiplyRatio(n, num, den) == (n * num) / den
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.mulRatio
 *           OZ Math.mulDiv with floor rounding.
 *
 * Harness: certora/harnesses/MathHarness.sol :: mulRatio
 */

methods {
    function mulRatio(uint256 n, uint256 num, uint256 den) external returns (uint256) envfree;
}

/// @notice multiplyRatio_le: floor(n*num/den) <= n*num/den
///         (Lean: DecimalMulRatio.multiplyRatio_le).
///         We use `mathint` to avoid 256-bit overflow in n*num; the
///         Lean theorem is over `Nat` so this is the faithful encoding.
rule mulRatio_le(uint256 n, uint256 num, uint256 den) {
    require den > 0;
    uint256 r = mulRatio(n, num, den);
    mathint lhs = to_mathint(r);
    mathint rhs = (to_mathint(n) * to_mathint(num)) / to_mathint(den);
    assert lhs <= rhs;
}

/// @notice multiplyRatio_eq_div: equality holds under floor division.
///         Together with mulRatio_le this characterizes the function.
rule mulRatio_eq_floor(uint256 n, uint256 num, uint256 den) {
    require den > 0;
    uint256 r = mulRatio(n, num, den);
    mathint exp = (to_mathint(n) * to_mathint(num)) / to_mathint(den);
    assert to_mathint(r) == exp;
}

/// @notice Monotonicity in the numerator-input `n`. Useful sanity check
///         downstream callers depend on (interest accrual, fee math).
rule mulRatio_mono_in_n(uint256 a, uint256 b, uint256 num, uint256 den) {
    require den > 0;
    require a <= b;
    uint256 ra = mulRatio(a, num, den);
    uint256 rb = mulRatio(b, num, den);
    assert ra <= rb;
}
