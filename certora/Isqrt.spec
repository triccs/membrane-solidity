/*
 * Isqrt.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/IsqrtMonotone.lean
 *   - theorem `isqrt_bounds`:
 *       isqrt(n) * isqrt(n) <= n  /\  n < (isqrt(n) + 1) * (isqrt(n) + 1)
 *   - theorem `isqrt_le_isqrt`:
 *       a <= b  =>  isqrt(a) <= isqrt(b)
 *   - theorem `isqrt_strict_mono_lower_bound`:
 *       isqrt(avg) <= isqrt(deposits_above + avg)
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.isqrt
 *           OZ Math.sqrt (Newton's method, Floor rounding).
 *
 * Harness: certora/harnesses/MathHarness.sol :: isqrt
 *
 * Note: bounds are encoded with `mathint` so the (k+1)*(k+1) RHS cannot
 *       overflow 2**256 even when n is near the top of uint256.
 */

methods {
    function isqrt(uint256 n) external returns (uint256) envfree;
}

/// @notice isqrt_bounds (lower half): isqrt(n)^2 <= n.
rule isqrt_lower_bound(uint256 n) {
    uint256 k = isqrt(n);
    mathint kk = to_mathint(k) * to_mathint(k);
    assert kk <= to_mathint(n);
}

/// @notice isqrt_bounds (upper half): n < (isqrt(n)+1)^2.
rule isqrt_upper_bound(uint256 n) {
    uint256 k = isqrt(n);
    mathint kp1 = to_mathint(k) + 1;
    mathint sq = kp1 * kp1;
    assert to_mathint(n) < sq;
}

/// @notice isqrt_le_isqrt: monotonicity.
rule isqrt_monotone(uint256 a, uint256 b) {
    require a <= b;
    uint256 ra = isqrt(a);
    uint256 rb = isqrt(b);
    assert ra <= rb;
}

/// @notice isqrt(0) == 0. Sanity case used by LtvDisco initialization.
rule isqrt_zero() {
    assert isqrt(0) == 0;
}
