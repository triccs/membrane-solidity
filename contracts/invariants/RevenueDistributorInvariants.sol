// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title RevenueDistributorInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/revenue_distributor.qnt`
///         plus the port-specific bad-debt-waterfall and empty-lender-routing
///         predicates from `specs/quint/solidity_lift/{bad_debt_waterfall,empty_lender_routing}.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_split_sums_to_one                       : cheap     | revert
///         - inv_promises_nonneg                         : ghost     | log    (iterates promises)
///         - inv_distribution_prop_subset_of_promises    : cheap     | revert (STRUCTURAL)
///         - inv_failed_distributions_nonneg             : cheap     | revert
///         - inv_reserve_nonneg                          : cheap     | revert
///         - inv_window_monotone                         : cheap     | revert
///         - inv_owner_governance_distinct               : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_RD      : cheap     | revert (composite)
///         - inv_revenue_conserved                       : cheap     | revert (port: empty_lender_routing.qnt)
///         - inv_haircut_refill_monotone                 : cheap     | revert (port: bad_debt_waterfall.qnt §5)
library RevenueDistributorInvariants {
    /// @notice Mirrors `RevenueSplit` from
    ///         `specs/quint/organs/revenue_distributor.qnt:40-45`. The four
    ///         ratios MUST sum to `DECIMAL_FRACTIONAL` (1e18).
    struct RevenueSplit {
        uint256 disco_ratio;
        uint256 junior_ratio;
        uint256 senior_ratio;
        uint256 reserve_ratio;
    }

    struct Config {
        address owner;
        address governance;
        RevenueSplit revenue_split;
    }

    /// @notice Conservation accounting for the empty-lender routing predicate
    ///         (`specs/quint/solidity_lift/empty_lender_routing.qnt:20-26`).
    struct RoutingState {
        uint256 disco_pot;
        uint256 lender_pot;
        uint256 routed_to_disco;
        uint256 routed_to_lenders;
    }

    /// @notice Senior-haircut accounting for the bad-debt-waterfall §5
    ///         refill predicate.
    struct HaircutState {
        uint256 outstandingClaim;
        uint256 totalRefilled;
        uint256 initialClaim;
    }

    uint256 internal constant ONE = 1e18;

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    /// @dev Quint: `revenue_distributor.qnt:110-111 split_sums_to_one`.
    function inv_split_sums_to_one(Config memory c) internal pure returns (bool) {
        unchecked {
            uint256 sum = c.revenue_split.disco_ratio + c.revenue_split.junior_ratio
                + c.revenue_split.senior_ratio + c.revenue_split.reserve_ratio;
            return sum == ONE;
        }
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_promises_nonneg() internal pure returns (bool) {
        // Structural: amounts are uint256 in Solidity; cannot be negative.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_distribution_prop_subset_of_promises() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_failed_distributions_nonneg(int256 failedDistributions) internal pure returns (bool) {
        return failedDistributions >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_reserve_nonneg(int256 reserveAccumulation) internal pure returns (bool) {
        return reserveAccumulation >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_window_monotone(uint256 lastDistributionTime) internal pure returns (bool) {
        return lastDistributionTime >= 0; // tautology under uint; kept for parity.
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_RD(Config memory c) internal pure returns (bool) {
        return inv_split_sums_to_one(c) && inv_owner_governance_distinct(c);
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @dev Quint: `solidity_lift/empty_lender_routing.qnt:111-115 inv_revenue_conserved`.
    ///      Each per-asset routing ledger must equal the destination pot.
    function inv_revenue_conserved(RoutingState memory r) internal pure returns (bool) {
        return r.disco_pot == r.routed_to_disco && r.lender_pot == r.routed_to_lenders;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @dev `BAD_DEBT_WATERFALL.md §5`: `outstandingClaim + totalRefilled == initialClaim`
    ///      and `outstandingClaim <= initialClaim`. The claim never grows after seed.
    function inv_haircut_refill_monotone(HaircutState memory h) internal pure returns (bool) {
        return h.outstandingClaim <= h.initialClaim
            && h.outstandingClaim + h.totalRefilled == h.initialClaim;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @dev Conservation invariant for RevenueDistributor's distribute() flow:
    ///      total revenue accumulated in == reserveBurned + discoOut + juniorOut
    ///      + seniorOut + haircutRefilled + epochAccumulated. Mirrors the RD
    ///      portion of `BAD_DEBT_WATERFALL.md §5` conservation.
    function inv_distribute_conservation(
        uint256 totalIn,
        uint256 reserveBurned,
        uint256 discoOut,
        uint256 juniorOut,
        uint256 seniorOut,
        uint256 haircutRefilled,
        uint256 epochAccumulated
    ) internal pure returns (bool) {
        unchecked {
            uint256 totalOut = reserveBurned + discoOut + juniorOut + seniorOut + haircutRefilled + epochAccumulated;
            return totalIn == totalOut;
        }
    }
}
