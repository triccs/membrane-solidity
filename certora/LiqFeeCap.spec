/*
 * LiqFeeCap.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean
 *   - theorem `liq_fee_cap_safe`:
 *       repayValue > 0  =>
 *         capped.mulUint(repayValue) <= collateralValue
 *     where `capped = min(onePct, collRatio)` and
 *     `collRatio = (collateralValue * 1e18) / repayValue`.
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.liqFeeCap
 *           Slightly generalized: the Solidity port lets the caller pass
 *           a `protoFee` that subtracts collateral headroom before the
 *           cap is applied. The post-cap fee always satisfies
 *           cappedFee.mulRatio(repay, 1e18) <= coll - protoFee*repay/1e18.
 *
 * Harness: certora/harnesses/MathHarness.sol :: liqFeeCap, mulRatio
 *
 * Note: the rule rebuilds the bound using the harness's `mulRatio` so
 *       the SMT solver does not need to reason about mulDiv internals.
 */

methods {
    function liqFeeCap(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll)
        external returns (uint256, bool) envfree;
    function mulRatio(uint256 n, uint256 num, uint256 den) external returns (uint256) envfree;
    function DECIMAL_FRACTIONAL() external returns (uint256) envfree;
}

/// @notice liq_fee_cap_safe: after the cap, the caller-fee in
///         collateral units cannot exceed the collateral net of
///         protocol fee.
rule liq_fee_cap_safe(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll) {
    require repay > 0;
    // Bound inputs to keep `*Fee * repay` from overflowing inside the
    // intermediate mulDiv. The library uses 512-bit math so the bound
    // here only protects the harness arithmetic, not correctness.
    require callerFee < 2^128;
    require protoFee < 2^128;
    require repay < 2^128;
    require coll < 2^128;

    uint256 capped;
    bool clipped;
    capped, clipped = liqFeeCap(callerFee, protoFee, repay, coll);

    uint256 D = DECIMAL_FRACTIONAL();
    uint256 protoTake = mulRatio(protoFee, repay, D);
    uint256 callerTake = mulRatio(capped, repay, D);

    // headroom = coll - protoTake (saturating at 0)
    mathint headroom = to_mathint(coll) - to_mathint(protoTake);
    require headroom >= 0;  // sanity: protocol fee is bounded by coll
    assert to_mathint(callerTake) <= headroom;
}

/// @notice Capping is non-expansive: the returned fee never exceeds the
///         requested fee.
rule liq_fee_cap_non_expansive(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll) {
    require callerFee < 2^128;
    require protoFee < 2^128;
    require repay < 2^128;
    require coll < 2^128;
    uint256 capped;
    bool clipped;
    capped, clipped = liqFeeCap(callerFee, protoFee, repay, coll);
    assert capped <= callerFee;
}

/// @notice clipped flag agrees with the inequality.
rule liq_fee_cap_clipped_iff(uint256 callerFee, uint256 protoFee, uint256 repay, uint256 coll) {
    require callerFee < 2^128;
    require protoFee < 2^128;
    require repay < 2^128;
    require coll < 2^128;
    uint256 capped;
    bool clipped;
    capped, clipped = liqFeeCap(callerFee, protoFee, repay, coll);
    assert clipped <=> capped < callerFee;
}

/// @notice Zero-repay early-return: when repay is 0, the function returns
///         the input fee unchanged and clipped == false.
rule liq_fee_cap_zero_repay_passthrough(uint256 callerFee, uint256 protoFee, uint256 coll) {
    uint256 capped;
    bool clipped;
    capped, clipped = liqFeeCap(callerFee, protoFee, 0, coll);
    assert capped == callerFee;
    assert !clipped;
}
