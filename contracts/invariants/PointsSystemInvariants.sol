// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title PointsSystemInvariants
/// @notice Invariant predicates for the epoch-budgeted PointsSystem
///         (2026-08-19 rework: weight-accrual pro-rata against a fixed
///         100k-MBRN/month pie, owner-gated surface deleted).
/// @dev    The pre-rework predicates died with the state they guarded:
///         - inv_balance_total_eq_sum        → `balances` ledger deleted;
///           its successor is inv_class_weight_eq_sum over epoch weights.
///         - inv_management_points_constant  → the flat 5_000_000 award is
///           superseded by value-moved weighting (owner ruling).
///         - inv_owner_governance_distinct   → the contract has no owner
///           and no governance at all.
///         Per-invariant classification (COST | FAIL-MODE):
///         - inv_class_weight_eq_sum   : ghost | log
///         - inv_claimed_le_budget     : cheap | revert
///         - inv_claim_le_pro_rata     : cheap | revert
library PointsSystemInvariants {
    /// @notice Mirror of `PointsSystem.CLASS_BUDGET` (100_000e18 / 3).
    ///         Kept as a lib-level constant so a shadowed budget in the
    ///         contract is caught by comparison, same trick as the old
    ///         management-points-constant guard.
    uint256 internal constant CLASS_BUDGET = uint256(100_000e18) / 3;

    /// COST: ghost (sums tracked users) | FAIL-MODE: log
    /// @notice For one (epoch, class): `classWeight == sum(userWeight[u])`
    ///         over all users the handler has seen — BEFORE any claims in
    ///         that epoch (claims zero user weight without touching
    ///         classWeight, deliberately, so the pro-rata denominator
    ///         stays fixed).
    function inv_class_weight_eq_sum(uint256[] memory trackedUserWeights, uint256 classWeightTotal)
        internal
        pure
        returns (bool)
    {
        uint256 sum;
        for (uint256 i = 0; i < trackedUserWeights.length; ++i) {
            sum += trackedUserWeights[i];
        }
        return sum == classWeightTotal;
    }

    /// COST: cheap (1 SLOAD) | FAIL-MODE: revert
    /// @notice The supply-cap invariant the old port dropped, now enforced
    ///         structurally by the claim formula: total MBRN minted for one
    ///         (epoch, class) can never exceed the class budget.
    function inv_claimed_le_budget(uint256 classClaimed) internal pure returns (bool) {
        return classClaimed <= CLASS_BUDGET;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @notice A single claim never exceeds its exact pro-rata share:
    ///         `amount == floor(CLASS_BUDGET * w / W)` with `w <= W`.
    function inv_claim_le_pro_rata(uint256 amount, uint256 w, uint256 total)
        internal
        pure
        returns (bool)
    {
        if (w > total || total == 0) return false;
        return amount == (CLASS_BUDGET * w) / total;
    }
}
