/*
 * VaultRate.spec
 *
 * Lifts: specs/lean/MembraneSpec/Arithmetic/VTRate.lean
 *   - theorem `roundtrip_le`:
 *       calculateBaseTokens(calculateVaultTokens(x, s, v), s, v) <= x
 *     when totalStaked > 0 and vaultSupply > 0.
 *   - theorem `roundtrip_identity_at_unit_rate`:
 *       round-trip is identity when staked == supply.
 *   - theorem `mint_empty_pool`:
 *       calcVT(x, 0, 0) == x * DEFAULT_VT_PER_BASE.
 *
 * Solidity: contracts/lib/Math.sol :: MembraneMath.calcVT / calcBase
 *
 * Harness: certora/harnesses/MathHarness.sol :: calcVT, calcBase
 *
 * Note: Solidity API names map: (base, vtSupply, vaultBalance) <->
 *       Lean (baseAmount, vaultSupply, totalStaked).
 *       Solidity flips: calcVT uses `base * vtSupply / vaultBalance`,
 *       Lean uses          `vaultSupply * baseAmount / totalStaked`.
 *       The two are equal because mulDiv is commutative in its first
 *       two arguments.
 */

methods {
    function calcVT(uint256 base, uint256 vtSupply, uint256 vaultBalance)
        external returns (uint256) envfree;
    function calcBase(uint256 vt, uint256 vtSupply, uint256 vaultBalance)
        external returns (uint256) envfree;
    function DEFAULT_VT_PER_BASE() external returns (uint256) envfree;
}

/// @notice roundtrip_le: base -> vt -> base never exceeds the input.
///         The bound is the core safety property that prevents value
///         creation through deposit/withdraw cycling.
rule roundtrip_le(uint256 base, uint256 vtSupply, uint256 vaultBalance) {
    require vtSupply > 0;
    require vaultBalance > 0;
    // Bound the inputs to prevent arithmetic overflow in calcVT's
    // intermediate `base * vtSupply` term. mulDiv handles 512-bit
    // intermediates internally, but the harness rule must keep the
    // result within uint256. 2**128 keeps base*vtSupply well under 2**256.
    require base < 2^128;
    require vtSupply < 2^128;
    require vaultBalance < 2^128;
    uint256 vt = calcVT(base, vtSupply, vaultBalance);
    uint256 round = calcBase(vt, vtSupply, vaultBalance);
    assert round <= base;
}

/// @notice roundtrip_identity_at_unit_rate: when supply == balance, the
///         conversion is the identity (modulo floor, which is exact in
///         this case).
rule roundtrip_identity_at_unit_rate(uint256 base, uint256 staked) {
    require staked > 0;
    require base < 2^128;
    require staked < 2^128;
    uint256 vt = calcVT(base, staked, staked);
    uint256 round = calcBase(vt, staked, staked);
    assert round == base;
}

/// @notice mint_empty_pool: the first depositor gets DEFAULT_VT_PER_BASE
///         vault tokens per base unit when both supply and balance are 0.
rule mint_empty_pool(uint256 base) {
    // Bound the input to avoid overflow on `base * 1_000_000`.
    require base < 2^200;
    uint256 vt = calcVT(base, 0, 0);
    uint256 ratio = DEFAULT_VT_PER_BASE();
    assert to_mathint(vt) == to_mathint(base) * to_mathint(ratio);
}

/// @notice Inverse-empty: when vtSupply == 0, calcBase divides by the
///         default ratio. Mirrors the non-empty branch in Lean.
rule burn_empty_supply(uint256 vt, uint256 vaultBalance) {
    uint256 base = calcBase(vt, 0, vaultBalance);
    uint256 ratio = DEFAULT_VT_PER_BASE();
    assert to_mathint(base) == to_mathint(vt) / to_mathint(ratio);
}
