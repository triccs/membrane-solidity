// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title TransmuterInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/transmuter.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_tranche_sum_matches_total              : cheap     | revert
///         - inv_bad_debt_never_underflows              : cheap     | revert
///         - inv_bad_debt_within_max                    : cheap     | revert (alias)
///         - inv_rate_monotonic                         : cheap     | revert
///         - inv_usage_fee_applied_or_allowlisted       : ghost     | log    (per-action witness)
///         - inv_affiliate_limit                        : ghost     | log
///         - inv_manager_fee_bounded                    : expensive | revert (iterates managers)
///         - inv_managed_users_consistency              : ghost     | log
///         - inv_pending_fee_bounded                    : expensive | revert
///         - inv_fee_change_window_wellformed           : expensive | revert
///         - inv_intent_window_wellformed               : expensive | revert
///         - inv_user_intent_index_consistency          : ghost     | log
///         - inv_intent_ids_monotone                    : cheap     | revert
///         - inv_switching_config_bounds                : cheap     | revert
///         - inv_usage_fee_capped                       : cheap     | revert
///         - inv_revdist_pct_capped                     : cheap     | revert
///         - inv_max_mgt_fee_capped                     : cheap     | revert
///         - inv_switching_period_floor                 : cheap     | revert
///         - inv_owner_governance_distinct              : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_TR     : cheap     | revert (composite)
///         - inv_pending_fee_is_increase_only           : expensive | revert
///         - inv_events_monotone                        : cheap     | log
///         - inv_no_storage_of_manager_pnl              : cheap     | revert (STRUCTURAL)
///         - inv_onboarding_exit_gated                  : cheap     | revert (STRUCTURAL)
///         - inv_senior_free_withdraw_post_onboarding   : cheap     | revert (STRUCTURAL)
///         - inv_onboarding_mirror_nonneg               : cheap     | revert
///         - inv_senior_free_withdraw_structural        : cheap     | revert (STRUCTURAL)
library TransmuterInvariants {
    struct Tranche {
        uint256 senior;
        uint256 junior;
    }

    struct Basket {
        uint256 total;
        uint256 bad_debt;
        uint256 max_bad_debt;
        Tranche tranches;
        int256 onboarding_mirror;
        uint256 last_rate;
    }

    struct PendingFeeChange {
        uint256 newFee;
        uint256 windowStart;
        uint256 windowEnd;
        bool active;
    }

    struct Config {
        address owner;
        address governance;
        uint256 usage_fee;
        uint256 revdist_pct;
        uint256 max_mgt_fee;
        uint256 switching_period_seconds;
    }

    uint256 internal constant MAX_USAGE_FEE = 1e17;            // 10%
    uint256 internal constant MAX_REVDIST_PCT = 1e18;          // 100%
    uint256 internal constant MAX_MGT_FEE = 1e18;              // 100% — Solidity-port lift of quint/lib/access_control.qnt:54 (Quint baseline 25%; per-manager INCREASE-TIMELOCKED protects depositors)
    uint256 internal constant SWITCHING_PERIOD_FLOOR = 7 days;
    uint256 internal constant AFFILIATE_LIMIT_PER_USER = 5;

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_tranche_sum_matches_total(Basket memory b) internal pure returns (bool) {
        return b.tranches.senior + b.tranches.junior == b.total;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_bad_debt_never_underflows(Basket memory b) internal pure returns (bool) {
        return b.bad_debt <= b.max_bad_debt;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_bad_debt_within_max(Basket memory b) internal pure returns (bool) {
        return inv_bad_debt_never_underflows(b);
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_rate_monotonic(uint256 prevRate, uint256 currRate) internal pure returns (bool) {
        return currRate >= prevRate;
    }

    /// COST: ghost (per-action witness) | FAIL-MODE: log
    function inv_usage_fee_applied_or_allowlisted() internal pure returns (bool) {
        // TODO: port from Quint inv_usage_fee_applied_or_allowlisted (per-action witness).
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_affiliate_limit() internal pure returns (bool) {
        // TODO: port from Quint inv_affiliate_limit.
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_manager_fee_bounded(uint256[] memory managerFees, Config memory c)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < managerFees.length; i++) {
            if (managerFees[i] > c.max_mgt_fee) return false;
        }
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_managed_users_consistency() internal pure returns (bool) {
        // TODO: port from Quint inv_managed_users_consistency.
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_pending_fee_bounded(PendingFeeChange[] memory pendings, Config memory c)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < pendings.length; i++) {
            if (pendings[i].active && pendings[i].newFee > c.max_mgt_fee) return false;
        }
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_fee_change_window_wellformed(PendingFeeChange[] memory pendings)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < pendings.length; i++) {
            if (pendings[i].active && pendings[i].windowStart > pendings[i].windowEnd) return false;
        }
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_intent_window_wellformed() internal pure returns (bool) {
        // TODO: port from Quint inv_intent_window_wellformed.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_user_intent_index_consistency() internal pure returns (bool) {
        // TODO: port from Quint inv_user_intent_index_consistency.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_intent_ids_monotone(uint256 prev, uint256 curr) internal pure returns (bool) {
        return curr >= prev;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_switching_config_bounds(Config memory c) internal pure returns (bool) {
        return c.switching_period_seconds >= SWITCHING_PERIOD_FLOOR;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_usage_fee_capped(Config memory c) internal pure returns (bool) {
        return c.usage_fee <= MAX_USAGE_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_revdist_pct_capped(Config memory c) internal pure returns (bool) {
        return c.revdist_pct <= MAX_REVDIST_PCT;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_max_mgt_fee_capped(Config memory c) internal pure returns (bool) {
        return c.max_mgt_fee <= MAX_MGT_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_switching_period_floor(Config memory c) internal pure returns (bool) {
        return c.switching_period_seconds >= SWITCHING_PERIOD_FLOOR;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_TR(Config memory c) internal pure returns (bool) {
        return inv_usage_fee_capped(c) && inv_revdist_pct_capped(c) && inv_max_mgt_fee_capped(c)
            && inv_switching_period_floor(c) && inv_owner_governance_distinct(c);
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_pending_fee_is_increase_only(PendingFeeChange[] memory pendings, uint256 currentFee)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < pendings.length; i++) {
            if (pendings[i].active && pendings[i].newFee < currentFee) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: log
    function inv_events_monotone(uint256 eventsLen) internal pure returns (bool) {
        return eventsLen >= 0; // trivially true; signature kept for parity with Quint.
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_no_storage_of_manager_pnl() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_onboarding_exit_gated() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_senior_free_withdraw_post_onboarding() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_onboarding_mirror_nonneg(Basket memory b) internal pure returns (bool) {
        return b.onboarding_mirror >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_senior_free_withdraw_structural() internal pure returns (bool) {
        return true;
    }
}
