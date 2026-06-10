/*
 * Waterfall.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/TrancheWaterfall.lean
 *   - theorem `waterfall_bounds`:
 *       amount <= jStaked + sStaked  =>
 *         juniorLoss <= jStaked  /\
 *         seniorLoss <= sStaked  /\
 *         juniorLoss + seniorLoss == amount
 *   - theorem `waterfall_nonneg`:
 *       both losses >= 0 (trivial on uint256).
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.trancheWaterfall
 *           juniorLoss = min(amount, junior)
 *           remaining  = amount - juniorLoss          (unchecked: safe)
 *           seniorLoss = min(remaining, senior)
 *
 * Harness: certora/harnesses/MathHarness.sol :: trancheWaterfall
 *
 * Note: the Solidity NatSpec also documents the over-cap behavior
 *       (`amount > junior + senior` => juniorLoss + seniorLoss
 *       == junior + senior) which the rule `waterfall_drains_when_overflow`
 *       below pins down. That is NOT in the Lean theorem set but is an
 *       implementation invariant the bad-debt accumulator depends on.
 */

methods {
    function trancheWaterfall(uint256 amount, uint256 junior, uint256 senior)
        external returns (uint256, uint256) envfree;
}

/// @notice waterfall_bounds (case A): when amount <= junior + senior, the
///         losses sum to exactly the amount.
rule waterfall_bounds_exact(uint256 amount, uint256 junior, uint256 senior) {
    require to_mathint(amount) <= to_mathint(junior) + to_mathint(senior);
    uint256 jLoss;
    uint256 sLoss;
    jLoss, sLoss = trancheWaterfall(amount, junior, senior);
    assert jLoss <= junior;
    assert sLoss <= senior;
    assert to_mathint(jLoss) + to_mathint(sLoss) == to_mathint(amount);
}

/// @notice Implementation invariant (NOT in Lean): when amount exceeds
///         the combined tranche balance, both tranches drain entirely
///         and the overflow is the bad-debt residual the caller must
///         account for separately (per BAD_DEBT_WATERFALL.md).
rule waterfall_drains_when_overflow(uint256 amount, uint256 junior, uint256 senior) {
    require to_mathint(amount) > to_mathint(junior) + to_mathint(senior);
    uint256 jLoss;
    uint256 sLoss;
    jLoss, sLoss = trancheWaterfall(amount, junior, senior);
    assert jLoss == junior;
    assert sLoss == senior;
}

/// @notice Junior absorbs first: when amount <= junior, senior is untouched.
rule waterfall_junior_absorbs_first(uint256 amount, uint256 junior, uint256 senior) {
    require amount <= junior;
    uint256 jLoss;
    uint256 sLoss;
    jLoss, sLoss = trancheWaterfall(amount, junior, senior);
    assert jLoss == amount;
    assert sLoss == 0;
}

/// @notice Both losses are bounded by their tranche balances regardless
///         of the input amount. Generalizes both branches above.
rule waterfall_per_tranche_cap(uint256 amount, uint256 junior, uint256 senior) {
    uint256 jLoss;
    uint256 sLoss;
    jLoss, sLoss = trancheWaterfall(amount, junior, senior);
    assert jLoss <= junior;
    assert sLoss <= senior;
    assert to_mathint(jLoss) + to_mathint(sLoss) <= to_mathint(amount);
}
