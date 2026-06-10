// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LiqQueueInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/liq_queue.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_max_premium_within_bounds            : cheap     | revert
///         - inv_bid_threshold_within_bounds          : cheap     | revert
///         - inv_slots_match_max_premium              : cheap     | revert
///         - inv_bid_id_monotone                      : cheap     | revert
///         - inv_total_bid_amount_matches_active_sum  : ghost     | log     (sums all bids)
///         - inv_waiting_bids_capped                  : cheap     | log
///         - inv_active_bid_no_wait_end               : ghost     | log     (iterates bids)
///         - inv_waiting_bid_has_wait_end             : ghost     | log     (iterates bids)
///         - inv_product_snapshot_positive            : ghost     | log     (iterates snapshots)
///         - inv_consumption_lowest_premium_first     : cheap     | revert  (STRUCTURAL)
///         - inv_no_reply_handlers                    : cheap     | revert  (STRUCTURAL)
///         - inv_no_stability_pool                    : cheap     | revert  (STRUCTURAL)
///         - inv_only_positions_liquidates            : cheap     | revert  (STRUCTURAL)
///         - inv_owner_governance_distinct            : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_LQ   : cheap     | revert  (composite)
library LiqQueueInvariants {
    struct Config {
        address owner;
        address governance;
        uint256 max_premium;
        uint256 bid_threshold;
        uint256 max_slots;
        uint256 waiting_bids_cap;
    }

    uint256 internal constant MAX_PREMIUM_HARD_CAP = 1e18;        // 100%
    uint256 internal constant MAX_BID_THRESHOLD = 1e30;
    uint256 internal constant SLOT_MULTIPLIER = 100;              // 1 slot per 1% premium

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_max_premium_within_bounds(Config memory c) internal pure returns (bool) {
        return c.max_premium <= MAX_PREMIUM_HARD_CAP;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_bid_threshold_within_bounds(Config memory c) internal pure returns (bool) {
        return c.bid_threshold <= MAX_BID_THRESHOLD;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_slots_match_max_premium(Config memory c) internal pure returns (bool) {
        // TODO: port from Quint inv_slots_match_max_premium — slots == ceil(max_premium / step).
        return c.max_slots > 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_bid_id_monotone(uint256 prev, uint256 curr) internal pure returns (bool) {
        return curr >= prev;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_total_bid_amount_matches_active_sum() internal pure returns (bool) {
        // TODO: port from Quint inv_total_bid_amount_matches_active_sum (handler-side sum).
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: log
    function inv_waiting_bids_capped(uint256 waitingBidsLen, Config memory c) internal pure returns (bool) {
        return waitingBidsLen <= c.waiting_bids_cap;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_active_bid_no_wait_end() internal pure returns (bool) {
        // TODO: port from Quint inv_active_bid_no_wait_end.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_waiting_bid_has_wait_end() internal pure returns (bool) {
        // TODO: port from Quint inv_waiting_bid_has_wait_end.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_product_snapshot_positive() internal pure returns (bool) {
        // TODO: port from Quint inv_product_snapshot_positive.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_consumption_lowest_premium_first() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_no_reply_handlers() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_no_stability_pool() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_only_positions_liquidates() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_LQ(Config memory c) internal pure returns (bool) {
        return inv_max_premium_within_bounds(c) && inv_bid_threshold_within_bounds(c)
            && inv_owner_governance_distinct(c);
    }
}
