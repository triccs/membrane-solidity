/*
 * Fee.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/FeeSplit.lean
 *   - theorem `fee_le_input`:
 *       d.raw <= DECIMAL_FRACTIONAL  =>  d.mulUint(n) <= n
 *   - theorem `fee_split_exact`:
 *       d.raw <= DECIMAL_FRACTIONAL  =>  fee + (n - fee) == n
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.feeSplit
 *           Returns (fee, remainder) where fee = mulDiv(n, d, 1e18)
 *           and remainder = n - fee (unchecked, safe under the cap).
 *
 * Harness: certora/harnesses/MathHarness.sol :: feeSplit
 *
 * Note: the precondition `d <= DECIMAL_FRACTIONAL` matches the Lean
 *       hypothesis. Without it, fee can exceed n and the unchecked
 *       subtraction in the library underflows by design (caller-enforced).
 */

methods {
    function feeSplit(uint256 d, uint256 n) external returns (uint256, uint256) envfree;
    function DECIMAL_FRACTIONAL() external returns (uint256) envfree;
}

/// @notice fee_le_input: when d <= 1e18, the fee never exceeds the input.
///         Required precondition for the unchecked subtraction in feeSplit.
rule fee_le_input(uint256 d, uint256 n) {
    require d <= DECIMAL_FRACTIONAL();
    uint256 fee;
    uint256 remainder;
    fee, remainder = feeSplit(d, n);
    assert fee <= n;
}

/// @notice fee_split_exact: fee + remainder == n exactly.
///         Floor-rounding residual lives entirely inside `fee`; the
///         subtraction `n - fee` recovers the rest.
rule fee_split_exact(uint256 d, uint256 n) {
    require d <= DECIMAL_FRACTIONAL();
    uint256 fee;
    uint256 remainder;
    fee, remainder = feeSplit(d, n);
    assert to_mathint(fee) + to_mathint(remainder) == to_mathint(n);
}

/// @notice Remainder formula: remainder == n - fee.
///         Sanity check that the harness exposes the same shape Lean
///         encodes (`n - d.mulUint n`).
rule remainder_eq_n_minus_fee(uint256 d, uint256 n) {
    require d <= DECIMAL_FRACTIONAL();
    uint256 fee;
    uint256 remainder;
    fee, remainder = feeSplit(d, n);
    assert to_mathint(remainder) == to_mathint(n) - to_mathint(fee);
}

/// @notice Zero-rate edge: fee == 0 when d == 0.
rule fee_zero_at_zero_rate(uint256 n) {
    uint256 fee;
    uint256 remainder;
    fee, remainder = feeSplit(0, n);
    assert fee == 0;
    assert remainder == n;
}
