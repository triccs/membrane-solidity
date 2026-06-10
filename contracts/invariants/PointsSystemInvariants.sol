// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title PointsSystemInvariants
/// @notice Solidity lifting of `val inv_*` from
///         `specs/quint/shared/points_system.qnt` (Quint).
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_balance_total_eq_sum               : ghost     | log
///         - inv_management_points_constant         : cheap     | revert
///         - inv_owner_governance_distinct          : cheap     | revert
///         - inv_authority_registry_enforced        : structural (witnessed
///           by the per-action `NotXxxSource` reverts in PointsSystem.sol)
library PointsSystemInvariants {
    /// @notice Per Quint `points_system.qnt:104,527` — flat 5_000_000.
    uint256 internal constant MANAGEMENT_POINTS_PER_ACTION = 5_000_000;

    struct Config {
        address owner;
        address governance;
    }

    /// COST: ghost (sums all balances) | FAIL-MODE: log
    /// @notice `totalPointsOutstanding == sum(balances[u])` over all users
    ///         with non-zero balance. Caller passes the snapshot of
    ///         per-user balances tracked by handler invariant runs.
    /// @dev    The Solidity port collapses Quint's `total_points` /
    ///         `claimable_points` split into a single `balances` ledger,
    ///         so the original `inv_user_stats_nonneg` and
    ///         `inv_claimable_le_total` predicates become vacuous (uint256
    ///         is non-negative; only one ledger field exists).
    function inv_balance_total_eq_sum(uint256[] memory userBalances, uint256 totalOutstanding)
        internal
        pure
        returns (bool)
    {
        uint256 sum;
        for (uint256 i = 0; i < userBalances.length; ++i) {
            sum += userBalances[i];
        }
        return sum == totalOutstanding;
    }

    /// COST: cheap (constant) | FAIL-MODE: revert
    /// @notice `points_system.qnt:526-527` — the management-points award
    ///         is a code-level constant, not a config field. This
    ///         predicate compares the value the caller observes against
    ///         the canonical `5_000_000`; mismatches indicate someone
    ///         shadowed the constant.
    function inv_management_points_constant(uint256 declaredValue) internal pure returns (bool) {
        return declaredValue == MANAGEMENT_POINTS_PER_ACTION;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    /// @notice `points_system.qnt:521-523` — owner != governance.
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance && c.owner != address(0) && c.governance != address(0);
    }

    /// COST: cheap (composite) | FAIL-MODE: revert
    /// @notice `points_system.qnt:534-536` — composite "no unilateral
    ///         capital-loss path" predicate. The Solidity port has no
    ///         `total_mbrn_distribution / max` cap (the Rust check is
    ///         commented out), so this collapses to the role-distinct
    ///         predicate alone.
    function inv_no_unilateral_capital_loss_path_PS(Config memory c) internal pure returns (bool) {
        return inv_owner_governance_distinct(c);
    }
}
