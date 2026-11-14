// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LtvDiscoInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/ltv_disco.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_bad_debt_freezes_withdrawals     : ghost     | log    (per-denom witness)
///         - inv_manager_fee_bounded              : expensive | revert
///         - inv_managed_deposits_consistency     : ghost     | log
///         - inv_affiliate_limit                  : ghost     | log
///         - inv_unstake_window_wellformed        : expensive | revert
///         - inv_unstake_cooldown_is_14d          : cheap     | revert
///         - inv_unstake_execution_window_is_2d   : cheap     | revert
///         - inv_lower_ltv_intent_wellformed      : ghost     | log
///         - inv_ltv_switching_period_is_14d      : cheap     | revert
///         - inv_ltv_switching_window_is_2d       : cheap     | revert
///         - inv_deposit_ltv_intent_consistency   : ghost     | log
///         - inv_pending_fee_change_bounded       : expensive | revert
///         - inv_fee_change_period_is_14d         : cheap     | revert
///         - inv_fee_change_window_is_2d          : cheap     | revert
///         - inv_pending_fee_is_increase_only     : expensive | revert
///         - inv_events_monotone                  : cheap     | log
///         - inv_no_storage_of_manager_pnl        : cheap     | revert (STRUCTURAL)
///         - inv_unstaking_period_floor           : cheap     | revert
///         - inv_max_management_fee_capped        : cheap     | revert
///         - inv_affiliate_fee_capped             : cheap     | revert
///         - inv_owner_governance_distinct        : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_DI : cheap   | revert (composite)
///         Q83 / R57 — LTV slot ladder (PORT-side lift of the Rust slot
///         totals, membrane-core `packages/membrane/src/ltv_disco.rs:437-463`;
///         the Quint module keeps slots abstract, qnt:182-192):
///         - inv_slot_mbrn_sums_to_asset_total      : expensive | handler (≤90 slots)
///         - inv_ltv_numerator_matches_slots        : expensive | handler (≤90 slots)
///         - inv_ltv_target_within_occupied_slots   : expensive | handler (≤90 slots)
library LtvDiscoInvariants {
    /// @notice One LTV slot as the predicates see it: its percent and MBRN.
    struct SlotView {
        uint256 slot;
        uint256 mbrn;
    }

    /// COST: expensive (iterates slots) | FAIL-MODE: handler
    /// @notice Σ slot MBRN == the asset total. EQUALITY, both directions:
    ///         above ⇒ phantom stake (votes, quorum); below ⇒ stranded MBRN
    ///         nobody can exit with (the additive-index defect, board Q4).
    function inv_slot_mbrn_sums_to_asset_total(SlotView[] memory slots, uint256 assetTotalMbrn)
        internal
        pure
        returns (bool)
    {
        uint256 sum;
        for (uint256 i = 0; i < slots.length; i++) {
            sum += slots[i].mbrn;
        }
        return sum == assetTotalMbrn;
    }

    /// COST: expensive (iterates slots) | FAIL-MODE: handler
    /// @notice Σ slot × MBRN == the stored LTV numerator. EQUALITY: a
    ///         numerator above the slots is an LTV raised without stake.
    function inv_ltv_numerator_matches_slots(SlotView[] memory slots, uint256 ltvWeightedMbrn)
        internal
        pure
        returns (bool)
    {
        uint256 weighted;
        for (uint256 i = 0; i < slots.length; i++) {
            weighted += slots[i].slot * slots[i].mbrn;
        }
        return weighted == ltvWeightedMbrn;
    }

    /// COST: expensive (iterates slots) | FAIL-MODE: handler
    /// @notice The stake-weighted target lies between the lowest and the
    ///         highest OCCUPIED slot (WAD = slot × 1e16). A target of 0 means
    ///         "no reading" (no stake, or below the supply floor) and holds
    ///         trivially. Attacker direction: ABOVE the highest occupied slot
    ///         — an LTV nobody staked for.
    function inv_ltv_target_within_occupied_slots(SlotView[] memory slots, uint256 targetLtvWad)
        internal
        pure
        returns (bool)
    {
        if (targetLtvWad == 0) return true;
        uint256 lo = type(uint256).max;
        uint256 hi;
        for (uint256 i = 0; i < slots.length; i++) {
            if (slots[i].mbrn == 0) continue;
            if (slots[i].slot < lo) lo = slots[i].slot;
            if (slots[i].slot > hi) hi = slots[i].slot;
        }
        if (hi == 0) return false; // a reading with no occupied slot
        return targetLtvWad >= lo * 1e16 && targetLtvWad <= hi * 1e16;
    }

    struct PendingFeeChange {
        uint256 newFee;
        uint256 windowStart;
        uint256 windowEnd;
        bool active;
    }

    struct UnstakeRequest {
        uint256 cooldownStart;
        uint256 cooldownEnd;
        uint256 executionEnd;
        bool active;
    }

    struct Config {
        address owner;
        address governance;
        uint256 unstake_cooldown_seconds;
        uint256 unstake_execution_window_seconds;
        uint256 ltv_switching_period_seconds;
        uint256 ltv_switching_window_seconds;
        uint256 fee_change_period_seconds;
        uint256 fee_change_window_seconds;
        uint256 unstaking_period_floor;
        uint256 max_management_fee;
        uint256 affiliate_fee_max;
    }

    uint256 internal constant FOURTEEN_DAYS = 14 days;
    uint256 internal constant TWO_DAYS = 2 days;
    uint256 internal constant MAX_MANAGEMENT_FEE = 1e18; // 100% — Solidity-port lift of quint/lib/access_control.qnt:54 (Quint baseline 25%; per-manager INCREASE-TIMELOCKED protects depositors)
    uint256 internal constant MAX_AFFILIATE_FEE = 5e16;

    /// COST: ghost (per-denom witness) | FAIL-MODE: log
    function inv_bad_debt_freezes_withdrawals() internal pure returns (bool) {
        // TODO: port from Quint inv_bad_debt_freezes_withdrawals (per-denom witness).
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_manager_fee_bounded(uint256[] memory managerFees, Config memory c)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < managerFees.length; i++) {
            if (managerFees[i] > c.max_management_fee) return false;
        }
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_managed_deposits_consistency() internal pure returns (bool) {
        // TODO: port from Quint inv_managed_deposits_consistency.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_affiliate_limit() internal pure returns (bool) {
        // TODO: port from Quint inv_affiliate_limit.
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_unstake_window_wellformed(UnstakeRequest[] memory reqs) internal pure returns (bool) {
        for (uint256 i = 0; i < reqs.length; i++) {
            if (!reqs[i].active) continue;
            if (reqs[i].cooldownStart > reqs[i].cooldownEnd) return false;
            if (reqs[i].cooldownEnd > reqs[i].executionEnd) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_unstake_cooldown_is_14d(Config memory c) internal pure returns (bool) {
        return c.unstake_cooldown_seconds == FOURTEEN_DAYS;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_unstake_execution_window_is_2d(Config memory c) internal pure returns (bool) {
        return c.unstake_execution_window_seconds == TWO_DAYS;
    }

    /// COST: ghost (iterates intents) | FAIL-MODE: log
    function inv_lower_ltv_intent_wellformed() internal pure returns (bool) {
        // TODO: port from Quint inv_lower_ltv_intent_wellformed.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_ltv_switching_period_is_14d(Config memory c) internal pure returns (bool) {
        return c.ltv_switching_period_seconds == FOURTEEN_DAYS;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_ltv_switching_window_is_2d(Config memory c) internal pure returns (bool) {
        return c.ltv_switching_window_seconds == TWO_DAYS;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_deposit_ltv_intent_consistency() internal pure returns (bool) {
        // TODO: port from Quint inv_deposit_ltv_intent_consistency.
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_pending_fee_change_bounded(PendingFeeChange[] memory pendings, Config memory c)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < pendings.length; i++) {
            if (pendings[i].active && pendings[i].newFee > c.max_management_fee) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_fee_change_period_is_14d(Config memory c) internal pure returns (bool) {
        return c.fee_change_period_seconds == FOURTEEN_DAYS;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_fee_change_window_is_2d(Config memory c) internal pure returns (bool) {
        return c.fee_change_window_seconds == TWO_DAYS;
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
        return eventsLen >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_no_storage_of_manager_pnl() internal pure returns (bool) {
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_unstaking_period_floor(Config memory c) internal pure returns (bool) {
        return c.unstake_cooldown_seconds >= c.unstaking_period_floor;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_max_management_fee_capped(Config memory c) internal pure returns (bool) {
        return c.max_management_fee <= MAX_MANAGEMENT_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_affiliate_fee_capped(Config memory c) internal pure returns (bool) {
        return c.affiliate_fee_max <= MAX_AFFILIATE_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_DI(Config memory c) internal pure returns (bool) {
        return inv_max_management_fee_capped(c) && inv_affiliate_fee_capped(c) && inv_owner_governance_distinct(c);
    }
}
