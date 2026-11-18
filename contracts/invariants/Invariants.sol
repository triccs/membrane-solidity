// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AcquisitionInvariants} from "./AcquisitionInvariants.sol";
import {AuctionInvariants} from "./AuctionInvariants.sol";
import {CapControllerInvariants} from "./CapControllerInvariants.sol";
import {CdpInvariants} from "./CdpInvariants.sol";
import {CollateralInvariants} from "./CollateralInvariants.sol";
import {DebtInvariants} from "./DebtInvariants.sol";
import {GovernanceInvariants} from "./GovernanceInvariants.sol";
import {LiqQueueInvariants} from "./LiqQueueInvariants.sol";
import {LiquidationEngineInvariants} from "./LiquidationEngineInvariants.sol";
import {LtvDiscoInvariants} from "./LtvDiscoInvariants.sol";
import {RevenueDistributorInvariants} from "./RevenueDistributorInvariants.sol";
import {StakingInvariants} from "./StakingInvariants.sol";
import {TransmuterInvariants} from "./TransmuterInvariants.sol";
import {VestingInvariants} from "./VestingInvariants.sol";

/// @title Invariants
/// @notice Single source of truth aggregator for the Quint-derived invariant
///         catalog. Called by:
///           (a) production contracts at the end of every state-changing
///               function (defense-in-depth runtime check), and
///           (b) Foundry handler `invariant_*()` tests as the safety oracle.
///
/// @dev    The aggregator returns a `bool[] memory failures` indexed by
///         `InvariantId`. A non-zero entry means the predicate failed; the
///         caller decides the policy:
///           - `revert`           — abort the tx (default for `cheap`/`expensive` cap-style invariants)
///           - `circuit-breaker`  — pause the contract via a guardian flag
///           - `log`              — emit and continue (for ghost-only / suspicious-but-not-fatal)
///         See SOLIDITY_PORT_GUIDE.md "Runtime invariant scaffolding" for policy mapping.
library Invariants {
    /// Stable ordering for off-chain tooling (Foundry traces, fork analysers, dashboards).
    /// New invariants MUST be appended; never re-order existing IDs.
    enum InvariantId {
        // --- CDP (14)
        CDP_position_solvent_before_mint,
        CDP_credit_minted_nonneg,
        CDP_pending_revenue_nonneg,
        CDP_pending_bad_debt_nonneg,
        CDP_max_positions_per_user,
        CDP_affiliate_limit,
        CDP_affiliate_fees_capped,
        CDP_liq_fee_capped,
        CDP_max_ltv_capped,
        CDP_position_debt_at_minimum_or_zero,
        CDP_supply_caps_respected,
        CDP_liquidation_stats_capped,
        CDP_owner_governance_distinct,
        CDP_no_unilateral_capital_loss_path,
        // --- Collateral (7)
        COL_max_ltv_bounded,
        COL_max_ltv_hard_cap,
        COL_owner_governance_distinct,
        COL_no_unilateral_capital_loss_path,
        COL_instantiate_assets_bypass_onboarding,
        COL_autonomous_windows_in_future_when_created,
        COL_onboarding_end_immutable,
        // --- Debt (7)
        DBT_accrued_interest_formula,
        DBT_debt_under_cap,
        DBT_interest_rate_capped,
        DBT_borrow_limit_pct_capped,
        DBT_minted_in_window_under_quota,
        DBT_window_wellformed,
        DBT_no_unilateral_capital_loss_path,
        // --- Liquidation Engine (10)
        LE_only_one_in_flight,
        LE_outcome_well_formed,
        LE_timer_window_wellformed,
        LE_stats_capped,
        LE_liq_fee_capped,
        LE_liquidation_delay_positive,
        LE_owner_governance_distinct,
        LE_fee_cap_safety,
        LE_chain_complete_structural,
        LE_no_unilateral_capital_loss_path,
        // --- Liq Queue (15)
        LQ_max_premium_within_bounds,
        LQ_bid_threshold_within_bounds,
        LQ_slots_match_max_premium,
        LQ_bid_id_monotone,
        LQ_total_bid_amount_matches_active_sum,
        LQ_waiting_bids_capped,
        LQ_active_bid_no_wait_end,
        LQ_waiting_bid_has_wait_end,
        LQ_product_snapshot_positive,
        LQ_consumption_lowest_premium_first,
        LQ_no_reply_handlers,
        LQ_no_stability_pool,
        LQ_only_positions_liquidates,
        LQ_owner_governance_distinct,
        LQ_no_unilateral_capital_loss_path,
        // --- Transmuter (27)
        TR_tranche_sum_matches_total,
        TR_bad_debt_never_underflows,
        TR_bad_debt_within_max,
        TR_rate_monotonic,
        TR_usage_fee_applied_or_allowlisted,
        TR_affiliate_limit,
        TR_manager_fee_bounded,
        TR_managed_users_consistency,
        TR_pending_fee_bounded,
        TR_fee_change_window_wellformed,
        TR_intent_window_wellformed,
        TR_user_intent_index_consistency,
        TR_intent_ids_monotone,
        TR_switching_config_bounds,
        TR_usage_fee_capped,
        TR_revdist_pct_capped,
        TR_max_mgt_fee_capped,
        TR_switching_period_floor,
        TR_owner_governance_distinct,
        TR_no_unilateral_capital_loss_path,
        TR_pending_fee_is_increase_only,
        TR_events_monotone,
        TR_no_storage_of_manager_pnl,
        TR_onboarding_exit_gated,
        TR_senior_free_withdraw_post_onboarding,
        TR_onboarding_mirror_nonneg,
        TR_senior_free_withdraw_structural,
        // --- LTV Disco (22)
        DI_bad_debt_freezes_withdrawals,
        DI_manager_fee_bounded,
        DI_managed_deposits_consistency,
        DI_affiliate_limit,
        DI_unstake_window_wellformed,
        DI_unstake_cooldown_is_14d,
        DI_unstake_execution_window_is_2d,
        DI_lower_ltv_intent_wellformed,
        DI_ltv_switching_period_is_14d,
        DI_ltv_switching_window_is_2d,
        DI_deposit_ltv_intent_consistency,
        DI_pending_fee_change_bounded,
        DI_fee_change_period_is_14d,
        DI_fee_change_window_is_2d,
        DI_pending_fee_is_increase_only,
        DI_events_monotone,
        DI_no_storage_of_manager_pnl,
        DI_unstaking_period_floor,
        DI_max_management_fee_capped,
        DI_affiliate_fee_capped,
        DI_owner_governance_distinct,
        DI_no_unilateral_capital_loss_path,
        // --- Acquisition (10)
        AQ_history_capped,
        AQ_window_id_monotone,
        AQ_total_deposits_nonneg,
        AQ_pool_under_max,
        AQ_bump_rate_capped,
        AQ_intent_ratios_well_formed,
        AQ_clawback_window_consistency,
        AQ_first_deposit_starts_timers,
        AQ_owner_governance_distinct,
        AQ_no_unilateral_capital_loss_path,
        // --- Governance (11)
        GOV_proposal_count_monotone,
        GOV_pending_below_threshold,
        GOV_active_above_threshold,
        GOV_no_self_voting,
        GOV_executed_no_expired,
        GOV_time_ordering,
        GOV_quorum_threshold_bounded,
        GOV_voting_period_bounded,
        GOV_required_stake_bounded,
        GOV_owner_governance_distinct,
        GOV_no_unilateral_capital_loss_path,
        // --- Staking (9)
        ST_totals_match_staked,
        ST_min_stake_per_deposit,
        ST_lock_within_ceiling_inv,
        ST_unstaking_period_floor,
        ST_max_commission_capped,
        ST_delegations_bidirectional,
        ST_fee_event_rates_nonneg,
        ST_owner_governance_distinct,
        ST_no_unilateral_capital_loss_path,
        // --- Vesting (6)
        VS_total_allocation_under_cap,
        VS_amount_withdrawn_under_amount,
        VS_schedule_withdrawn_under_total,
        VS_transmutation_balance,
        VS_owner_governance_distinct,
        VS_no_unilateral_capital_loss_path,
        // --- Revenue Distributor (8)
        RD_split_sums_to_one,
        RD_promises_nonneg,
        RD_distribution_prop_subset_of_promises,
        RD_failed_distributions_nonneg,
        RD_reserve_nonneg,
        RD_window_monotone,
        RD_owner_governance_distinct,
        RD_no_unilateral_capital_loss_path,
        // --- Auction (9)
        AU_discount_initial_bounded,
        AU_discount_increase_bounded,
        AU_timeframe_bounded,
        AU_twap_bounded,
        AU_no_cdt_in_fee_auctions,
        AU_mbrn_sale_allocations_consistent,
        AU_mbrn_sale_summed_consistent,
        AU_owner_governance_distinct,
        AU_no_unilateral_capital_loss_path,
        // --- CapController (8)
        CC_cap_monotone_ratchet,
        CC_cap_bounded_by_one,
        CC_cumulative_monotone,
        CC_observation_timestamps_monotone,
        CC_count_bounded_by_ring_size,
        CC_weekly_cap_respected,
        CC_cap_zero_before_activation,
        CC_anti_depeg_floor,
        // --- CDP floating debt + fixed-rate hook, board Q85 / R58 (5).
        //     APPENDED 2026-11-13; these are CDP predicates, placed here
        //     because ids are append-only (the CDP block above is never
        //     re-ordered).
        CDP_rate_index_integrates_published_rate,
        CDP_floating_rate_bounded,
        CDP_floating_segments_single,
        CDP_interest_ledger_conserved,
        CDP_fixed_excess_bounded,
        // --- LiqQueue, Q68 (appended 2026-11-12; port-only, solidity_lift/lq_work_cap.qnt)
        LQ_walk_work_bounded,
        LQ_slot_mask_covers_records,
        LQ_premium_grid_monotone,
        LQ_slot_priced_by_premium,
        // --- LTV Disco slots (3) — Q83 / R57, APPENDED (ids above unchanged)
        DI_slot_mbrn_sums_to_asset_total,
        DI_ltv_numerator_matches_slots,
        DI_ltv_target_within_occupied_slots,
        // --- Sentinel (must remain last)
        _SENTINEL_END
    }

    /// Number of organ-level invariants lifted from Quint. Composition-level
    /// invariants live in handler tests, not in this enum.
    function invariantCount() internal pure returns (uint256) {
        return uint256(InvariantId._SENTINEL_END);
    }

    /// @notice Returns a freshly allocated `bool[]` indexed by `InvariantId`.
    ///         `true` at index `i` means invariant `i` FAILED; `false` means it held
    ///         (or was a ghost-only invariant skipped at runtime — see classifier).
    /// @dev    The runtime caller is responsible for evaluating each predicate it
    ///         can afford against the contract's actual state — this aggregator
    ///         deliberately accepts no parameters because organ state shapes vary.
    ///         Concrete contracts should provide thin wrappers, e.g.
    ///         `function _checkAll() internal view returns (bool[] memory) { ... }`
    ///         that pulls storage and calls each library predicate.
    function _checkAll() internal pure returns (bool[] memory failures) {
        failures = new bool[](invariantCount());
        // Default: no failure. Concrete callers populate by invoking the per-organ
        // libraries with their own state. See the test wiring in
        // /test/invariants/*.t.sol for the canonical pattern.
    }

    /// @notice Mark a single invariant as failed in the failures array.
    function _markFailed(bool[] memory failures, InvariantId id) internal pure {
        failures[uint256(id)] = true;
    }

    /// @notice True iff every entry of the failures array is `false`.
    function _allHeld(bool[] memory failures) internal pure returns (bool) {
        uint256 n = failures.length;
        for (uint256 i = 0; i < n; i++) {
            if (failures[i]) return false;
        }
        return true;
    }
}
