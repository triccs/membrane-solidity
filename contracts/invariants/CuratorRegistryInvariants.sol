// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  CuratorRegistryInvariants
/// @notice Cheap runtime predicates for `CuratorRegistry` (curator-layer M1,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md). PORT-ONLY — no Rust
///         analogue, so these are house-style safety predicates rather than a
///         Quint lift.
/// @dev    Per-predicate classification (COST | FAIL-MODE):
///         - inv_bond_conservation          : cheap  | revert  (money path)
///         - inv_owner_governance_distinct  : cheap  | revert
///         - inv_ramp_bounded               : cheap  | revert  (per-vault)
///         - inv_bond_curve_bounded         : cheap  | revert  (per-vault)
///         - inv_cap_monotone               : cheap  | revert  (per-vault)
library CuratorRegistryInvariants {
    uint256 internal constant ONE = 1e18;

    /// @notice The bond is segregated CDT with its own accounting: the CDT the
    ///         contract physically holds must always cover the sum of live
    ///         bonds (donations may push the balance strictly above, never
    ///         below). This is the load-bearing custody invariant — a mutation
    ///         that mis-decrements `totalBonded` on slash/unbond breaks it.
    function inv_bond_conservation(uint256 cdtBalance, uint256 totalBonded) internal pure returns (bool) {
        return cdtBalance >= totalBonded;
    }

    /// @notice Two-role access control (mirrors the house invariant).
    function inv_owner_governance_distinct(address owner, address governance) internal pure returns (bool) {
        return owner != governance;
    }

    /// @notice Reputation clock is always a [0, 1e18] fraction (HP-37c linear
    ///         ramp).
    function inv_ramp_bounded(uint256 ramp) internal pure returns (bool) {
        return ramp <= ONE;
    }

    /// @notice The bond curve is always within [floor, start] (HP-37c: starts
    ///         20% of incremental cap, floors at 5%).
    function inv_bond_curve_bounded(uint256 curve, uint256 floorWad, uint256 startWad)
        internal
        pure
        returns (bool)
    {
        return curve >= floorWad && curve <= startWad;
    }

    /// @notice AUM cap is monotone: never below the bond-free base cap, and
    ///         (weakly) rising in the bond. Callers pass the current cap and
    ///         the base cap.
    function inv_cap_monotone(uint256 cap, uint256 baseCap) internal pure returns (bool) {
        return cap >= baseCap;
    }
}
