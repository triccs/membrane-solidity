# Membrane Solidity Invariant Test Scaffolds

This directory mirrors the Quint runner scenarios in
`specs/quint/tests/*_test.qnt` (canonical at
`/Users/EBmic/membrane-core/specs/quint/`) into Foundry handler-style
invariant tests. **The Quint spec stays canonical**; the Solidity tests are
empty scaffolds that the port author fills in once the contracts under
`contracts/` exist.

## Layout

Each Quint `module xxx_test` maps to a single `XxxInvariants.t.sol` file
containing:

1. A `XxxHandler` contract — one method per Quint action surface used in any
   `run` block. Bodies are empty; each carries a
   `// TODO: mirror Quint .then() steps` comment.
2. A `XxxInvariants` contract whose `setUp()` mirrors `runInit` (config
   constants are reproduced as `internal constant` fields), exposes the
   handler via `targetContract`, declares an aggregate `safety()` view stub,
   and provides one `invariant_<scenario>()` per Quint `run`. Every body
   asserts `assertTrue(safety());` and is annotated with
   `// TODO: port from Quint <run_name>`.

The eight organs in `cdp_test`, `acquisition_test`, `auction_test`,
`governance_test`, `liquidation_engine_test`, `ltv_disco_test`,
`staking_test`, and `transmuter_test` are each scaffolded.
`flywheel_test.qnt` is documentation only — no scaffold. There are no
`vesting_test.qnt` or `revenue_distributor_test.qnt` files in the canonical
Quint suite, so neither gets a scaffold yet; add them as those organs grow
runner scenarios.

## How to run

Once the Solidity contracts exist and the handlers/safety predicates are
filled in:

```bash
forge test --match-path 'test/invariants/*'
```

Per-organ:

```bash
forge test --match-path 'test/invariants/CdpInvariants.t.sol'
```

The defaults in `foundry.toml` (`runs = 256`, `depth = 50`,
`fail_on_revert = false`) match the Quint runs (`--max-steps=200
--max-samples=10000`) closely enough for parity-style fuzzing while leaving
revert paths to assertion logic, mirroring Quint's negative-scenario
truncation pattern.

## Quint scenario -> Solidity test mapping

### `cdp_test` -> `CdpInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `deposit_borrow_repay` | `invariant_deposit_borrow_repay` |
| `liquidate_insolvent` | `invariant_liquidate_insolvent` |
| `bad_debt_fulfillment` | `invariant_bad_debt_fulfillment` |
| `set_affiliate` | `invariant_set_affiliate` |
| `governance_update_config` | `invariant_governance_update_config` |

### `acquisition_test` -> ~~`AcquisitionInvariants.t.sol`~~ [deleted 2026-10-02 with the Acquisition organ; table kept for history]

| Quint `run` | Solidity invariant |
| --- | --- |
| `happy_path` | `invariant_happy_path` |
| `disco_routing_clawback` | `invariant_disco_routing_clawback` |
| `rate_assurance` | `invariant_rate_assurance` |
| `rate_assurance_mismatch` | `invariant_rate_assurance_mismatch` |

### `auction_test` -> `AuctionInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `fee_auction_swap` | `invariant_fee_auction_swap` |
| `reject_cdt_auction` | `invariant_reject_cdt_auction` |
| `mbrn_sale_lifecycle` | `invariant_mbrn_sale_lifecycle` |
| `buy_supplied_mbrn` | `invariant_buy_supplied_mbrn` |
| `governance_update` | `invariant_governance_update` |

### `governance_test` -> `GovernanceInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `happy_path_pass` | `invariant_happy_path_pass` |
| `pending_align` | `invariant_pending_align` |
| `expedited_extend` | `invariant_expedited_extend` |
| `self_vote_forbidden` | `invariant_self_vote_forbidden` |
| `rejected_remove` | `invariant_rejected_remove` |

### `liquidation_engine_test` -> `LiquidationEngineInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `full_chain_immediate` | `invariant_full_chain_immediate` |
| `below_threshold_timer_start` | `invariant_below_threshold_timer_start` |
| `delay_expired_then_liquidates` | `invariant_delay_expired_then_liquidates` |
| `partial_lq_then_sell_wall` | `invariant_partial_lq_then_sell_wall` |
| `bad_debt_then_auction` | `invariant_bad_debt_then_auction` |

### `ltv_disco_test` -> `LtvDiscoInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `unstake_lifecycle` | `invariant_unstake_lifecycle` |
| `unstake_expires` | `invariant_unstake_expires` |
| `lower_ltv_move_via_intent` | `invariant_lower_ltv_move_via_intent` |
| `manager_fee_asymmetric` | `invariant_manager_fee_asymmetric` |
| `bad_debt_freezes` | `invariant_bad_debt_freezes` |

### `staking_test` -> `StakingInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `stake_unstake_lifecycle` | `invariant_stake_unstake_lifecycle` |
| `gov_lock_blocks_unstake` | `invariant_gov_lock_blocks_unstake` |
| `fee_distribution` | `invariant_fee_distribution` |
| `lock_lifecycle` | `invariant_lock_lifecycle` |
| `restake_reverses` | `invariant_restake_reverses` |

### `transmuter_test` -> `TransmuterInvariants.t.sol`

| Quint `run` | Solidity invariant |
| --- | --- |
| `manager_fee_change_path` | `invariant_manager_fee_change_path` |
| `junior_exit_happy_path` | `invariant_junior_exit_happy_path` |
| `expired_intent_rejected` | `invariant_expired_intent_rejected` |
| `manager_cannot_exit` | `invariant_manager_cannot_exit` |
| `fee_cap_rejected_at_request` | `invariant_fee_cap_rejected_at_request` |

## Invariant catalog (`inv_*` from each organ)

Every `safety()` aggregator in this directory should AND together a Solidity
implementation of every `inv_*` from the corresponding Quint organ. Below is
the canonical list extracted from `specs/quint/organs/*.qnt`.

### `organs/cdp.qnt`

- `inv_position_solvent_before_mint`
- `inv_credit_minted_nonneg`
- `inv_pending_revenue_nonneg`
- `inv_pending_bad_debt_nonneg`
- `inv_max_positions_per_user`
- `inv_affiliate_limit`
- `inv_affiliate_fees_capped`
- `inv_liq_fee_capped`
- `inv_max_ltv_capped`
- `inv_position_debt_at_minimum_or_zero`
- `inv_supply_caps_respected`
- `inv_liquidation_stats_capped`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_CDP`

### `organs/acquisition.qnt`

- `inv_history_capped`
- `inv_window_id_monotone`
- `inv_total_deposits_nonneg`
- `inv_pool_under_max`
- `inv_bump_rate_capped`
- `inv_intent_ratios_well_formed`
- `inv_clawback_window_consistency`
- `inv_first_deposit_starts_timers`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_AQ`

### `organs/auction.qnt`

- `inv_discount_initial_bounded`
- `inv_discount_increase_bounded`
- `inv_timeframe_bounded`
- `inv_twap_bounded`
- `inv_no_cdt_in_fee_auctions`
- `inv_mbrn_sale_allocations_consistent`
- `inv_mbrn_sale_summed_consistent`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_AU`

### `organs/governance.qnt`

- `inv_proposal_count_monotone`
- `inv_pending_below_threshold`
- `inv_active_above_threshold`
- `inv_no_self_voting`
- `inv_executed_no_expired`
- `inv_time_ordering`
- `inv_quorum_threshold_bounded`
- `inv_voting_period_bounded`
- `inv_required_stake_bounded`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_GOV`

### `organs/liquidation_engine.qnt`

- `inv_only_one_in_flight`
- `inv_outcome_well_formed`
- `inv_timer_window_wellformed`
- `inv_stats_capped` — **PROPOSAL D1 divergence:** the Solidity lifting
  (`LiquidationEngineInvariants.inv_stats_capped` + `Config.stats_cap`) was
  deleted with the engine's `_stats` ring. Quint still carries it
  (`liquidation_engine.qnt:805`); the two re-converge whichever way D1 is ruled.
- `inv_liq_fee_capped`
- `inv_liquidation_delay_positive`
- `inv_owner_governance_distinct`
- `inv_fee_cap_safety`
- `inv_chain_complete_structural`
- `inv_no_unilateral_capital_loss_path_LE`

### `organs/ltv_disco.qnt`

- `inv_bad_debt_freezes_withdrawals`
- `inv_manager_fee_bounded`
- `inv_managed_deposits_consistency`
- `inv_affiliate_limit`
- `inv_unstake_window_wellformed`
- `inv_unstake_cooldown_is_14d`
- `inv_unstake_execution_window_is_2d`
- `inv_lower_ltv_intent_wellformed`
- `inv_ltv_switching_period_is_14d`
- `inv_ltv_switching_window_is_2d`
- `inv_deposit_ltv_intent_consistency`
- `inv_pending_fee_change_bounded`
- `inv_fee_change_period_is_14d`
- `inv_fee_change_window_is_2d`
- `inv_pending_fee_is_increase_only`
- `inv_events_monotone`
- `inv_no_storage_of_manager_pnl`
- `inv_unstaking_period_floor`
- `inv_max_management_fee_capped`
- `inv_affiliate_fee_capped`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_DI`

### `organs/staking.qnt`

- `inv_totals_match_staked`
- `inv_min_stake_per_deposit`
- `inv_lock_within_ceiling_inv`
- `inv_unstaking_period_floor`
- `inv_max_commission_capped`
- `inv_delegations_bidirectional`
- `inv_fee_event_rates_nonneg`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_ST`

### `organs/transmuter.qnt`

- `inv_tranche_sum_matches_total`
- `inv_bad_debt_never_underflows`
- `inv_bad_debt_within_max`
- `inv_rate_monotonic`
- `inv_usage_fee_applied_or_allowlisted`
- `inv_affiliate_limit`
- `inv_manager_fee_bounded`
- `inv_managed_users_consistency`
- `inv_pending_fee_bounded`
- `inv_fee_change_window_wellformed`
- `inv_intent_window_wellformed`
- `inv_user_intent_index_consistency`
- `inv_intent_ids_monotone`
- `inv_switching_config_bounds`
- `inv_usage_fee_capped`
- `inv_revdist_pct_capped`
- `inv_max_mgt_fee_capped`
- `inv_switching_period_floor`
- `inv_owner_governance_distinct`
- `inv_no_unilateral_capital_loss_path_TR`
- `inv_pending_fee_is_increase_only`
- `inv_events_monotone`
- `inv_no_storage_of_manager_pnl`
- `inv_onboarding_exit_gated`
- `inv_senior_free_withdraw_post_onboarding`
- `inv_onboarding_mirror_nonneg`
- `inv_senior_free_withdraw_structural`
