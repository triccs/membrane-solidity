# SPEC_MAP

Invariant → Rust source index. Every row pins a Quint invariant (or Lean theorem) to the specific Rust file and line range it mirrors, plus the commit hash the spec was last synchronized against.

When code in the referenced lines changes, the corresponding spec must be updated in the same PR and the `Last synced commit` column bumped.

`c87c2ff70035603998fdb9d7d77d07b68339d8df` means the row was authored before the first sync pass; set it to the current `HEAD` once the organ's Quint module is reviewed end-to-end.

## Transmuter (`quint/organs/transmuter.qnt`)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| TR.inv_tranche_sum_matches_total | organs/transmuter.qnt:inv_tranche_sum_matches_total | contracts/transmuter/src/state.rs:16,22; packages/membrane/src/transmuter.rs:18-23 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `TOTAL_TRANCHE_STAKED` == Σ `TrancheState.total_staked`. |
| TR.inv_bad_debt_never_underflows | organs/transmuter.qnt:inv_bad_debt_never_underflows | contracts/transmuter/src/contract.rs:827,859-872 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | AssignBadDebt must not drive `total_staked` below zero; waterfall: junior absorbs first, senior takes remainder. |
| TR.inv_bad_debt_within_max | organs/transmuter.qnt:inv_bad_debt_within_max | contracts/transmuter/src/contract.rs:845-850; src/error.rs:48-49 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `AssignBadDebt.amount <= junior.total_staked + senior.total_staked`. |
| TR.inv_rate_monotonic | organs/transmuter.qnt:inv_rate_monotonic | contracts/transmuter/src/contract.rs:898-933; src/error.rs:51-52 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-tranche: `post_rate >= pre_rate` at `RateAssurance` self-call. |
| TR.inv_cdt_paired_swap_restriction | organs/transmuter.qnt:inv_cdt_paired_swap_restriction | contracts/transmuter/src/contract.rs:937-1030 (CDT→paired branch 959-964); src/error.rs:33-34 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CDT→paired_asset Transmute callable only by CDP or self. |
| TR.inv_exit_user_is_sender | organs/transmuter.qnt:inv_exit_user_is_sender | contracts/transmuter/src/contract.rs:525-528,550 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `ExitVault.user` override only for `sender == contract` or `sender == acquisition_contract`. |
| TR.inv_repay_auth | organs/transmuter.qnt:inv_repay_auth | contracts/transmuter/src/contract.rs:1156-1159 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `RepayUserDebt.sender ∈ {user_info.position_owner, cdp_contract}`. |
| TR.inv_transfer_ownership_auth | organs/transmuter.qnt:inv_transfer_ownership_auth | contracts/transmuter/src/contract.rs:1238-1244 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `TransferDepositOwnership` callable only by `acquisition_contract`. |
| TR.inv_usage_fee_applied_or_allowlisted | organs/transmuter.qnt:inv_usage_fee_applied_or_allowlisted | contracts/transmuter/src/contract.rs:972-995 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Non-allowlisted senders pay `usage_fee * input`; documented utilization threshold unused. |
| TR.inv_deposit_alignment | organs/transmuter.qnt:inv_deposit_alignment | contracts/transmuter/src/contract.rs:1744-1792 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | New CDT ratio within leeway of target, or moving toward target. |
| TR.inv_affiliate_limit | organs/transmuter.qnt:inv_affiliate_limit | contracts/transmuter/src/state.rs:44-45; contract.rs:1307,1321 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-user affiliate list size ≤ `AFFILIATE_LIMIT = 10`. |
| TR.inv_volume_history_capped | organs/transmuter.qnt:inv_volume_history_capped | contracts/transmuter/src/state.rs:130-148 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Volume history capped at `config.volume_history_cap`. |
| TR.inv_transmute_history_capped | organs/transmuter.qnt:inv_transmute_history_capped | contracts/transmuter/src/state.rs:110-128 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Transmute history capped at `config.swap_history_cap`. |
| TR.inv_rate_history_capped | organs/transmuter.qnt:inv_rate_history_capped | contracts/transmuter/src/state.rs:175-193 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Rate history capped at 365 entries, 24h rate-limited. |

#### Transmuter — Solidity port-parity (`TRP.port.*`, P-19 composition model)

Design intent (user-confirmed 2026-07-02): tranche capital IS the swap
inventory; only `seniorRefillEscrow` is reserved from swaps. Composition is
steered by the deposit-alignment gate. Rust's `swap_pool_cdt` deliberately
not ported. See `audit/M1-Cdp-Transmuter-reaudit.md` B-2/B-11 DISPOSITION.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| TRP.port.deposit_alignment | mirrors TR.inv_deposit_alignment (Rust contract.rs:1744-1793) | contracts/Transmuter.sol:1330-1344 | `<pending-init-sync>` | `enterVault` STEP 4c: admitted deposits keep the CDT ratio within `compositionLeeway` of the effective target (floored by `deployedPairedAsset/total`) or move toward it; else `DepositMisaligned`. PORT NOTE: gate off while `compositionLeeway == 0`. Tests: `test_alignment_*` (test/Transmuter.t.sol). |
| TRP.port.escrow_only_swap_bound | port-only (design intent) | contracts/Transmuter.sol:1818-1865 | `<pending-init-sync>` | paired→CDT swap reserves `seniorRefillEscrow` ONLY (`cdtAvail = cdtBal − escrow`); tranche stake is swappable. Tests: `test_transmute_swapsAgainstTrancheCapital`, `test_transmute_seniorEscrowNeverSwappable`. |
| TRP.port.escrow_only_exit_preference | port-only (design intent) | contracts/Transmuter.sol:1636-1657 | `<pending-init-sync>` | `WithdrawAs.CDT` exit preference uses the same escrow-only bound. |
| TRP.port.composition_ratios_capped | port-only | contracts/Transmuter.sol:3000-3009 | `<pending-init-sync>` | `setCompositionTarget` (owner, operational-class): both fields ≤ 1e18 else `RatioAboveOne`. Test: `test_setCompositionTarget_authAndBounds`. |
| TRP.port.sacrifice_settlement | port-only, no Rust analogue (owner design 2026-08-20) | contracts/Transmuter.sol:2073-2163 (`settleSacrifice`/`_settleSacrifice`), touch points at :1394, :1547, :2401, :2690, :2894-2895, :3009/:3016 | `<pending-init-sync>` | CONTINUOUS fee-sacrifice settlement (not exit-only — owner: "the haircut has to be on fee gain otherwise the other users don't get boosted yields if they leave first"). Burns VT worth `r · realized` at the current rate WITHOUT touching `total_staked`, so the per-share rate rises immediately for every remaining staker; awards the FULL `realized` as `Lender`-class points to the depositor ONLY (no affiliate leg — sacrifice settlements never route through `_awardRealized`'s affiliate bundle); re-anchors `costBasis` to the post-burn stake value. Runs at 6 touch points (`enterVault`, `exitVault`, `drawForLiquidation`, `repayUserDebt`, `transferDepositOwnership` both sides, `requestTrancheUpdate` both sides) plus the permissionless `settleSacrifice(user,asset,junior)` poke. Full spec: `specs/verbose/02-tranche-disco-revenue.md` §3.3ter; election spec: `specs/verbose/03-auxiliary-economic.md` §6.4bis. |
| TRP.port.sacrifice_full_exit_clamp | port-only (owner design 2026-08-20) | contracts/Transmuter.sol:1563-1575 | `<pending-init-sync>` | `exitVault`: a `vtExit` request sized to the PRE-settlement balance that now exceeds the POST-settlement balance (because `_settleSacrifice` burned shares earlier in the same call) is clamped to the remainder rather than reverted — "exit everything I have left." A request above even the pre-settlement balance still reverts `InsufficientShares`; `r == 0` users see bit-identical behavior. `requestTrancheUpdate` deliberately has NO equivalent clamp (`:3003-3009`) — clamping a stale remove-side amount would break the net-zero `Σ add == Σ remove` check, so it reverts instead and documents `settleSacrifice` as the workaround. |

### Transmuter manager subsystem — DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23)

**DELETED** — all per-user management consolidates into wrapper-vault
families; the per-user manager machinery is DELETED from the base organs.
The entire invariant group below is void: `TR.inv_manager_fee_bounded`,
`TR.inv_manager_cannot_exit`, `TR.inv_manager_update_is_net_zero`,
`TR.inv_manager_fee_only_from_yield`, `TR.inv_manager_reassign_requires_user`,
`TR.inv_managed_users_consistency`, `TR.inv_fee_cleanup_requires_empty`.
The `transmuterManager` / `transmuterManagerFee` / `managedUsers` /
`managedUserCount` state and the `setTransmuterManager` /
`ClearTransmuterManagerFee` handlers no longer exist. **No-dormant-flows
resolution:** `transmuterManagerFee` was a DEAD fee (declared but NEVER
charged), so its removal also resolves the standing no-dormant-flows
violation. `requestTrancheUpdate` is now user-only (`NotIntentOwner`).
The `Config.max_management_fee` field is retained but inert (no live reader)
post-§6.

### Transmuter switching-period (NEW)

14-day request + 2-day permissionless execution window pattern for junior exits, junior→senior moves, and removing assets. (The former "and manager-fee changes" clause is DELETED — per-user manager machinery removed per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23.) Grounded in NEW Rust handlers (to be added).

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| TR.inv_switching_config_bounds | organs/transmuter.qnt:inv_switching_config_bounds | packages/membrane/src/transmuter.rs:NEW (Config.switching_period, switching_execution_window); default 14d + 2d | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Both > 0. |
| TR.inv_intent_window_wellformed | organs/transmuter.qnt:inv_intent_window_wellformed | contracts/transmuter/src/contract.rs:NEW (RequestSwitch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | unlock = created + period; expire = unlock + window. |
| TR.inv_user_intent_index_consistency | organs/transmuter.qnt:inv_user_intent_index_consistency | contracts/transmuter/src/state.rs:NEW (SWITCHING_INTENTS, USER_SWITCHING_INTENTS) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bidirectional user↔intent index. |
| TR.inv_intent_ids_monotone | organs/transmuter.qnt:inv_intent_ids_monotone | contracts/transmuter/src/state.rs:NEW (NEXT_INTENT_ID monotone) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Generated IDs strictly increase. |
| TR.inv_junior_exit_requires_intent | organs/transmuter.qnt:ExitVault precondition (`all_juniors_covered`) | contracts/transmuter/src/contract.rs:NEW (ExitVault junior-gate branch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Junior tranche_withdrawals require a READY JuniorExit or RemoveAsset intent. |
| TR.inv_senior_free_withdraw_structural | organs/transmuter.qnt:inv_senior_free_withdraw_structural | contracts/transmuter/src/contract.rs:NEW (ExitVault senior branch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Senior-only `tranche_withdrawals` bypass the intent gate. |
| TR.inv_permissionless_execution | organs/transmuter.qnt:ExecuteSwitch (any sender; window-gated) | contracts/transmuter/src/contract.rs:NEW (ExecuteSwitch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | No auth check on sender; only `intent_is_ready` guard. |
| TR.inv_intents_expire_after_window | organs/transmuter.qnt:PruneExpiredIntents | contracts/transmuter/src/contract.rs:NEW (PruneExpiredIntents) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Intents past expire_time yield no execution; GC is safe. |
| ~~TR.inv_pending_fee_bounded~~ | ~~inv_pending_fee_bounded~~ | ~~RequestManagerFeeChange~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — manager-fee-change flow removed (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). |
| ~~TR.inv_fee_change_window_wellformed~~ | ~~inv_fee_change_window_wellformed~~ | ~~RequestManagerFeeChange / ExecuteManagerFeeChange~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — manager-fee-change flow removed (§6, RULED 2026-08-23). |

## LTV Disco (`quint/organs/ltv_disco.qnt`)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| DI.inv_slot_weight_sum_one | organs/ltv_disco.qnt:inv_slot_weight_sum_one | contracts/ltv_disco/src/execute.rs (calculate_slot_weights); docs/README.md:121-127 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Normalized weights sum to 1. |
| DI.inv_slot_weight_riskiest_largest | organs/ltv_disco.qnt:inv_slot_weight_riskiest_largest | contracts/ltv_disco/src/execute.rs (calculate_slot_weights) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Slot with `deposits_above=0` has largest raw weight. Proved in Lean (`IsqrtMonotone`). |
| DI.inv_bad_debt_slashing_order | organs/ltv_disco.qnt:inv_bad_debt_slashing_order | contracts/ltv_disco/src/execute.rs (SendMBRNForSale) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Slots iterated descending by LTV; highest slashed first. |
| DI.inv_bad_debt_freezes_withdrawals | organs/ltv_disco.qnt:inv_bad_debt_freezes_withdrawals | contracts/ltv_disco/src/state.rs:35 (PENDING_BAD_DEBT); execute.rs (RequestUnstake check) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | RequestUnstake reverts if `PENDING_BAD_DEBT[asset] > 0`. |
| DI.inv_unstake_cooldown_elapsed | organs/ltv_disco.qnt:inv_unstake_cooldown_elapsed | contracts/ltv_disco/src/execute.rs (CompleteUnstake) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `block_time >= request.unlock_time` required. |
| ~~DI.inv_manager_fee_bounded~~ | ~~inv_manager_fee_bounded~~ | ~~execute.rs:2156-2165~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — per-user manager machinery removed (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). `maxManagementFee` config retained but inert. |
| ~~DI.inv_manager_cannot_withdraw~~ | ~~inv_manager_cannot_withdraw~~ | ~~(RequestUnstake/CompleteUnstake auth)~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — no `manager` sender concept remains (§6, RULED 2026-08-23). |
| ~~DI.inv_managed_deposits_consistency~~ | ~~inv_managed_deposits_consistency~~ | ~~state.rs:84-130~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — `_managedDepositKeys` / `BackingDeposit.manager` removed (§6, RULED 2026-08-23). |
| DI.inv_rate_assurance_per_slot | organs/ltv_disco.qnt:inv_rate_assurance_per_slot | contracts/ltv_disco/src/state.rs:33; execute.rs (RateAssurance) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `base_tokens_per_trillion_vt` never decreases during a single operation. |
| DI.inv_revenue_event_ordering | organs/ltv_disco.qnt:inv_revenue_event_ordering | contracts/ltv_disco/src/execute.rs (claim_revenue_for_deposit loop filters `timestamp > deposit.last_claimed`) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Revenue events consumed strictly in order. |
| DI.inv_compound_reply_routed | organs/ltv_disco.qnt:inv_compound_reply_routed | contracts/ltv_disco/src/reply.rs (COMPOUND_SWAP_REPLY_ID=3) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply payload deposit_contributions sums preserved across swap. |
| DI.inv_affiliate_limit | organs/ltv_disco.qnt:inv_affiliate_limit | contracts/ltv_disco/src/state.rs:67-68 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `AFFILIATE_LIMIT = 10`. |
| DI.inv_all_caps_respected | organs/ltv_disco.qnt:inv_all_caps_respected | contracts/ltv_disco/src/state.rs:30,43,52,55,77-78 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Revenue tracking (100), lifetime revenue (100), TVL (100), deposits (100). (The former "manager performance (100)" cap is DELETED — per-user manager machinery removed per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23.) |

### LTV Disco switching-period / unstaking (NEW)

14-day unstaking + 2-day permissionless-execute window. Lower-LTV moves require a separate 14-day intent the querier honors for bad-debt waterfall calculations. (The former "Manager-fee changes go through the same 14d + 2d window" clause is DELETED — per-user manager machinery removed per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23.)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| DI.inv_unstake_cooldown_is_14d | organs/ltv_disco.qnt:inv_unstake_cooldown_is_14d | packages/membrane/src/ltv_disco.rs:Config.unstaking_period; contracts/ltv_disco/src/execute.rs (RequestUnstake) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Previous default 2d → 14d per spec. |
| DI.inv_unstake_execution_window_is_2d | organs/ltv_disco.qnt:inv_unstake_execution_window_is_2d | contracts/ltv_disco/src/execute.rs:NEW (CompleteUnstake window guard) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CompleteUnstake permissionless only inside window; past expire_time, resets. |
| DI.inv_unstake_window_wellformed | organs/ltv_disco.qnt:inv_unstake_window_wellformed | contracts/ltv_disco/src/state.rs:NEW (UnstakeRequest.created_at/unlock_time/expire_time) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Windows derived from config. |
| DI.inv_ltv_switching_period_is_14d | organs/ltv_disco.qnt:inv_ltv_switching_period_is_14d | packages/membrane/src/ltv_disco.rs:Config.ltv_switching_period:NEW | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Lower-LTV moves only. Higher-LTV immediate. |
| DI.inv_ltv_switching_window_is_2d | organs/ltv_disco.qnt:inv_ltv_switching_window_is_2d | packages/membrane/src/ltv_disco.rs:Config.ltv_switching_execution_window:NEW | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 2-day permissionless exec. |
| DI.inv_lower_ltv_intent_wellformed | organs/ltv_disco.qnt:inv_lower_ltv_intent_wellformed | contracts/ltv_disco/src/state.rs:NEW (LOWER_LTV_INTENTS) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Windows derived from config. |
| DI.inv_deposit_ltv_intent_consistency | organs/ltv_disco.qnt:inv_deposit_ltv_intent_consistency | contracts/ltv_disco/src/state.rs:NEW (DEPOSIT_LTV_INTENT index) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bidirectional deposit_key ↔ intent id. |
| DI.inv_querier_uses_pre_intent_slot | organs/ltv_disco.qnt:querier_current_ltv (pure helper) | contracts/ltv_disco/src/query.rs:NEW (QueueAverageLTV reads pre-intent slot); contracts/cdp/src/ consumes | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bad-debt waterfall stays at original (higher) slot until ExecuteLowerLTVMove fires. |
| ~~DI.inv_pending_fee_change_bounded~~ | ~~inv_pending_fee_change_bounded~~ | ~~RequestManagerFeeChange~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — manager-fee-change flow removed (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). |
| DI.inv_fee_change_period_is_14d | organs/ltv_disco.qnt:inv_fee_change_period_is_14d | packages/membrane/src/ltv_disco.rs:Config.manager_fee_change_period | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Config field `managerFeeChangePeriod` retained but inert (no live reader) post-§6** — the direct SetManagerFee it replaced, and the fee-change flow that read it, are DELETED (§6, RULED 2026-08-23). |
| DI.inv_fee_change_window_is_2d | organs/ltv_disco.qnt:inv_fee_change_window_is_2d | packages/membrane/src/ltv_disco.rs:Config.manager_fee_change_execution_window | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Config field `managerFeeChangeExecutionWindow` retained but inert (no live reader) post-§6** — the ExecuteManagerFeeChange flow is DELETED (§6, RULED 2026-08-23). |

### Manager P&L event schema — DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23)

**DELETED** — all per-user management consolidates into wrapper-vault
families; the per-user manager machinery is DELETED from the base organs.
The manager P&L event schema (`MGR.inv_no_storage_of_manager_pnl`,
`MGR.inv_pending_fee_is_increase_only`, `MGR.ev_ManagerBadDebtAbsorbed`,
`MGR.ev_ManagerFeeEarned`, `MGR.ev_ManagerUserAdded/Removed`,
`MGR.ev_ManagerFeeRequestCreated/Changed/Cancelled`) is void — there is no
manager binding, manager fee, or manager-fee-change flow to emit for.
The switching-intent audit-trail row below SURVIVES (it is not manager-scoped):

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| MGR.inv_events_monotone | organs/{transmuter,ltv_disco}.qnt:inv_events_monotone | — | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Model-level invariant: events list is append-only (applies to the surviving switch-intent events). |
| MGR.ev_SwitchIntentCreated / Executed / Cancelled / Expired | types.qnt::Ev_SwitchIntent* | contracts/{transmuter,ltv_disco}/src/contract.rs:NEW (Request/Execute/Cancel/Prune for switching intents, lower-LTV intents, unstake requests) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Full audit trail for the 14d+2d intent flows. |

### Acquisition bypass (NEW)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AQ.inv_transmuter_exit_acq_bypass | organs/transmuter.qnt:ExitVault junior-intent gate | contracts/transmuter/src/contract.rs:525-528,550 (existing) + NEW `is_acquisition` bypass branch | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Acquisition-contract caller skips the junior-exit intent gate. |
| AQ.inv_disco_acquisition_unstake_bypass | organs/ltv_disco.qnt:AcquisitionUnstake | contracts/ltv_disco/src/execute.rs:NEW (AcquisitionUnstake) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Direct unstake by acquisition-owner address, no cooldown; still blocked during active bad-debt freeze. |

### Capital-loss access control (NEW — Amendment 4)

Top-level invariant: **no singular access-control path can result in user capital loss**. Full enumeration of dangerous actions and their required mitigations is in [`specs/CAPITAL_LOSS_SURFACE.md`](CAPITAL_LOSS_SURFACE.md). Each per-organ row below is a structural witness that a Category-A or B action is gated by Timelock (TL), Governance (GOV), Hard Cap (CAP), or Window (WIN).

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AC.inv_no_unilateral_capital_loss_path | compositions/membrane.qnt:inv_no_unilateral_capital_loss_path | (Conjunction of per-organ rows below) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Top-level meta-invariant. |
| AC.MAX_LTV_HARD_CAP=90% | lib/access_control.qnt:MAX_LTV_HARD_CAP | contracts/collateral/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by COL.inv_max_ltv_hard_cap. NOTE (port divergence, owner-ruled 2026-09-19): the Solidity port bounds per-asset max LTV by the LISTING's own immutable `max_ltv_cap`, not a single global 90% — a cap above 90% (up to `NO_DELAY_LTV_HARD_CAP` = 96%, `Constants.sol:32`) is the no-delay class. `MAX_LTV_HARD_CAP` (`Constants.sol:23`) is now the DEFAULT cap / delayed-class boundary, not an absolute ceiling. The Quint tree is NOT edited to match — this is a port-only divergence, see `COL.port.*` below. |
| AC.MAX_USAGE_FEE=5% | lib/access_control.qnt:MAX_USAGE_FEE | contracts/transmuter/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by TR.inv_usage_fee_capped. |
| AC.MAX_REVDIST_PERCENTAGE=50% | lib/access_control.qnt:MAX_REVDIST_PERCENTAGE | contracts/transmuter/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by TR.inv_revdist_pct_capped. |
| AC.MAX_MAX_MGT_FEE=25% | lib/access_control.qnt:MAX_MAX_MGT_FEE | contracts/{transmuter,ltv_disco}/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by TR/DI.inv_max_management_fee_capped. |
| AC.MAX_LIQ_FEE=10% | lib/access_control.qnt:MAX_LIQ_FEE | contracts/liquidation-engine/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by LE.inv_liq_fee_capped. |
| AC.MAX_INTEREST_RATE_BPS=50%/yr | lib/access_control.qnt:MAX_INTEREST_RATE_BPS | contracts/cdp/src/rates.rs (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by DBT.inv_interest_rate_capped. |
| AC.MAX_AFFILIATE_FEE=5% | lib/access_control.qnt:MAX_AFFILIATE_FEE | contracts/{transmuter,ltv_disco}/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by DI.inv_affiliate_fee_capped. |
| AC.MIN_SWITCHING_PERIOD_S=7d | lib/access_control.qnt:MIN_SWITCHING_PERIOD_S | contracts/transmuter/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP-floor. Used by TR.inv_switching_period_floor. |
| AC.MIN_UNSTAKING_PERIOD_S=7d | lib/access_control.qnt:MIN_UNSTAKING_PERIOD_S | contracts/ltv_disco/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP-floor. Used by DI.inv_unstaking_period_floor. |
| AC.MAX_ORACLE_STALENESS_S=1h | lib/access_control.qnt:MAX_ORACLE_STALENESS_S | contracts/oracle/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CAP. Used by OR.inv_staleness_capped. |
| AC.owner_governance_distinct | per-organ inv_owner_governance_distinct | Each Config.owner / Config.governance two-role split | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural — owner != governance in every organ. |
| TR.inv_no_unilateral_capital_loss_path_TR | organs/transmuter.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| DI.inv_no_unilateral_capital_loss_path_DI | organs/ltv_disco.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| COL.inv_no_unilateral_capital_loss_path_COL | organs/collateral.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| LE.inv_no_unilateral_capital_loss_path_LE | organs/liquidation_engine.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| DBT.inv_no_unilateral_capital_loss_path_DBT | organs/debt.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| OR.inv_no_unilateral_capital_loss_path_OR | shared/oracle.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |
| AQ.inv_no_unilateral_capital_loss_path_AQ | organs/acquisition.qnt | (composite) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ meta-invariant. |

Per-row TL / GOV / CAP / WIN attribution is given in [`CAPITAL_LOSS_SURFACE.md`](CAPITAL_LOSS_SURFACE.md). When a new param is added to any organ, append a row there BEFORE writing the corresponding execute handler.

### Amendment 5 (rate caps, daily borrow flow, TWAL, oracle CB)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AC.MAX_INTEREST_RATE_BPS=100% | lib/access_control.qnt:MAX_INTEREST_RATE_BPS | contracts/cdp/src/rates.rs (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bumped from 50% → 100% per Amendment 5. |
| AC.MAX_COMPARATIVE_RATE=100% | lib/access_control.qnt:MAX_COMPARATIVE_RATE | contracts/cdp/src/rates.rs (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Cross-asset spread accrual cap. |
| AC.MAX_DAILY_BORROW_PCT=10%/day | lib/access_control.qnt:MAX_DAILY_BORROW_PCT | contracts/debt/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-window mint flow ceiling. |
| AC.DAILY_WINDOW_S=24h | lib/access_control.qnt:DAILY_WINDOW_S | contracts/debt/src/ (NEW const) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Window length. |
| DBT.inv_borrow_limit_pct_capped | organs/debt.qnt:inv_borrow_limit_pct_capped | contracts/debt/src/state.rs (NEW BORROW_LIMIT_PCT item); execute.rs (UpdateConfig branch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `borrow_limit_pct ≤ MAX_DAILY_BORROW_PCT`. |
| DBT.inv_minted_in_window_under_quota | organs/debt.qnt:inv_minted_in_window_under_quota | contracts/debt/src/state.rs (NEW BORROW_WINDOW item); execute.rs (MintBorrow precondition) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Σ minted in 24h ≤ pct × outstanding-at-window-start. |
| DBT.inv_window_wellformed | organs/debt.qnt:inv_window_wellformed | contracts/debt/src/state.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Non-negative window state. |
| DBT.port.decrease_only_skips_check | port-only (PROPOSAL D10, owner-ruled B9 2026-09-20) | contracts/Debt.sol | `<pending-init-sync>` | `_checkInvariants()` is NOT re-run on decrease-only paths. A monotone decrease of `outstanding` cannot cross a ceiling the pre-state already satisfied, so the assert could only ever pass; every INCREASING path still runs it. PORT DIVERGENCE: the Rust/Quint model asserts unconditionally — the skip is a Solidity-side gas decision, not a semantic change. CAPITAL_LOSS_SURFACE row GB-D10. |
| TWAL.inv_buffer_capped | shared/twal_oracle.qnt:inv_buffer_capped | contracts/oracle/src/twal.rs (NEW); state.rs (TWAL_BUFFER) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `samples ≤ TWAL_BUFFER_CAP = 1440`. |
| TWAL.inv_at_most_one_sample_per_bucket | shared/twal_oracle.qnt:inv_at_most_one_sample_per_bucket | contracts/oracle/src/twal.rs (ObserveLiquidity precondition) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 30-minute bucket dedup. |
| TWAL.inv_owner_governance_distinct | shared/twal_oracle.qnt:inv_owner_governance_distinct | contracts/oracle/src/state.rs:NEW (TwalConfig.owner / .governance) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Two-role split. |
| OR.inv_max_deviation_capped | shared/oracle.qnt:inv_max_deviation_capped | contracts/oracle/src/state.rs:NEW (max_per_update_deviation_pct) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `≤ MAX_PRICE_DEVIATION_PCT = 10%/update`. |
| OR.inv_trip_threshold_at_least_max_deviation | shared/oracle.qnt:inv_trip_threshold_at_least_max_deviation | contracts/oracle/src/state.rs:NEW (cb_trip_threshold_pct) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Sanity: trip threshold ≥ per-update cap. |
| OR.inv_cb_only_governance_resets | shared/oracle.qnt:inv_cb_only_governance_resets | contracts/oracle/src/execute.rs:NEW (ResetCircuitBreaker, governance-only) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Once tripped, only governance can clear. |
| OR.inv_consumers_use_price_safe | (composition assertion across CDP, liq engine, Transmuter price reads) | contracts/cdp/src/, contracts/liquidation-engine/src/, contracts/transmuter/src/ — every price read | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural — `price_safe(d) == false` blocks the path. |

### Points System (Amendment 6) — full coverage

**SUPERSEDED 2026-08-19 (owner ruling), Solidity port only.** The rows
below still document the original Quint/Rust reference module and stay
accurate as a description of `points_system.qnt` / `points-system/src/`.
They no longer describe `contracts/PointsSystem.sol`, which was fully
rewritten (epoch-budgeted emissions, no owner, no reward-token ledger —
see `specs/verbose/03-auxiliary-economic.md` §6). In particular
`PS.inv_total_mbrn_under_cap` (the `max_mbrn_distribution` runtime cap)
and `PS.inv_management_points_constant` (`5_000_000` flat award) are
**not ported** — both are deliberately superseded, not missing; see the
`PSP.port.*` table below for the Solidity-side replacements. `PS.reply.*`
rows describe the CosmWasm SubMsg/reply pattern, which has no Solidity
analogue (calls are synchronous) and is PORT-ONLY-exempt.

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| PS.inv_user_stats_nonneg | shared/points_system.qnt:inv_user_stats_nonneg | contracts/points-system/src/state.rs:31 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | total / claimable points are non-negative. |
| PS.inv_claimable_le_total | shared/points_system.qnt:inv_claimable_le_total | contracts/points-system/src/contracts.rs:836-978 (allocate_points) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | claimable_points ≤ total_points. |
| PS.inv_total_mbrn_under_cap | shared/points_system.qnt:inv_total_mbrn_under_cap | contracts/points-system/src/contracts.rs:744-805 (ClaimMBRN) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Lifetime MBRN distribution bounded by `max_mbrn_distribution`. **SUPERSEDED in Solidity by `PSP.port.claim_le_pro_rata` — the per-epoch pro-rata claim formula is the cap; see §6.4.** |
| PS.inv_management_points_constant | shared/points_system.qnt:inv_management_points_constant | contracts/points-system/src/contracts.rs:2073 (const), 2092 (use), 1521 (reply) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Fixed 5_000_000 per action; immutable by config. **NOT PORTED — Solidity awards debt-retired value instead; see `PSP.port.window_state_machine`.** |
| PS.inv_authority_registry_enforced | shared/points_system.qnt:inv_authority_registry_enforced | contracts.rs:1748-1762 (affiliate auth), 1832 (manager auth), 2085 (CDP auth), 1678 (emissions auth) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Fee-award entries reject senders outside the configured contract registry. **Solidity replaces the 4-way allowlist with 2 immutable one-shot peers; see `PSP.port.immutable_auth`.** |
| PS.inv_owner_governance_distinct | shared/points_system.qnt:inv_owner_governance_distinct | contracts/points-system/src/state.rs:30 (Config) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Two-role split. **NOT APPLICABLE in Solidity — no owner, no governance; see `PSP.port.no_privileged_surface`.** |
| PS.inv_no_unilateral_capital_loss_path_PS | (composite) | — | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-organ AC witness. |
| PS.reply.LIQUIDATION_REPLY_ID=1 | shared/points_system.qnt:LIQUIDATION_REPLY_ID | contracts/points-system/src/contracts.rs:41,1180 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply ID. PORT-ONLY-exempt — Solidity calls are synchronous. |
| PS.reply.CDP_REPAY_REPLY_ID=3 | shared/points_system.qnt:CDP_REPAY_REPLY_ID | contracts/points-system/src/contracts.rs:42,1301 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply ID. PORT-ONLY-exempt. |
| PS.reply.DISCO_CLAIM_REPLY_ID=4 | shared/points_system.qnt:DISCO_CLAIM_REPLY_ID | contracts/points-system/src/contracts.rs:43,1365 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply ID. PORT-ONLY-exempt. |
| PS.reply.TRANSMUTER_TRANSMUTE_REPLY_ID=5 | shared/points_system.qnt:TRANSMUTER_TRANSMUTE_REPLY_ID | contracts/points-system/src/contracts.rs:44,1439 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply ID. PORT-ONLY-exempt. |
| PS.reply.CHECK_MANAGEMENT_POINTS_REPLY_ID=6 | shared/points_system.qnt:CHECK_MANAGEMENT_POINTS_REPLY_ID | contracts/points-system/src/contracts.rs:2111,1521 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Reply ID. Successor: permissionless `settleWindow` — see `PSP.port.settle_window`. |

#### PointsSystem — Solidity port-parity (`PSP.port.*`)

Design intent (owner rulings, 2026-08-19): fixed monthly MBRN emission,
thirds-split across Borrower/Lender/RiskManager, pro-rata by CDT value
moved, lazily minted on `claim`; no owner, no governance. Full spec:
`specs/verbose/03-auxiliary-economic.md` §6.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| PSP.port.class_weight_eq_sum | supersedes PS.inv_claimable_le_total shape | contracts/PointsSystem.sol:461-466 | `<pending-init-sync>` | `classWeight[e][c] == Σ_u userWeight[e][c][u]`; `_accrue` writes both fields together. |
| PSP.port.claim_le_pro_rata | supersedes PS.inv_total_mbrn_under_cap | contracts/PointsSystem.sol:420-436 | `<pending-init-sync>` | `claim` pays `floor(CLASS_BUDGET * w / total)`; sum over all claimants of one `(epoch,class)` ≤ `CLASS_BUDGET` by construction — the formula IS the cap, no separate runtime check. |
| PSP.port.window_state_machine | ports Rust positions.rs:3895-3934 (PS.inv_management_points_constant NOT ported) | contracts/PointsSystem.sol:337-410 | `<pending-init-sync>` | Entry snapshots pre-action debt once per streak; exit clears unconditionally, awards `initialDebt - currentDebt` iff positive (strict, no high-water-mark). Award is value-moved, not the flat 5,000,000-point Rust constant. |
| PSP.port.settle_window | supersedes PS.reply.CHECK_MANAGEMENT_POINTS_REPLY_ID=6 | contracts/PointsSystem.sol:379-393 | `<pending-init-sync>` | Permissionless `settleWindow(positionId)`; reverts `StillInVolatileWindow` while any collateral asset remains volatile after a fresh crank. |
| PSP.port.immutable_auth | supersedes PS.inv_authority_registry_enforced | contracts/PointsSystem.sol:436 (`NotCdp`), 359/373 (`NotLtvDisco`), 390-396 (`NotAffiliateSource`), 407-411 (`NotListedVault`) | `<pending-init-sync>` | 5 wired peers (`cdp`, `ltvDisco`, `transmuter`, `volTracker`, `curatorRegistry`), each set once via `initialize` (5-arg since 2026-08-20 — `transmuter` added); no allowlist mapping. `awardAffiliateFee` additionally accepts any `curatorRegistry.isListed(msg.sender)` caller (open-ended trust-rooted set, not a 6th immutable peer). |
| PSP.port.no_privileged_surface | supersedes PS.inv_owner_governance_distinct | contracts/PointsSystem.sol (grep-clean: no `onlyOwner`/`Ownable`/governance address) | `<pending-init-sync>` | No owner, no governance, no timelock; `deployer` is immutable and gates only the one-shot `initialize`. |
| PSP.port.affiliate_class_weighted | supersedes PSP.port.affiliates_no_weight (2026-08-19 re-ruling); widened 2026-08-20 ("no dormant flows") | contracts/PointsSystem.sol:37-38,390-400; contracts/LtvDisco.sol:1382-1389; contracts/Cdp.sol:3455-3492 (Class.Borrower, LIVE — pays real CDT); contracts/Transmuter.sol:1990-2032 (Class.Lender, POINTS ONLY — no funds move); contracts/vaults/AlignedVaultBase.sol (Class.RiskManager, curator's own fee leg) | `<pending-init-sync>` | `awardAffiliateFee(affiliate, dollarValue, Class class_)` — affiliates earn weight in the class of the actor whose activity generated the fee. Auth: `ltvDisco`, `cdp`, or `transmuter` (`NotAffiliateSource`, all immutable) OR `curatorRegistry.isListed(msg.sender)`. The CDP-side call site that `PSP.port.immutable_auth`'s prior note flagged as "authorized but unused" is now live. |
| PSP.port.curator_fee_weighted | port-only (new, owner ruling 2026-08-19: "curator is risk management class"); signature widened 2026-08-26 (S2 alignment layer) | contracts/PointsSystem.sol (`awardCuratorFee`, `_skinMultiplier`); contracts/vaults/AlignedVaultBase.sol (settle curator leg) | `<pending-init-sync>` | `awardCuratorFee(curator, dollarValue, skinRatioWad, gainRatioWad)` accrues `RiskManager` weight shaped by the L1 skin multiplier and L3 loss discount (see the three S2 rows below); auth `curatorRegistry.isListed(msg.sender)`. Called from the aligned pooled templates's curator leg, best-effort (`try/catch`). **S3 (2026-08-27): the placeholders are GONE** — the vault now passes the honest `skinRatioWad = (CuratorRegistry.bondOf(vault) + time-weighted own-share value) / managed TVL` and `gainRatioWad = realized gain / managed TVL` (see `PSP.port.venue_loss_bridge` and `VVT.port.skin_accumulator` below). |
| PSP.port.rm_vesting_forfeiture | port-only (S2, docs/CURATOR-INCENTIVE-ALIGNMENT.md §L2, owner rulings 2026-08-23; params OWNER-TBD) | contracts/PointsSystem.sol (`claim` RiskManager gate, `reportCuratorLoss`, `ForfeitMarker`); contracts/invariants/PointsSystemInvariants.sol (`inv_rm_claim_vested`, `inv_forfeit_window_blocks`) | `<pending-init-sync>` | RiskManager claims vest `OWNER_TBD_VESTING_EPOCHS = 3` epochs (`RewardStillVesting`); `reportCuratorLoss` (auth: listed vault; `lossRatioWad` may be 0 for a pure forfeiture signal) kills the unvested window `[e-K, e]` via eager `userWeight` zeroing + a per-curator marker checked in `claim` (`RewardForfeited` while marker ∈ `[epoch, epoch+K]`; a later report re-zeroes the old marker epoch before overwriting, keeping old kills permanent). Coarse curator-keyed by design. Forfeited weight never mints; `classWeight` NOT reduced — pro-rata denominators fixed, budget bound unaffected. Sacrificed RiskManager weight vests/forfeits identically; RiskManager affiliate weight vests, forfeits only on a report against the affiliate itself. Full spec: `specs/verbose/03-auxiliary-economic.md` §6.4ter. |
| PSP.port.skin_multiplier | port-only (S2, doc §L1; params OWNER-TBD; skin DEFINITION ruled 2026-08-26) | contracts/PointsSystem.sol (`_skinMultiplier`) | `<pending-init-sync>` | `skin = (registry bond + time-weighted curator own-share value) / managedTVL` (owner ruling 2026-08-26, doc §4 P1 — bond and own-shares interchangeable, NO separate bond gate; condition: S3 must slash the bond pro-rata on `reportCuratorLoss`). Floor-to-earn: `skin < OWNER_TBD_SKIN_FLOOR_WAD (1e16)` ⇒ weight 0 (fee still pays at the vault). Else `f = 1e18 + isqrt(min(skin, TARGET)/TARGET · 1e36)` capped at `OWNER_TBD_SKIN_MULT_CAP_WAD (2e18)`; exactly 2x at `OWNER_TBD_SKIN_TARGET_WAD (1e17)`. Doc-prose discrepancy flagged for the owner: f(floor) ≈ 1.316x, not the prose's "1x". |
| PSP.port.loss_score_discount | port-only (S2, doc §L3; params OWNER-TBD) | contracts/PointsSystem.sol (`lossScoreWad`, `lastLossEpoch`, `_decayedLossScore`, `currentLossScore`) | `<pending-init-sync>` | Per-curator decaying loss score: `+= lossRatioWad` on report; `-= gainRatioWad` on award (floored at 0 — earn-back, applied unconditionally even at 0 fee or sub-floor skin); `×= (1e18 - OWNER_TBD_LOSS_DECAY_WAD)/1e18` lazily per elapsed epoch (loop capped at `LOSS_DECAY_MAX_ITER = 32`; residual sub-economic). Award discount `g = min(OWNER_TBD_DISCOUNT_CAP_WAD, OWNER_TBD_LOSS_SLOPE_WAD × score / 1e18)`; shaping order base → skin → discount → sacrifice (`_accrueFee` last). |
| PSP.port.transmuter_appreciation_points | port-only (new, owner ruling 2026-08-20, "no dormant flows"); no Rust analogue — Rust never paid Transmuter affiliates either (`membrane-core/contracts/transmuter/src/contract.rs:486-491` registers only) | contracts/Transmuter.sol:283-290 (`costBasis`), 1990-2032 (`_realizeAppreciation`), 1972-1977 (`setPointsSystem`) | `<pending-init-sync>` | Per-(user,asset,junior) cost basis credited on `enterVault`, prorated out + realized on every share-burning exit (`exitVault`/`drawForLiquidation`/`repayUserDebt`). Realized appreciation awards the depositor `Class.Lender` weight and each registered affiliate `realized × fee_i` weight, same class — POINTS ONLY, no CDT changes hands; the conservation argument at `Transmuter.sol:1425-1490` is unaffected. Full spec: `specs/verbose/02-tranche-disco-revenue.md` §3.3bis. |
| PSP.port.curator_affiliate_leg | port-only (new, owner ruling 2026-08-20; MOVED to base S4) | contracts/vaults/AlignedVaultBase.sol (`curatorAffiliate`/`curatorAffiliateShareWad`, `_settleCuratorLeg` affiliate split, `setCuratorAffiliate`); the venue realizes the gain in the aligned pooled templates and hands the curator leg to `_settleCuratorLeg` | `<pending-init-sync>` | Curator declares an affiliate + WAD share OF THE CURATOR'S OWN fee leg (immediate, ungated — §A4 curator splits not limitable). Paid in deposit-asset `safeTransfer` at settlement; pointed `Class.RiskManager` via `awardAffiliateFee`. Protocol and user cuts untouched. |
| VVT.port.rename_venuevault | SUPERSEDED by owner 2026-09-08; historical stable ID | contracts/vaults/CuratorVault.sol; contracts/interfaces/ICuratorVault.sol; contracts/CuratorVaultFactory.sol | `<pending-init-sync>` | The old external-venue rename is not adopted. Retain one current CuratorVault and the primary RuleVaultFactory chain; port missing incentives later via the non-blocking board task. |
| VVT.port.skin_accumulator | historical ID; external-venue integration deferred by owner 2026-09-08 | contracts/vaults/AlignedVaultBase.sol (`_ageCuratorSkin`, `_curatorSkinRatioWad`, `_update`) | `<pending-init-sync>` | Shared time-weighted own-share plus bond skin logic is live in DiscoVault/TrancheVault. Current CuratorVault adaptation is non-blocking future work; no separate external-venue template is included. |
| PSP.port.venue_loss_bridge | historical ID; current CV integration deferred by owner 2026-09-08 | contracts/vaults/AlignedVaultBase.sol (`_handleRealizedLoss`); contracts/CuratorRegistry.sol (`slashOnLoss`); contracts/PointsSystem.sol (`reportCuratorLoss`) | `<pending-init-sync>` | Shared fee-buffer/loss/forfeiture bridge is retained for the pooled DiscoVault and TrancheVault families. Porting it to current CuratorVault is deferred, including validation of realized-loss semantics and denomination consistency. |
| VVT.port.fee_first_loss_buffer | port-only (S3, doc §2 "G" Gearbox pattern; scope curator-leg-only, §5; MOVED to base S4) | contracts/vaults/AlignedVaultBase.sol (`feeBufferLedger`, `feeBufferByEpoch`, `feeBufferHeadEpoch`, `_bufferCuratorFee`, `_absorbLossFromBuffer`, `withdrawBufferedFees`, `currentFeeEpoch`, `feeEpochZero`, `EPOCH_DURATION_S`/`VESTING_EPOCHS`); first-loss absorption routes into backing via the venue `_creditBacking` seam (`idleLedger`) | `<pending-init-sync>` | At settle the curator fee leg is BUFFERED (FIFO epoch buckets, held in-vault but EXCLUDED from `totalAssets`) instead of transferred; the affiliate leg still pays immediately (curator-leg-only scope). On a loss settle the buffer absorbs FIRST (moves into `idleLedger`, backing share price) before user principal. `withdrawBufferedFees(throughEpoch)` releases all vested buckets — epoch E vests once `currentFeeEpoch ≥ E + VESTING_EPOCHS` (mirrors the L2 window). |
| VVT.port.aligned_vault_base | historical ID; owner-approved shared pooled machinery 2026-09-08 | contracts/vaults/AlignedVaultBase.sol; contracts/vaults/DiscoVault.sol; contracts/vaults/TrancheVault.sol; test/AlignedVaultBase.t.sol | `<pending-init-sync>` | Shared owner/curator roles, gated curator fees, affiliates, skin accumulator, fee buffer, sacrifice and loss hooks support DiscoVault and TrancheVault. Current CuratorVault remains independent; its full points adaptation is explicitly deferred. |
| DVT.port.disco_vault_template | port-only (S5, wrapped-family consolidation, doc §6 RULED 2026-08-23; built 2026-08-27) | contracts/vaults/DiscoVault.sol (`is AlignedVaultBase`); contracts/DiscoVaultFactory.sol; test/DiscoVault.t.sol; script/DeployFullSystem.s.sol (flagship create+list) | `<pending-init-sync>` | The pooled-disco family template: users deposit MBRN (the LtvDisco deposit token — vault asset), the CURATOR books pooled `submitDeposit` backing per denom (`openBacking`, ≤10 denoms; LTV-band slot wrappers over the event-only slot moves) and exits via LtvDisco's two-step unstake (`requestBackingWithdraw`/`syncBackingWithdraw`, one pending per deposit key, ≤10 in flight). `totalAssets = idle + Σ userBalanceOf(vault,denom) + pending-unstake value`; because `completeUnstake` is permissionless, completed-but-unsynced proceeds keep being valued (current-loss-index estimate, clamped-to-surplus credit at sync; pruned-expired rows discriminated by VT delta) so a griefer cannot manufacture a phantom loss→bond slash. `settleLoss` routes `depositLossIndex` shortfalls through the inherited bridge (`reportCuratorLoss` + `slashOnLoss`, no-double-report). CDT revenue leg: `processRevenue` splits arrived CDT into the curator fee (affiliate cut immediate, curator net into a CDT FIFO epoch buffer — G twin, VEST-ONLY since losses are MBRN and no CDT→MBRN venue exists; `withdrawBufferedCdtFees` after `VESTING_EPOCHS`), sacrifice fold-back, and depositor CDT dividends (`accCdtPerShare`). `awardCuratorFee(curator, cdtFee, honest skin, arrivedCDT/managedTVL)` — CDT≈$1 and 1 MBRN≈1 CDT ratio conventions flagged in NatSpec. No protocol `settlePayment` leg (disco revenue is protocol-split upstream; the vault never ranks for redemption). Full spec: specs/verbose/03-auxiliary-economic.md §6.4quinquies. |
| DVT.port.lender_points_passthrough | port-only (template OBLIGATION, doc §6 RULED 2026-08-23) | contracts/vaults/DiscoVault.sol (`claimLenderPoints`, `collect`, `accMbrnPerShare`/`accCdtPerShare`, `_settleUserAccruals` in `_update`); contracts/PointsSystem.sol UNCHANGED (delta 0) | `<pending-init-sync>` | LtvDisco's `awardLenderRevenue` credits the depositor address — the VAULT. The vault claims its OWN Lender-class MBRN via `PointsSystem.claim(epoch, Class.Lender)` (no claimFor/delegation surface added) in permissionless `claimLenderPoints(epochs[])` (best-effort per epoch, `NoShares`-guarded) and distributes pro-rata through a MasterChef accumulator settled on every share mint/burn BEFORE the balance change (wash-proof; exit-safe late `collect`). Same-token discipline: the MBRN pass-through pot is excluded from `totalAssets`/`idleLedger`/share price; `_checkBacking` tripwires both tokens. |
| CRG.port.multi_factory_listing | port-only (S5 registry extension; launch-window semantics per the renounce-freezes ruling) | contracts/CuratorRegistry.sol (`approvedFactory`/`extraFactories`, `addFactory`, `MAX_EXTRA_FACTORIES = 8`, `_factoryRecognized` in `list()`; `IVaultRedemptionCapable` probe in `_isRedemptionExposed`); contracts/vaults/DiscoVault.sol (`redemptionCapable() == false`) | `<pending-init-sync>` | `list()` now accepts a vault recognized by the primary `vaultFactory` OR any owner-approved extra factory (`addFactory`: onlyOwner, add-only, bounded 8, dedup incl. the primary; renounce freezes the set — intended). Motivation: RuleVaultFactory is 140 B from EIP-170 and cannot embed a second template's init code, so each family template ships its own factory. New OPTIONAL `redemptionCapable()` probe consulted first by `_isRedemptionExposed`: the MBRN-denominated DiscoVault self-classifies redemption-INCAPABLE so the RedemptionEngine bucket walk (which `continue`s on un-exposed vaults) never demands USDC it structurally cannot serve; probeless vaults keep the `asset() != cdt` rule unchanged. Deploy sim asserts approval + listing + non-exposure. S6: the S5 `addFactory` path is reused to approve `TrancheVaultFactory` as a second extra factory (TrancheVault also answers `redemptionCapable() == false`, CDT-denominated). |
| TVT.port.tranche_vault_template | port-only (S6, wrapped-family consolidation FINAL, doc §6 RULED 2026-08-23; built 2026-08-27) | contracts/vaults/TrancheVault.sol (`is AlignedVaultBase`); contracts/TrancheVaultFactory.sol; test/TrancheVault.t.sol; script/DeployFullSystem.s.sol (flagship create+list) | `<pending-init-sync>` | The tranche family template: GENERALIZES LqBidderVault ("the wrapper IS the depositing tranche user") into an aligned (L1-3+G) curator-managed vault; asset = CDT. SINGLE-TOKEN: `asset()==CDT==` deposit AND appreciation currency, so — unlike DiscoVault — the base GAIN path (`_settleCuratorLeg`) and the CDT G buffer are used DIRECTLY (loss denom == buffer denom == CDT; the buffer genuinely first-loss absorbs). `totalAssets = idle + Σ_side previewSettledBalance(vault,trancheAsset,junior).stakeValue` (ρ/tithe-quoted). Deposits enter SENIOR (`enterVault`, principal-neutral); withdrawals GATHER by exiting senior (`_gatherCdt`, `exitVault WithdrawAs.CDT`); `maxWithdraw` bounds to idle + senior (junior rides the switching-intent cooldown). Curator lever: `moveToJunior`/`moveToSenior` (net-zero `requestTrancheUpdate(vault,…)`, auth `msg.sender==user==vault`; REMOVE side reverts on outstanding tithe debt) + `setVaultSacrifice` (vault-as-depositor Class.Lender r via `PointsSystem.setSacrifice` — the tithe knob, DISTINCT from the curator's own Class.RiskManager fee-sacrifice). `settle()` (permissionless): loss branch = inherited bridge (buffer first-loss → `reportCuratorLoss` → `slashOnLoss`, `lossFloorAssets`-gated); gain branch = `curatorFeeWad × gain` gathered by senior exit → `_settleCuratorLeg` (affiliate + sacrifice fold-back + G buffer + honest-skin `awardCuratorFee(curator, cdtFee, skin, gain/ta)`). No protocol `settlePayment` leg (DiscoVault precedent). Transmuter + SacrificeLedger UNCHANGED (delta 0). Full spec: specs/verbose/03-auxiliary-economic.md §6.4sexies. |
| TVT.port.lender_points_passthrough | port-only (template OBLIGATION, doc §6 RULED 2026-08-23) | contracts/vaults/TrancheVault.sol (`claimLenderPoints`, `collect`, `accMbrnPerShare`, `_settleUserAccruals` in `_update`); contracts/PointsSystem.sol UNCHANGED (delta 0); contracts/Transmuter.sol UNCHANGED (delta 0) | `<pending-init-sync>` | The Transmuter's `_realizeAppreciation`→`awardLenderRevenue` credits the depositor address — the VAULT — on exit-realized appreciation (and via the sacrifice-ledger flush). The vault claims its OWN Lender-class MBRN via `PointsSystem.claim(epoch, Class.Lender)` in permissionless `claimLenderPoints(epochs[])` (best-effort per epoch, `NoShares`-guarded) and distributes pro-rata through a MasterChef accumulator settled on every share mint/burn BEFORE the balance change (wash-proof; exit-safe late `collect`). SAME-TOKEN DISCIPLINE is cleaner than DiscoVault: emissions (MBRN) ≠ asset (CDT), so the pass-through pot (`undistributedLenderMbrn`) is structurally separate from the CDT share price; `_checkBacking` tripwires both (`cdt ≥ idle + feeBuffer`, `mbrn ≥ pot`). |
| PSP.port.fee_sacrifice_election | port-only, no Rust analogue (owner design 2026-08-20) | contracts/PointsSystem.sol:295 (`sacrificeRatioWad` mapping), 302 (`SACRIFICE_WAD`), 401-405 (`setSacrifice`), 615-621 (`_accrueFee`), 54-57 (`IPointsAwardable.sacrificeRatioWad` view) | `<pending-init-sync>` | Per-(user,class) election: give up ratio `r` of future fees in a class for `(1+r)x` points on them. Self-service and UNGATED — no allowlist, timelock, or owner switch — because every fee-backed payer (LtvDisco/Cdp/Transmuter/listed aligned vault) reads the SAME election in the SAME call that both moves the fee (paying `(1−r)`) and awards the FULL pre-sacrifice value to `PointsSystem`, which applies `(1+r)` internally via `_accrueFee`; boost and sacrifice can never diverge. Scope is fee-backed awards ONLY (`awardLenderRevenue`/`awardAffiliateFee`/`awardCuratorFee`, all route through `_accrueFee`; `awardManagerFee` DELETED per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23) — `onDebtAction`'s Borrower-class debt-retired award calls `_accrue` directly and is NOT multiplied (no fee to give up). Full spec: `specs/verbose/03-auxiliary-economic.md` §6.4bis. Payer-side mechanics: LtvDisco STEP 3.5 fold-back (`specs/verbose/02-tranche-disco-revenue.md` §4.2bis), Cdp `forwardInterestRevenue` (`specs/verbose/01-credit-core.md` §2.A.4), aligned pooled settlement (`specs/verbose/00-protocol-architecture.md` §10.1), Transmuter's CONTINUOUS settlement variant (a separate mechanism, not just a multiplier hookup — see `TRP.port.sacrifice_settlement` above). |

#### VolatilityTracker — Solidity port-parity (`VT.port.*`, new contract, 2026-08-19)

Un-suspended per `specs/OPEN_QUESTIONS.md` §3, narrow scope: feeds
ONLY the PointsSystem borrower-class predicate (`PSP.port.window_state_machine`
above), NOT dynamic LTV or liquidation-threshold tuning. Sample pipeline
(ring buffer, storage, floor/cadence gates) is a port of Rust
`CollateralVolatility` (`membrane-core/contracts/cdp/src/state.rs:91-98`,
update path `query.rs:402-434`). **The window PREDICATE itself is no
longer a port** — `positions.rs:3871-3889`'s `latest > buffer mean` was
retired 2026-08-20 by owner ruling after a cross-asset backtest (see
`VT.port.predicate_staleness_gate_replaced_mean` below). Full spec:
`specs/verbose/03-auxiliary-economic.md` §6bis.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| VT.port.ring_buffer_o1 | mirrors Rust query.rs:423-424,429-430 (`remove(0)` shift) | contracts/VolatilityTracker.sol:268-350 | `<pending-init-sync>` | O(1) write-index-mod-N ring + running `sum`, replacing the O(n) Rust shift. Sample SET is identical to Rust's; only eviction mechanics differ. |
| VT.port.min_sample_move_floor | port-only (owner ruling 2026-08-19) | contracts/VolatilityTracker.sol:112,301-304 | `<pending-init-sync>` | `MIN_SAMPLE_MOVE = 1%`: a sample is saved only on a ≥1% move from the last saved price. Not present in Rust; anti-manipulation property — every saved sample is ≥1% by construction. |
| VT.port.min_sample_interval | port-only (gas/cadence gate) | contracts/VolatilityTracker.sol:116,284-287 | `<pending-init-sync>` | `MIN_SAMPLE_INTERVAL_S = 1h`: at most one saved sample per asset per hour. |
| VT.port.predicate_staleness_gate_replaced_mean | supersedes VT.port.predicate_strict_mean (owner re-ruling 2026-08-20, cross-asset study) | contracts/VolatilityTracker.sol:381-394 | `<pending-init-sync>` | The Rust-parity mean rule (`current * count > sum`, mirroring `positions.rs:3871-3889`) is RETIRED — it fired at 13-15% precision on every asset in a DOGE/SOL/ETH/BTC/LINK/CBETH-ETH/USDT/DAI backtest, scale-free noise not a signal. Replaced by a staleness gate (`STALENESS_GATE_S = 48h`, no save ⇒ closed) guarding two arms: absolute (`SPIKE_ABS_MOVE = 2%`, the depeg alarm) and gated EWMA ratio (`ewShort*4 > ewLong*5`, `MIN_SAMPLES_LIVE = 8`). Full numbers: `specs/verbose/03-auxiliary-economic.md` §6bis.3/§6bis.5. |
| VT.port.ewma_pair_seeded_to_first_sample | port-only (design intent, new relative-arm state) | contracts/VolatilityTracker.sol:184-190,326-336,464-471 | `<pending-init-sync>` | `EwmaState{ewShort,ewLong}` per asset, shift-gain updated (`>>3`/`>>6` gain) once per saved sample; BOTH seeded to the first saved sample (ratio starts at 1.0) — seeding from zero would let the short EWMA converge faster and fire the ratio spuriously through a young buffer's warm-up. |
| VT.port.any_asset_qualifies | mirrors Rust positions.rs:3875 (`.any()`) | contracts/VolatilityTracker.sol:399-405 | `<pending-init-sync>` | `anyVolatile`: a position is in-window if ANY collateral asset qualifies. |
| VT.port.speed_list_not_ported | port-only (design intent — deliberate non-port) | contracts/VolatilityTracker.sol | `<pending-init-sync>` | Rust's time-normalized "speed" list fed ONLY the supply-cap damping in `rates.rs:737-748`, never the window predicate. Not ported — dead weight in a points-only contract. |
| VT.port.no_owner_immutable_oracle | port-only (design intent) | contracts/VolatilityTracker.sol:144 | `<pending-init-sync>` | `oracle` is immutable, set once at construction; no owner, no setter, no timelock. Zero-param design is the answer to the 2026-04-30 suspension rationale (see OPEN_QUESTIONS.md §3). |

### System Discounts (Amendment 6) — full coverage

**DOCS/CODE MISMATCH NOTED**: docs/README.md:131-137 describes a two-phase time-curve formula that is NOT implemented. The contract uses a linear MBRN-supply curve with timed/static priority overrides (contracts/system_discounts/src/contracts.rs:219-313). Spec mirrors the code. Tracked in OPEN_QUESTIONS.md.

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| SD.inv_max_discount_capped | shared/system_discounts.qnt:inv_max_discount_capped | contracts/system_discounts/src/contracts.rs:170-172 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `max_discount ≤ 1`. |
| SD.inv_ratio_capped | shared/system_discounts.qnt:inv_ratio_capped | contracts/system_discounts/src/contracts.rs:193-195 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `ratio_of_mbrn_supply_at_max_discount ≤ 1`. |
| SD.inv_static_entries_capped | shared/system_discounts.qnt:inv_static_entries_capped | contracts/system_discounts/src/contracts.rs:181-182 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-entry discount ≤ 1. |
| SD.inv_timed_period_wellformed | shared/system_discounts.qnt:inv_timed_period_wellformed | contracts/system_discounts/src/contracts.rs:316-341 (SetDiscountPeriod) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | end ≥ start; discount in [0, 1]. |
| SD.inv_get_discount_capped | shared/system_discounts.qnt:inv_get_discount_capped | contracts/system_discounts/src/contracts.rs:219-313 (get_discount) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Linear formula bounded by max_discount; overrides bounded by 1. |
| SD.inv_priority_timed_static_linear | shared/system_discounts.qnt:get_discount | contracts/system_discounts/src/contracts.rs:228-247 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Priority order: timed > static > linear. |
| SD.inv_owner_governance_distinct | shared/system_discounts.qnt:inv_owner_governance_distinct | contracts/system_discounts/src/state.rs (Config) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Two-role split. |
| SD.inv_user_boost_disabled | (witnessed at flywheel.qnt) | contracts/system_discounts/src/contracts.rs:210 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | UserBoost always returns 0. |
| SD.inv_intent_boosts_disabled | (witnessed at flywheel.qnt) | contracts/system_discounts/src/contracts.rs:211 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | IntentBoosts returns empty. |
| SD.inv_no_discount_vault_link | (composition / OPEN_QUESTIONS.md) | (absence of cross-call between contracts/discount_vault and contracts/system_discounts) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Documented gap — Discount Vault deposits do NOT feed discounts in code. |

### Flywheel composition (Amendment 6)

**Rows below still describe the original Rust/Quint flywheel.** The
first five are SUPERSEDED on the Solidity side by the 2026-08-19
PointsSystem rewrite (see `PSP.port.*` above) — Solidity has no
management-point mint, no affiliate award, and no emissions-voting
contract at all. `FW.inv_disco_manager_fee_award_authority` is now
**DELETED** too (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 —
`awardManagerFee` removed with the per-user manager machinery).

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| FW.inv_cdp_award_authority | compositions/flywheel.qnt:inv_cdp_award_authority | contracts/points-system/src/contracts.rs:2085 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Only CDP mints management points. **SUPERSEDED — Solidity CDP calls `onDebtAction` (value-moved weighting), it does not mint a flat management point; see `PSP.port.window_state_machine`.** |
| ~~FW.inv_disco_manager_fee_award_authority~~ | ~~compositions/flywheel.qnt~~ | ~~contracts.rs:1832~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — `awardManagerFee` removed from PointsSystem AND `IPointsAwardable` with the per-user manager machinery (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). RiskManager class now accrues via `awardCuratorFee` + RiskManager-class affiliate legs. |
| FW.inv_affiliate_fee_award_authority | compositions/flywheel.qnt | contracts/points-system/src/contracts.rs:1748-1762 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Only RevDist / Transmuter / Disco mint affiliate-fee points. **SUPERSEDED — this stale note ("affiliates earn no emission weight at all") described a dropped 2026-08-19 draft ruling; the LANDED ruling reverses it. Solidity affiliates DO earn weight, and as of 2026-08-20 the caller set is `{ltvDisco, cdp, transmuter}` plus listed aligned vaults; see `PSP.port.affiliate_class_weighted`.** |
| FW.inv_emissions_voting_authority | compositions/flywheel.qnt | contracts/points-system/src/contracts.rs:1678 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Only emissions_voting_contract may update PointsMultipliers. **NOT PORTED — no `PointsMultipliers` / emissions-voting contract exists in Solidity.** |
| FW.inv_mbrn_distribution_under_cap | compositions/flywheel.qnt | (PS.inv_total_mbrn_under_cap) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Cross-cite. **SUPERSEDED by `PSP.port.claim_le_pro_rata` — the per-epoch claim formula is the cap.** |
| FW.inv_management_points_constant | compositions/flywheel.qnt | (PS.inv_management_points_constant) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Cross-cite. **NOT PORTED — see `PSP.port.window_state_machine`.** |
| FW.inv_discount_priority_stack | compositions/flywheel.qnt | contracts/system_discounts/src/contracts.rs:228-247 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Timed > Static > Linear. |
| FW.inv_discount_consumer_is_cdp | compositions/flywheel.qnt | contracts/cdp/src/rates.rs:1368 (UserDiscount query) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Only CDP/Debt currently consume the discount. |
| FW.inv_user_boost_disabled | compositions/flywheel.qnt | contracts/system_discounts/src/contracts.rs:210 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural disable witness. |
| FW.inv_intent_boosts_disabled | compositions/flywheel.qnt | contracts/system_discounts/src/contracts.rs:211 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural disable witness. |
| FW.tp_every_management_point_event_is_repay | (temporal, deferred) | contracts/cdp/src/positions.rs:3923 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Apalache property; awaits cdp.qnt thickening. |
| ~~FW.tp_manager_fee_pairing~~ | ~~(temporal, deferred)~~ | ~~execute.rs:1808,1885~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — manager-fee pairing gone with the per-user manager machinery (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). |
| FW.tp_revenue_eventually_yields_points | (temporal, deferred) | contracts/revenue-distributor/src/reply.rs:64 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Apalache property. |

### Collateral onboarding — PARTIAL (see specs/OPEN_QUESTIONS.md#1)

Core LTV approach (A–E) still unresolved. The **onboarding-window safety belt** below is landed regardless of the LTV choice.

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| COL.inv_instantiate_assets_bypass_onboarding | organs/collateral.qnt:inv_instantiate_assets_bypass_onboarding | contracts/collateral/src/: instantiate-time `AddAsset` sets `onboarding_window_end = 0` | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural; enforced by `AddAssetAtInstantiate` precondition. |
| COL.inv_autonomous_windows_in_future_when_created | organs/collateral.qnt:inv_autonomous_windows_in_future_when_created | contracts/collateral/src/:NEW (`AddAssetAutonomous`) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Stamped as `now + config.onboarding_window_duration`. |
| COL.inv_onboarding_end_immutable | organs/collateral.qnt:inv_onboarding_end_immutable | contracts/collateral/src/:UpdateAsset precondition (NEW) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Admin cannot mutate `onboarding_window_end` post-creation. |
| TR.inv_onboarding_exit_gated | organs/transmuter.qnt:inv_onboarding_exit_gated | contracts/transmuter/src/contract.rs:NEW (ExitVault onboarding-gate branch) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | During window, all tranche exits require an intent (junior AND senior). |
| TR.inv_senior_free_withdraw_post_onboarding | organs/transmuter.qnt:inv_senior_free_withdraw_post_onboarding | contracts/transmuter/src/contract.rs:ExitVault | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Outside window, seniors keep free-withdraw. |
| TR.inv_onboarding_mirror_nonneg | organs/transmuter.qnt:inv_onboarding_mirror_nonneg | contracts/transmuter/src/contract.rs:NEW (Collateral query at ExitVault or cached mirror) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Mirror values are non-negative timestamps (0 = no window). |

Still deferred until core LTV choice lands: `CDP.inv_starting_max_ltv_set_without_disco`, `CDP.CurrentMaxLTV` query shape.

#### Collateral — Solidity port-only (`COL.port.*`)

PORT-ONLY (rule N4), owner ruling 2026-09-17 (verbatim): *"We should remove
delays from stablecoin positions … remove the ability to add stablecoins to
positions that have volatile assets so we can accurately skip the delay.
Collateral will need to be labeled a stablecoin upon asset creation."*
SUPERSEDED 2026-09-19 (verbatim): *"make max_ltv_cap the parameter and drop
the label & just make a UI note in our curator notes on the Board that
setting this cap enables or disables delays."* The immutable per-asset
`max_ltv_cap` (`Collateral.sol:75`) is now the listing's ONE risk parameter;
"no delay" and the position's collateral CLASS are DERIVED from it
(`cap > MAX_LTV_HARD_CAP` ⇒ no-delay), not an independently-set label. No
Rust analogue — the Rust `cAsset`
(`membrane-core/packages/membrane/src/types.rs:432`) carries no LTV cap or
stable label. Parity audits MUST NOT flag `max_ltv_cap` or its enforcement as
drift from `membrane-core`. Pre-code loss rows: `specs/CAPITAL_LOSS_SURFACE.md`
§SCI (SCI-A1/SCI-A2/SCI-A3). KNOWN-BY-DESIGN entry: "LTV-cap listings" (was
"Stable-collateral isolation") (`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`).
Verbose specs: `04-infrastructure.md` §3.2/§3.3/§3.4/§3.5/§3.5b,
`01-credit-core.md` §2.A.1/§1.3/§6 Step 2. Evolving an asset's cap means
listing a NEW segment (same token, new denom, new cap), never moving the cap
under open positions — an intended invariant of "one denom per (token, cap)"
that is NOT enforced in code and conflicts with the in-flight branch
`fix/asset-token-denom-injectivity` (moving toward one denom per token);
unresolved coordination item.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| COL.port.inv_ltv_cap_immutable | port-only (owner-ruled 2026-09-17/19; SCI-A1) | contracts/Collateral.sol:299-320 (`updateAsset`), :75 (field) | `<pending-init-sync>` | `max_ltv_cap` is set only at creation (constructor genesis list `Collateral.sol:191-199`, or `addAssetAtInstantiate` `Collateral.sol:208-212`) and rejected on any later write that changes it to a different nonzero value — `updateAsset` reverts `LtvCapImmutable(denom)` (`Collateral.sol:312-313`); passing `0` means "unchanged". |
| COL.port.inv_no_delay_iff_cap_above_default | port-only (owner-ruled 2026-09-17/19; SCI-A1) | contracts/Collateral.sol:344-351 (`_noDelay`/`_requireNoWindowIfNoDelay`), called at :333 (register) and :315 (update) | `<pending-init-sync>` | `noDelay(cap) := cap > MAX_LTV_HARD_CAP`; `noDelay ⇒ max_threshold_to_delay == 0`, enforced on every register AND update — reverts `NoDelayAssetHasWindow(denom, attempted)` (`Collateral.sol:154`) otherwise. At a 96% cap the 4%/8h window puts the immediate-liquidation threshold at 0.96×1.04 = 99.84% LTV (0.16% keeper buffer); a depeg gives no time to wait. |
| COL.port.inv_autonomous_default_cap | port-only (owner-ruled 2026-09-17/19; SCI-A1) | contracts/Collateral.sol:281-288 (`maybeOnboard`) | `<pending-init-sync>` | The Disco-only autonomous onboarding path (`maybeOnboard`, permissionless trigger, no owner/governance step) hard-codes `stamped.max_ltv_cap = 0` (the 90% default, delayed class) before `_registerAsset` — a cap above default can only ever originate from an owner-gated creation path. The owner's intended labeller for an autonomous listing's cap — an LTVDisco vote at bootstrap (2026-09-19) — is a FOLLOW-UP, not built. |
| COL.port.inv_current_max_ltv_clamped_to_asset_cap | port-only (owner-ruled 2026-09-19) | contracts/Collateral.sol:435-452 (`currentMaxLTV`) | `<pending-init-sync>` | The Disco-voted LTV is clamped to the ASSET's own `max_ltv_cap` (`if (ltv > p.max_ltv_cap) ltv = p.max_ltv_cap`, `Collateral.sol:449-451`), not the global 90% hard cap — a 96%-cap segment may be voted up to 96%, a default listing stays clamped at 90%. `LtvDisco.queryAverageLTV`/`createQueue` only bound at the absolute `NO_DELAY_LTV_HARD_CAP` (96%); this per-asset clamp is the tighter, binding check. |

## CDP organ trio (Phase B / Amendment 7) — full coverage

### CDP / Positions

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| CDP.inv_position_solvent_before_mint | organs/cdp.qnt:inv_position_solvent_before_mint | contracts/cdp/src/positions.rs:1401-1887 (IncreaseDebt) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `not insolvent(p_new, prices)` precondition on IncreaseDebt. |
| CDP.inv_credit_minted_nonneg | organs/cdp.qnt:inv_credit_minted_nonneg | contracts/cdp/src/state.rs (basket.credit_minted) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | basket.credit_minted >= 0 always. |
| CDP.inv_pending_revenue_nonneg | organs/cdp.qnt:inv_pending_revenue_nonneg | contracts/cdp/src/revenue.rs (take_revenue) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | basket.pending_revenue >= 0 always. |
| CDP.inv_pending_bad_debt_nonneg | organs/cdp.qnt:inv_pending_bad_debt_nonneg | contracts/cdp/src/contract.rs:336-406 (FulfillBadDebt) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | basket.pending_bad_debt >= 0; FulfillBadDebt monotonically reduces. |
| CDP.inv_max_positions_per_user | organs/cdp.qnt:inv_max_positions_per_user | contracts/cdp/src/positions.rs (Deposit) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= MAX_POSITIONS_AMOUNT = 9. |
| CDP.inv_affiliate_limit | organs/cdp.qnt:inv_affiliate_limit | contracts/cdp/src/contract.rs:785-843 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= AFFILIATE_LIMIT_PER_POS = 3. |
| CDP.inv_affiliate_fees_capped | organs/cdp.qnt:inv_affiliate_fees_capped | contracts/cdp/src/contract.rs (SetAffiliate) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Each fee <= config.affiliate_fee_max. |
| CDP.inv_liq_fee_capped | organs/cdp.qnt:inv_liq_fee_capped | packages/membrane/src/cdp.rs (Config) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | config.liq_fee <= MAX_LIQ_FEE = 10%. Amendment 4 cap. |
| CDP.inv_max_ltv_capped | organs/cdp.qnt:inv_max_ltv_capped | contracts/cdp/src/contract.rs:510-599 (EditcAsset) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-asset max_LTV <= MAX_LTV_HARD_CAP = 90%. NOTE (port divergence, owner-ruled 2026-09-19): the Solidity port bounds per-asset max LTV by the listing's own `max_ltv_cap` (immutable, `Collateral.sol:75`), ceiling `NO_DELAY_LTV_HARD_CAP` = 96% (`Constants.sol:32`), not a flat 90% — see `COL.port.inv_current_max_ltv_clamped_to_asset_cap`. The Quint tree is unchanged. |
| CDP.inv_supply_caps_respected | organs/cdp.qnt:inv_supply_caps_respected | contracts/cdp/src/risk_engine.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-asset current <= cap. |
| CDP.inv_liquidation_stats_capped | organs/cdp.qnt:inv_liquidation_stats_capped | contracts/cdp/src/state.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= config.liquidation_stat_limit (default 500). |
| CDP.inv_owner_governance_distinct | organs/cdp.qnt:inv_owner_governance_distinct | packages/membrane/src/cdp.rs (Config two-role split) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |
| CDP.reply.LIQ_QUEUE_REPLY_ID=1 | organs/cdp.qnt:LIQ_QUEUE_REPLY_ID | contracts/cdp/src/positions.rs:41-50 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| CDP.reply.WITHDRAW_REPLY_ID=4 | organs/cdp.qnt:WITHDRAW_REPLY_ID | contracts/cdp/src/positions.rs:41-50 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| CDP.reply.CLOSE_POSITION_REPLY_ID=6 | organs/cdp.qnt | contracts/cdp/src/positions.rs:41-50 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| CDP.reply.SELL_COLLATERAL_REPLY_ID=7 | organs/cdp.qnt | contracts/cdp/src/positions.rs:41-50 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| CDP.reply.DEPLOYABLE_VENUE_REPLY_ID=8 | organs/cdp.qnt | contracts/cdp/src/positions.rs:41-50 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| CDP.reply.BAD_DEBT_REPLY_ID=999999 | organs/cdp.qnt | contracts/cdp/src/contract.rs:1064 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | No-op handler. |

#### CDP — Solidity port-parity (`CDPP.port.*`)

PORT-ONLY divergence, owner ruling 2026-08-12 (liquidation-parameter study).
See KNOWN-BY-DESIGN "Liquidation fee + modes rework"
(`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`). The `CDP.*` rows above keep
their existing synced SHA (no new Rust sync).

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| CDPP.port.borrow_ltv_gap | port-only (Rust keeps `max_borrow_LTV == max_LTV`) | contracts/Cdp.sol:1235-1256, 4155-4158; contracts/lib/Constants.sol:30 | `<pending-init-sync>` | `max_borrow_LTV = max_LTV − MembraneConstants.BORROW_LTV_GAP` (`3e16`, floored at 0), applied at deposit, top-up, and `_refreshLtvFromCollateral`. The partial-liquidation restore hysteresis; a borrower-churn lever, NOT a bad-debt lever (study: bad-debt probability flat in the gap 0-8%). Owner-ruled 3%, deliberately NOT Disco-manager-set. No Rust analogue. |
| CDPP.port.inv_position_single_collateral_class | port-only (owner-ruled 2026-09-17/19; SCI-A2) | contracts/Cdp.sol:1460-1471; contracts/Collateral.sol:486-493 (`requireSameCollateralClass`) | `<pending-init-sync>` | `deposit`'s new-denom push branch (the ONLY `collateral_assets.push` site; every other path only reduces) calls `Collateral.requireSameCollateralClass(p.collateral_assets[0].asset_denom, f.denom)` whenever the position already holds ≥1 entry and `collateral` is wired — reverts `MixedDelayClassCollateral(existing, added)` on a class mismatch, where class is DERIVED (`noDelay(cap) := cap > MAX_LTV_HARD_CAP`), not a stored label. Comparing against entry 0 is sufficient by induction: caps are immutable (`COL.port.inv_ltv_cap_immutable`) and every prior entry already passed the same check. Makes a no-delay-only position's zero-weighted `avgMaxThresholdToDelay` exact, never a value-weighted blend with delayed collateral. Residual, not a capital-loss path: a permissionless dust deposit can pin an EMPTY position's class before the intended owner deposits (recoverable by withdraw-and-redeposit or opening a fresh position). No Rust analogue. |

#### CDP carry-spine — Solidity port-only (`CS.port.*`)

PORT-ONLY (N4), owner directive 2026-09-06 (`docs/CARRY-SPINE-DESIGN.md`,
`specs/CAPITAL_LOSS_SURFACE.md` HP-A16/A17). No Rust analogue — the Rust
protocol has no zero-rated deployed-debt discount. Parity audits MUST NOT flag
these as drift from `membrane-core`; see KNOWN-BY-DESIGN "Carry-spine
coverage-scaled zero-rating" (`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`).
Quint lift: `solidity_lift/carry_spine.qnt` (`inv_deployed_cost_zero`,
`inv_charge_le_gain`, `inv_no_retro_free`, `inv_no_negative_carry`,
`inv_snapshot_sound`). Verbose specs: 01-credit-core.md §2.A.12/§3.F/§7.9,
04-infrastructure.md §5.1.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| CS.port.factory_set_once | solidity_lift/carry_spine.qnt (rate-eligibility source) | contracts/Cdp.sol:596,1059-1066 | `<pending-init-sync>` | `deploymentVaultFactory` (`ICanonicalVenueSource`) wired ONCE by `setDeploymentVaultFactory` (owner, `ZeroAddress` / `DeploymentVaultFactoryAlreadyWired`). While `address(0)` NO venue is rate-eligible and accrual charges the full rate (fail-safe). Event `DeploymentVaultFactorySet` (Cdp.sol:792). |
| CS.port.coverage_read | solidity_lift/carry_spine.qnt:inv_snapshot_sound | contracts/Cdp.sol:4091-4109 | `<pending-init-sync>` | `_positionCoverage`: a venue counts iff stamped to this position AND `factory.canonicalVenue(venue)` AND `coverageOf(owner)` all succeed within `VENUE_VIEW_GAS_LIMIT` (150k) gas-capped try/catch; every failure ⇒ 0 (charge side, never DoS). Bounded by `MAX_DEPLOYMENT_VENUES_PER_POSITION` (=3). |
| CS.port.coverage_zero_rating | solidity_lift/carry_spine.qnt:inv_deployed_cost_zero, inv_charge_le_gain, inv_no_retro_free | contracts/Cdp.sol:4133-4158; contracts/Cdp.sol:4190-4203 | `<pending-init-sync>` | `_accruePosition` STEP 1b: `cov = min(_positionCoverage(p), coveredAtLastAccrual)`; `gross = 0` if `cov ≥ principalDebt` else `mulRatio(gross, principalDebt − cov, principalDebt)`; snapshot updated AFTER charging. `_accrueSegments` returns `principalSum = Σ seg.amount` per pool (the coverage denominator). Both pools + fixed segments discounted (HP-43(1)). Event `CoverageApplied` (Cdp.sol:793). |
| CS.port.claim_stamp | solidity_lift/carry_spine.qnt (single-position claim) | contracts/Cdp.sol:603,2689-2699,2727-2729,2908-2910 | `<pending-init-sync>` | `venueCoverageClaimedBy[owner][venue]` stamped to `positionId` at first `registerDeploymentVenue` (STEP 5), cleared on `deregisterDeploymentVenue` and `markVenueLiquidationFailed`; one venue's coverage counts for at most ONE position per owner (kills multi-position double-cover). |
| CS.port.coverage_interface | port-only (L0 seam) | contracts/interfaces/ICarryCoverage.sol | `<pending-init-sync>` | `ICarryCoverage` (`coverageOf`, `depositPrincipal`) impl by DeploymentVaultBase; `ICanonicalVenueSource` (`isFactoryVault`, `canonicalVenue`) impl by DeploymentVaultFactory. `coverageOf = min(convertToAssets(balanceOf(u)), depositPrincipal(u))` on `DeploymentVaultBase` — principal cap means marked-up quotes never mint coverage (HP-38b). The CS-3 `CuratorVault` implementation DIVERGES (F3 ruling 2026-09-07): `coverageOf = depositPrincipal(u)`, no claim term, no venue read — see `DV.port.curator_vault_recall`. |
| CS.port.deploy_wiring | port-only (deploy conformance) | script/DeployFullSystem.s.sol:715-747,1216-1229 | `<pending-init-sync>` | `_wireCarrySpine`: factory + 4 audited templates + one in-sim canonical target, then SET-ONCE `cdp.setDeploymentVaultFactory`. `_assertConformance` reverts the sim if `cdp.deploymentVaultFactory() != dvFactory` or the templates are missing — "deployed debt is free" can never ship as dead surface. |
| CS.port.containment_predicate | docs/CS3-CONTAINMENT-DESIGN.md §4-§5 (board T15, rulings C2/C3/C4) | contracts/vaults/DeploymentVaultFactory.sol:13-20,284-298 | `78258f96f71cf3c030889c73e082a1dcd709d05e` | CS-3 CONTAINMENT: `canonicalVenue(v)` — the SAME `ICanonicalVenueSource` selector — is rewritten from `isFactoryVault[v] && canonicalTarget[vaultTargetKey[v]]` to `canonicalCoverageVault[v] ∧ ICuratorContainment(curatorRegistry).isListed(v) ∧ .redemptionExposed(v)` (local seam interface, not the full `ICuratorRegistry`, so the factory takes no dependency on a surface 3 sibling lanes are reworking). DV leg RETIRED (C3): a `canonicalTarget`-registered DeploymentVault can never satisfy `canonicalCoverageVault`, so it stays coverage-ineligible. Cdp gains no new wire (C4) — it keeps reading this same selector through `ICanonicalVenueSource`. Every failure mode (unwired registry, no code, revert) returns `false` — charge side. |
| CS.port.coverage_vault_allowlist | docs/CS3-CONTAINMENT-DESIGN.md §4 (ruling C2), §8 (ruling C6/O7) | contracts/vaults/DeploymentVaultFactory.sol:108,125,133,228-251 | `78258f96f71cf3c030889c73e082a1dcd709d05e` | `curatorRegistry` (SET-ONCE, `setCuratorRegistry`, reverts `CuratorRegistryAlreadyWired`) + `canonicalCoverageVault` owner allowlist (`registerCanonicalCoverageVault`/`unregisterCanonicalCoverageVault`, retroactive both directions, pre-renounce curation window). Necessary because `CuratorRegistry.list()` is permissionless (`isFactoryVault`-gated only) — listing proves code identity, not good behaviour, until φ/exclusion/AUM-tracking ship. Both the registry wire and the sim's coverage-vault conjunction (positive) plus a NEGATIVE assertion on the plain canonical DeploymentVault target are DEPLOY-FATAL `require`s in `script/DeployFullSystem.s.sol` `_wireCarrySpine`/`_assertConformance` (precedent `315db6e3`). |
| CS.port.venue_registration_gate | docs/CS3-CONTAINMENT-DESIGN.md §3 (rulings C1/C2) | contracts/Cdp.sol:705,2685-2712 | `78258f96f71cf3c030889c73e082a1dcd709d05e` | `registerDeploymentVenue` STEP 4b: HARD revert `VenueNotCoverageEligible(venue)` when `deploymentVaultFactory.canonicalVenue(venue)` is false/reverting/unwired (gas-capped at `VENUE_VIEW_GAS_LIMIT`). Hard rather than silent-zero (contrast STEP 5's stamp) because a DeploymentVault can never become a CuratorVault — a silent zero would be a permanently mystifying non-reduced rate. Does NOT pin eligibility: `_positionCoverage` re-reads the same predicate live every accrual, so the owner's allowlist stays retroactive in both directions. Direct-to-DV deposits remain ALLOWED at the vault layer (ruling C1) — only the coverage-registration path is gated. |
| CS.port.position_coverage_view | docs/CS3-CONTAINMENT-DESIGN.md §8 (board item O7) | contracts/Cdp.sol:4130-4134 | `78258f96f71cf3c030889c73e082a1dcd709d05e` | PORT-ONLY read view `positionCoverage(positionId) → uint256`: returns `_positionCoverage(p)` for the position right now (pre `min(now, atLastAccrual)` snapshot clamp), `0` for an unknown position instead of reverting. Added so `invariant_noCoverageOutsideExposedSet` (O7 stated literally, `test/invariants/CoverageContainmentInvariants.t.sol`) is directly assertable rather than inferred from interest deltas. |

### Liquidation Engine — 9-step reply chain

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| LE.inv_only_one_in_flight | organs/liquidation_engine.qnt:inv_only_one_in_flight | contracts/liquidation-engine/src/state.rs:19-20 (LIQUIDATION_PROPAGATION single Item) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Single in-flight liquidation, structural. |
| LE.inv_outcome_well_formed | organs/liquidation_engine.qnt:inv_outcome_well_formed | contracts/liquidation-engine/src/reply.rs (LiquidationOutcome enum) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | One of 6 outcomes. |
| LE.inv_timer_window_wellformed | organs/liquidation_engine.qnt:inv_timer_window_wellformed | contracts/liquidation-engine/src/state.rs:92 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-position timer.start_time <= now. |
| LE.inv_stats_capped | organs/liquidation_engine.qnt:inv_stats_capped | contracts/liquidation-engine/src/state.rs:26 (cap 500) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | LIQUIDATION_STATS_CAP = 500 FIFO. |
| LE.inv_liq_fee_capped | organs/liquidation_engine.qnt:inv_liq_fee_capped | packages/membrane/src/liquidation_engine.rs:11-34 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | config.liq_fee <= MAX_LIQ_FEE. |
| LE.inv_liquidation_delay_positive | organs/liquidation_engine.qnt:inv_liquidation_delay_positive | contracts/liquidation-engine/src/contract.rs:52 (default 28800s) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | > 0. |
| LE.inv_owner_governance_distinct | organs/liquidation_engine.qnt:inv_owner_governance_distinct | packages/membrane/src/liquidation_engine.rs (Config) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |
| LE.inv_fee_cap_safety | organs/liquidation_engine.qnt:apply_fee_cap | contracts/liquidation-engine/src/reply.rs:362-388 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `caller_fee * repay_value <= collateral_value` post-cap. Lean: `LiqFeeCap.safe`. |
| LE.inv_threshold_semantics | organs/liquidation_engine.qnt:immediate_threshold | contracts/liquidation-engine/src/reply.rs:295-297 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `immediate = avg_max_ltv * (1 + avg_max_threshold_to_delay)`. Matches docs. |
| LE.inv_chain_complete_structural | (composition: liquidation_flow.qnt) | contracts/liquidation-engine/src/reply.rs (full chain) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Step ordering 1→2→9→3→4→5→6→7→8 enforced. Temporal property at composition level. |
| LE.reply.DEBT_ACCRUE=1 | organs/liquidation_engine.qnt | state.rs:99 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.COLLATERAL_ASSESS=2 | organs/liquidation_engine.qnt | state.rs:101 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.LIQ_QUEUE_TRANSFER=3 | organs/liquidation_engine.qnt | state.rs:103 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.LIQ_QUEUE=4 | organs/liquidation_engine.qnt | state.rs:105 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.SELL_WALL=5 | organs/liquidation_engine.qnt | state.rs:107 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.DEBT_UPDATE=6 | organs/liquidation_engine.qnt | state.rs:109 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.CLAIM_UPDATE=7 | organs/liquidation_engine.qnt | state.rs:111 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| LE.reply.BAD_DEBT=8 | organs/liquidation_engine.qnt | state.rs:113 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | reply_on_error no-op. |
| LE.reply.FEE_TRANSFER=9 | organs/liquidation_engine.qnt | state.rs:115 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |

#### Liquidation Engine — Solidity port-parity (`LEP.port.*`)

PORT-ONLY divergences from Rust, ratified by owner rulings 2026-08-12..14 (the
2026-08-12 liquidation-parameter study). See KNOWN-BY-DESIGN register section
"Liquidation fee + modes rework" (`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`)
for the canonical ruling text. Parity audits MUST NOT flag these as drift from
`membrane-core`. The `LE.*` invariant rows above keep their existing synced SHA
(no new Rust sync); these rows track the intended divergences only.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| LEP.port.caller_fee_ramp | port-only (supersedes LE-D-06 Rust-parity formula, Rust `liquidations.rs:134-138`) | contracts/LiquidationEngine.sol:1506-1694 (`_step9_feeTransfer`; re-based 2026-09-17 after the N12 gate insertion) | `<pending-init-sync>` | `_step9_feeTransfer` STEP 2: `callerRate = min((currentLtv − refLtv)/currentLtv, FEE_RAMP_CAP=2e17)` where `refLtv` = immediate threshold (delayed) or `avgMaxLtv` (instant); Rust pays `currentLtv − avgMaxLtv`. Rebased Euler-v1 ramp, `/currentLtv` self-bounds at 100%, monotone in L (ruling 2026-08-14). THIS entry is LE-D-06's replacement ruling. |
| LEP.port.gas_stipend | port-only | contracts/LiquidationEngine.sol:695-696, 1385-1388 | `<pending-init-sync>` | Basefee-linear gas stipend riding on `callerRate` as an equivalent rate: `stipend = STIPEND_REF_VALUE=20e18 × block.basefee / STIPEND_REF_BASEFEE=5 gwei` (credit value, no oracle; 0 at basefee 0). No Rust analogue. |
| LEP.port.gas_indexed_chunk_floor | port-only | contracts/LiquidationEngine.sol:2078-2125 | `<pending-init-sync>` | `_getRepayQuantities` effective `dMin = max(liqDebtMinimum, CHUNK_GAS_MULT=50 × gasStipend)`. Deploy default `liqDebtMinimum` 100e18→2000e18 (`DeployFullSystem` only, script:347; constructor default unchanged). No Rust analogue. |
| LEP.port.instant_mode | port-only | contracts/LiquidationEngine.sol:731-742, 1325-1460 (re-based 2026-09-17) | `<pending-init-sync>` | Per-position instant-liquidation opt-out `_instantMode[_timerKey(owner,pid)]`: `setInstantLiquidationMode` (owner-self-keyed, reverts `ModeChangeWhileAtRisk` while armed or `currentLtv > avgMaxLtv`); Step 2 uses `threshold = avgMaxLtv` (no window; `TimerStarted` outcome reverts `InstantModeNotLiquidatable`). Event `InstantLiquidationModeSet`; view `instantLiquidationMode`. No Cdp surface change, no Rust analogue. |
| LEP.port.inv_zero_window_is_instant_mode | port-only (owner-ruled 2026-09-17/19; SCI-A3) — rides the `LEP.port.instant_mode` branch above, does not add a new one; LiquidationEngine.sol logic UNCHANGED by the 2026-09-19 cap-model edit, only the upstream label→cap derivation moved | contracts/LiquidationEngine.sol:1346-1358 | `<pending-init-sync>` | `_step2_collateralAssess` STEP 2: `p.instantMode = _instantMode[key] \|\| (address(v) != address(0) && p.avgMaxThresholdToDelay == 0)`. A no-delay-only position (`COL.port.inv_no_delay_iff_cap_above_default` + `CDPP.port.inv_position_single_collateral_class` ⇒ the value-weighted average is exactly 0, never a blend) is forced into instant mode regardless of the borrower's `_instantMode` opt-in — threshold = `avgMaxLtv`, `_step9_feeTransfer`'s `refLtv = avgMaxLtv` (unchanged code, same branch), no `TimerStarted` / `SavedByDelay` lanes ever open, a solvent-side `liquidate` reverts `InstantModeNotLiquidatable`. `instantLiquidationMode(owner, pid)` still reports ONLY the borrower opt-in flag, not this derived state. No Rust analogue. |
| LEP.port.cdp_only_entry | port-only (owner ruling 2026-09-17, change-control N12) | contracts/LiquidationEngine.sol:528, 886-927; contracts/interfaces/IPhaseD.sol:235-245 | `<pending-init-sync>` | `liquidate(positionId, owner, caller)` is `onlyCdp` (`msg.sender == address(positionView)`, `NotCdp()` otherwise; fails closed while unwired) — the split-off engine keeps the CDP's caller set because in Rust the steps are reply handlers behind the CDP's solvency gate (`liquidations.rs:128-130`). The 2-arg `liquidate(positionId, owner)` overload is DELETED (Cdp-only it could only bind the keeper fee to the Cdp — Min-2). Modifier ordered ahead of `nonReentrant` so the deploy scripts' STATICCALL probe (`DeployFullSystem.s.sol` `_assertConformance`, `DeployLiquidationCore.s.sol`) reads `NotCdp`. Permissionless-by-design survivors registered in `scripts/unguarded-mutators.json`: `setInstantLiquidationMode` (self-keyed), `clearRecoveredTimer`. Tests: `test/regression/N12EngineCallerGate.t.sol`, `test/LiquidationEngine.t.sol` `test_Liquidate_OnlyWiredPositionView`/`_UnsetPositionView_FailsClosed`. No Rust surface change (the Rust entry already had this caller set). |
| LEP.port.stats_event_only | port-only (PROPOSAL D1, owner-ruled B9 2026-09-20) | contracts/LiquidationEngine.sol | `<pending-init-sync>` | The engine's liquidation-stat RING is gone: `_stats`, `_statsHead`, `LIQUIDATION_STATS_CAP = 500`, `statsLength()`, `statAt(uint256)` and `StatOutOfBounds` are all deleted. `_appendStat` emits `StatsAppended(positionId, owner, outcome, debtRepaid)` at the identical point in the cascade, so history lives in logs and is UNBOUNDED rather than capped. `LiquidationEvent.blockTime` / `.timerStartedAt` are no longer observable on-chain (the log's own block timestamp replaces the former). PORT DIVERGENCE: `specs/quint` still models `liquidation_stats` (qnt:110) and `inv_stats_capped` (qnt:805) — the two-repo Quint change is a tracked follow-up, NOT this repo. `Cdp.liquidationStatsLength` is a SEPARATE counter and is untouched. |
| LEP.port.transient_result_handoff | port-only (PROPOSAL D3, owner-ruled B5 2026-09-20) | contracts/LiquidationEngine.sol | `<pending-init-sync>` | The settlement record the CDP reads back after `liquidate()` returns lives in EIP-1153 TRANSIENT storage (`_lrPositionId`/`_lrOwner`/`_lrDebtRepaid`/`_lrFullyLiquidated`/`_lrTimerOnly`/`_lrValid`) instead of a storage struct. The only consumer is `Cdp.liquidate`, which reads `lastLiquidationResult()` in the SAME transaction. OBSERVABLE CHANGE: once the transaction ends the record is gone, so an out-of-transaction `lastLiquidationResult()` reports the empty/invalid tuple. The getter signature, the in-transaction values and the CDP readback are unchanged. INTEGRATION (2026-09-20): master's recall-only Disco-clock stamp reads the transient `_lrFullyLiquidated`, preserving `if (!p.recallOnly \|\| fullyLiquidated)` exactly. |
| LEP.port.inv_packed_config_bounded | port-only (PROPOSAL D14, owner-ruled B9 2026-09-20) | contracts/LiquidationEngine.sol | `<pending-init-sync>` | `liqDebtMinimum` and `residualDustValue` are packed as `uint96`, `liquidationDelay` as `uint64`. Every write path — `setLiqDebtMinimum`, `setResidualDustValue`, both `liquidationDelay` paths AND the constructor's narrowing of `MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE` / `DEBT_MINIMUM` — reverts `ConfigValueAboveCap(value, cap)` rather than truncating on the cast. The constructor guard folds away at compile time for today's constants (0 B, 0 gas) and exists so a future defaults change fails the deploy instead of storing a wrapped value. CAPITAL_LOSS_SURFACE row GB-D14. |

### Liq Queue — bid auction

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| LQ.inv_max_premium_within_bounds | organs/liq_queue.qnt:inv_max_premium_within_bounds | contracts/liq-queue/src/contract.rs:233 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1 <= max_premium <= 50. |
| LQ.inv_bid_threshold_within_bounds | organs/liq_queue.qnt:inv_bid_threshold_within_bounds | contracts/liq-queue/src/contract.rs:272 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1M <= bid_threshold <= 10M. |
| LQ.inv_slots_match_max_premium | organs/liq_queue.qnt:inv_slots_match_max_premium | contracts/liq-queue/src/contract.rs:308-322 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `slots.len() == max_premium + 1`. |
| LQ.inv_bid_id_monotone | organs/liq_queue.qnt:inv_bid_id_monotone | contracts/liq-queue/src/types.rs:111 (Queue.current_bid_id) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | IDs assigned monotonically. |
| LQ.inv_total_bid_amount_matches_active_sum | organs/liq_queue.qnt:inv_total_bid_amount_matches_active_sum | contracts/liq-queue/src/types.rs:200 (PremiumSlot) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Slot.total_bid_amount = Σ active bid.amount. |
| LQ.inv_waiting_bids_capped | organs/liq_queue.qnt:inv_waiting_bids_capped | contracts/liq-queue/src/bid.rs:133-136 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= config.maximum_waiting_bids. |
| LQ.inv_active_bid_no_wait_end | organs/liq_queue.qnt:inv_active_bid_no_wait_end | contracts/liq-queue/src/bid.rs:179 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Activation clears wait_end. |
| LQ.inv_waiting_bid_has_wait_end | organs/liq_queue.qnt:inv_waiting_bid_has_wait_end | contracts/liq-queue/src/bid.rs:127 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Waiting state has Some(wait_end). |
| LQ.inv_product_snapshot_positive | organs/liq_queue.qnt:inv_product_snapshot_positive | contracts/liq-queue/src/contract.rs:254,314 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Initialized to 1; only mutated by liquidation math (never zero except at truncation reset). |
| LQ.inv_consumption_lowest_premium_first | organs/liq_queue.qnt:inv_consumption_lowest_premium_first | contracts/liq-queue/src/bid.rs:379 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Loop iterates 0..max_premium ascending. |
| LQ.inv_no_reply_handlers | organs/liq_queue.qnt:inv_no_reply_handlers | contracts/liq-queue/src/contract.rs:29 (comment) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural — no reply() entry point. |
| LQ.inv_no_stability_pool | organs/liq_queue.qnt:inv_no_stability_pool | docs/CDP_MODULAR_PARITY.md:163,422 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | SP removed; no references in liq-queue source. |
| LQ.inv_only_positions_liquidates | organs/liq_queue.qnt:inv_only_positions_liquidates | contracts/liq-queue/src/bid.rs:359 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Liquidate auth = positions_contract only. |
| LQ.inv_owner_governance_distinct | organs/liq_queue.qnt:inv_owner_governance_distinct | packages/membrane/src/liq_queue.rs:183 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |
| LQ.inv_active_mask_matches_bids | port-only | `<port-only>` | `HEAD` | PORT-ONLY tier-occupancy index (R1 gas work). Bit `p` of `activeTierMask[asset]` is set iff `slots[asset][p].bids.length > 0 \|\| slots[asset][p].totalBidAmount > 0` (an OR — a floored `_accrueBid` can strand dust in `totalBidAmount` after the last bid is popped, and that dust must stay in the masked supply sum), for EVERY `p` in `[0, MAX_PREMIUM]` — independent of the queue's current `max_premium`. No Rust counterpart: the Rust walk re-reads every slot. Fuzzed by `test/invariants/LiqQueueInvariants.t.sol::invariant_active_mask_matches_bids`. |
| LQ.inv_waiting_mask_matches_waiting_bids | port-only | `<port-only>` | `HEAD` | PORT-ONLY tier-occupancy index (R1 gas work). Bit `p` of `waitingTierMask[asset]` is set iff `slots[asset][p].waitingBids.length > 0`, for EVERY `p` in `[0, MAX_PREMIUM]`. Fuzzed by `test/invariants/LiqQueueInvariants.t.sol::invariant_waiting_mask_matches_waiting_bids`. |

## Supporting organs (Phase C / Amendment 8) — full coverage

### Acquisition

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AQ.inv_history_capped | organs/acquisition.qnt:inv_history_capped | contracts/acquisition/src/state.rs:18-33 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= 365 entries. |
| AQ.inv_window_id_monotone | organs/acquisition.qnt:inv_window_id_monotone | contracts/acquisition/src/contract.rs:209-288 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Window IDs strictly increase. |
| AQ.inv_pool_under_max | organs/acquisition.qnt:inv_pool_under_max | contracts/acquisition/src/contract.rs:601-900 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | accrued_pool ≤ max_mbrn_emission. |
| AQ.inv_bump_rate_capped | organs/acquisition.qnt:inv_bump_rate_capped | contracts/acquisition/src/contract.rs:707-768 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | bump_rate ≤ max_bump_rate. |
| AQ.inv_intent_ratios_well_formed | organs/acquisition.qnt:inv_intent_ratios_well_formed | contracts/acquisition/src/contract.rs:326 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Σ ratio ≈ 1. |
| AQ.inv_clawback_window_consistency | organs/acquisition.qnt:inv_clawback_window_consistency | contracts/acquisition/src/contract.rs:364 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | vested_at = deposit_time + cliff. |
| AQ.inv_first_deposit_starts_timers | organs/acquisition.qnt:inv_first_deposit_starts_timers | contracts/acquisition/src/contract.rs:339-344 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | window_timers_started ↔ first_deposit_time set. |
| AQ.inv_owner_governance_distinct | organs/acquisition.qnt | packages/membrane/src/acquisition.rs:184-200 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

### Governance

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| GOV.inv_proposal_count_monotone | organs/governance.qnt:inv_proposal_count_monotone | contracts/governance/src/state.rs (PROPOSAL_COUNT) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | All keys ≤ count. |
| GOV.inv_pending_below_threshold | organs/governance.qnt:inv_pending_below_threshold | contracts/governance/src/contracts.rs:257-262 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Pending ⇒ aligned < required_stake. |
| GOV.inv_active_above_threshold | organs/governance.qnt:inv_active_above_threshold | contracts/governance/src/contracts.rs:428-435 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Active proposals have ≥ required_stake aligned. |
| GOV.inv_no_self_voting | organs/governance.qnt:inv_no_self_voting | contracts/governance/src/contracts.rs:309-318 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Submitter cannot vote on their own proposal. |
| GOV.inv_executed_no_expired | organs/governance.qnt:inv_executed_no_expired | contracts/governance/src/contracts.rs:585-586 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Cannot execute past expiration. |
| GOV.inv_time_ordering | organs/governance.qnt:inv_time_ordering | contracts/governance/src/contracts.rs:231-236 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | start ≤ end ≤ delayed_end ≤ expiration. |
| GOV.inv_quorum_threshold_bounded | organs/governance.qnt:inv_quorum_threshold_bounded | packages/membrane/src/governance.rs:12,15 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Quorum ≥ 33%, threshold ≥ 51%. |
| GOV.inv_voting_period_bounded | organs/governance.qnt:inv_voting_period_bounded | packages/membrane/src/governance.rs:16 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1-14 day window. |
| GOV.inv_required_stake_bounded | organs/governance.qnt:inv_required_stake_bounded | packages/membrane/src/governance.rs:19 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1k-5k MBRN. |
| GOV.inv_owner_governance_distinct | organs/governance.qnt | packages/membrane/src/governance.rs:170-199 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

### Staking

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| ST.inv_totals_match_staked | organs/staking.qnt:inv_totals_match_staked | contracts/staking/src/state.rs (STAKING_TOTALS) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Σ STAKED.amount = totals.stakers. |
| ST.inv_min_stake_per_deposit | organs/staking.qnt:inv_min_stake_per_deposit | contracts/staking/src/contract.rs:497-549 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per deposit ≥ 1 MBRN. |
| ST.inv_lock_within_ceiling | organs/staking.qnt:inv_lock_within_ceiling | contracts/staking/src/contract.rs:2527 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | locked_until ≤ stake_time + ceiling. |
| ST.inv_unstaking_period_floor | organs/staking.qnt:inv_unstaking_period_floor | packages/membrane/src/staking.rs:206-239 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | ≥ 7 days (Amendment 4). |
| ST.inv_max_commission_capped | organs/staking.qnt:inv_max_commission_capped | contracts/staking/src/contract.rs:131,151 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | ≤ 100%. |
| ST.inv_delegations_bidirectional | organs/staking.qnt:inv_delegations_bidirectional | contracts/staking/src/contract.rs:1018-1116 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | delegated ↔ delegated_to consistency. |
| ST.inv_fee_event_rates_nonneg | organs/staking.qnt:inv_fee_event_rates_nonneg | contracts/staking/src/contract.rs:1568-1698 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-MBRN rate stored, never negative. |
| ST.inv_owner_governance_distinct | organs/staking.qnt | packages/membrane/src/staking.rs:206-239 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

### Vesting

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| VS.inv_total_allocation_under_cap | organs/vesting.qnt:inv_total_allocation_under_cap | contracts/vesting/src/contract.rs:630-793 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Σ allocations ≤ total_allocation. |
| VS.inv_amount_withdrawn_under_amount | organs/vesting.qnt:inv_amount_withdrawn_under_amount | contracts/vesting/src/contract.rs:572-626 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per allocation. |
| VS.inv_schedule_withdrawn_under_total | organs/vesting.qnt:inv_schedule_withdrawn_under_total | contracts/vesting/src/contract.rs:978-1084 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per VestingSchedule. |
| VS.inv_transmutation_balance | organs/vesting.qnt:inv_transmutation_balance | contracts/vesting/src/contract.rs:1124-1150 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | OLD_MBRN - MINTED == TOTAL_OLD. |
| VS.inv_owner_governance_distinct | organs/vesting.qnt | packages/membrane/src/vesting.rs:142-157 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

#### Vesting — Solidity port-parity (`VS.port.*`)

Port-only founder proportional vest — NO Rust analogue. See
`specs/verbose/03-auxiliary-economic.md` §3.7. `<pending-init-sync>` keeps
these rows out of the Rust-drift pass (Part 1); the Solidity-existence gate
(Part 2) guards them.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| VS.port.founder_vest | organs/vesting.qnt:WithdrawFounderUnlocked | contracts/Vesting.sol:448-478 | `<pending-init-sync>` | Rebase-at-claim proportional vest: claimable = min(elapsed/4y,1)·9%·(totalSupply−founderMinted)−founderMinted, clamped ≥0. Basis invariant under own claims; outside `total_allocation_cap` by design. Claims at/after the end auto-finalize (see founder_finalize). |
| VS.port.founder_finalize | organs/vesting.qnt:FinalizeFounderVest | contracts/Vesting.sol:489-508 | `<pending-init-sync>` | Permissionless one-shot crank at/after `founderVestStart + 4y`: freezes `founderFinalEntitlement = max(⌊9%·basis⌋, founderMinted)`. The vest total NEVER grows past the end; frozen IOU is growth- and burn-immune. |
| VS.port.founder_unlock_formula | organs/vesting.qnt:founder_unlocked_amount | contracts/Vesting.sol:628-645 | `5b26614` | Post-finalize: frozen `finalEntitlement − founderMinted`. Pre-finalize: single-floor `mulRatio(basis, 9e16·elapsed, 1e18·4y)`; inclusive clamp at `elapsed == FOUNDER_VEST_DURATION_S`; saturating basis. |
| VS.inv_founder_minted_under_ratio | organs/vesting.qnt:inv_founder_minted_under_max_basis | contracts/Vesting.sol:473-475 | `<pending-init-sync>` | CLAIM-SITE-ONLY runtime check (burn-transient), pre-finalize branch; ghost max-basis form in L5 (`invariant_founder_minted_under_max_basis`). Predicate: `contracts/invariants/VestingInvariants.sol:104`. |
| VS.inv_founder_start_set | organs/vesting.qnt:inv_founder_start_set | contracts/Vesting.sol:683-685 | `5b26614` | Global `_checkInvariants()` tail. Predicate: `contracts/invariants/VestingInvariants.sol:114`. |
| VS.inv_founder_minted_under_final | organs/vesting.qnt:inv_founder_final_frozen | contracts/Vesting.sol:689-694 | `5b26614` | Post-finalize frozen-ceiling bound; burn-robust, lives in the global `_checkInvariants()` tail guarded by `founderVestFinalized`. Predicate: `contracts/invariants/VestingInvariants.sol:128`. |

### Revenue Distributor

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| RD.inv_split_sums_to_one | organs/revenue_distributor.qnt:inv_split_sums_to_one | packages/membrane/src/revenue_distributor.rs:30-38 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | disco+junior+senior+reserve = 1. |
| RD.inv_promises_nonneg | organs/revenue_distributor.qnt:inv_promises_nonneg | contracts/revenue-distributor/src/contract.rs:173-250 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | All promise amounts ≥ 0. |
| RD.inv_distribution_prop_subset_of_promises | organs/revenue_distributor.qnt | contracts/revenue-distributor/src/contract.rs:323 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural. |
| RD.inv_failed_distributions_nonneg | organs/revenue_distributor.qnt:inv_failed_distributions_nonneg | contracts/revenue-distributor/src/reply.rs:85-86 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| RD.inv_reserve_nonneg | organs/revenue_distributor.qnt:inv_reserve_nonneg | contracts/revenue-distributor/src/contract.rs:369 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| RD.inv_owner_governance_distinct | organs/revenue_distributor.qnt | packages/membrane/src/revenue_distributor.rs:51-77 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |
| RD.reply.DISTRIBUTION_REPLY_ID=1 | organs/revenue_distributor.qnt | contracts/revenue-distributor/src/reply.rs:18 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| RD.reply.REVENUE_DESTINATION_REPLY_ID=2 | organs/revenue_distributor.qnt | contracts/revenue-distributor/src/reply.rs:99 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| RD.reply.TAKE_REVENUE_REPLY_ID=3 | organs/revenue_distributor.qnt | contracts/revenue-distributor/src/reply.rs:123 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |

#### Revenue Distributor — Solidity port-parity (`RDP.port.*`)

These rows pin port-only behavior to the **Solidity** implementation, so the
`check_drift.sh` Solidity-existence gate (Part 2) guards `RevenueDistributor.sol`
directly. `<pending-init-sync>` keeps them out of the Rust-drift pass (Part 1).
The held-revenue + sub-sink-wiring surface has NO Rust analogue — see
`specs/verbose/02-tranche-disco-revenue.md` §1.3 *Port divergence*.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| RDP.port.disco_approve_pull | port-only (BUGFIX) | contracts/RevenueDistributor.sol:1083-1097 | `<pending-init-sync>` | `_creditDisco` approves+lets Disco PULL (mirrors `_creditTrancheRevenue`); fixes the transfer-then-call double-transfer vs the real `LtvDisco.addExcessYield`. |
| RDP.port.held_revenue_conserved | port-only | contracts/RevenueDistributor.sol:746-813 | `<pending-init-sync>` | `distribute` routes an unset/reverted sink's portion to `heldTransmuter{Junior,Senior}For`/`heldDiscoFor`; CDT stays in-contract (never stranded, never pushed to `address(0)`). |
| RDP.port.flush_refill_priority | mirrors BAD_DEBT_WATERFALL.md §5.2 | contracts/RevenueDistributor.sol:1115-1160 | `<pending-init-sync>` | On flush the senior haircut-refill claim is FIFO-prioritized before the senior remainder credit. |
| RDP.port.flush_held_crank | port-only | contracts/RevenueDistributor.sol:1179-1190 | `<pending-init-sync>` | `flushHeld(asset)` permissionless retry crank + `heldAssets()` enumeration. |
| RDP.port.sink_set_once | port-only | contracts/RevenueDistributor.sol:1203-1227 | `<pending-init-sync>` | `setTransmuter`/`setDiscoExcessYield` wire a deferred sink ONCE (re-point → `SinkAlreadyWired`) and auto-flush held revenue on wire. |
| RDP.port.founder_skim | solidity_lift/founder_flows.qnt:Distribute | contracts/RevenueDistributor.sol:623-637 | `<pending-init-sync>` | STEP D-2.5: 1% off-the-top founder skim of GROSS, pre-split, strict-`<` auto-expiry at `founderVestStart + 4y`; `feeSplit` exact complement (Lean `fee_split_exact`); push in STEP D-5.5; held ledgers/flush see post-skim only. Invariants: `inv_founder_skim_conserved`, `inv_founder_skim_expired`, `inv_founder_skim_bounded`. |

### Auction

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AU.inv_discount_initial_bounded | organs/auction.qnt:inv_discount_initial_bounded | contracts/auction/src/contracts.rs:181-184 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1% ≤ initial ≤ 10%. |
| AU.inv_discount_increase_bounded | organs/auction.qnt:inv_discount_increase_bounded | contracts/auction/src/contracts.rs:181-184 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 1% ≤ increase ≤ 5%. |
| AU.inv_timeframe_bounded | organs/auction.qnt:inv_timeframe_bounded | contracts/auction/src/contracts.rs:195-197 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 10s..300s. |
| AU.inv_twap_bounded | organs/auction.qnt:inv_twap_bounded | contracts/auction/src/contracts.rs (UpdateConfig) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 60..480 minutes. |
| AU.inv_no_cdt_in_fee_auctions | organs/auction.qnt:inv_no_cdt_in_fee_auctions | contracts/auction/src/contracts.rs:299-302 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | StartAuction rejects CDT. |
| AU.inv_mbrn_sale_allocations_consistent | organs/auction.qnt:inv_mbrn_sale_allocations_consistent | contracts/auction/src/contracts.rs:967-1024 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | cdt_fulfilled ≤ cdt_bad_debt; mbrn_used ≤ mbrn_allocated. |
| AU.inv_mbrn_sale_summed_consistent | organs/auction.qnt:inv_mbrn_sale_summed_consistent | contracts/auction/src/contracts.rs (StartMBRNSale) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | sale.cdt_fulfilled ≤ sale.max_cdt. |
| AU.inv_owner_governance_distinct | organs/auction.qnt | packages/membrane/src/auction.rs:113-150 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

## Infrastructure (Phase D / Amendment 9) — full coverage

### Oracle (multi-source aggregation + Amendment 5 circuit breaker)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| OR.inv_no_duplicate_basket_per_asset | shared/oracle.qnt:inv_no_duplicate_basket_per_asset | contracts/oracle/src/contracts.rs:312 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | DuplicateOracle guard. |
| OR.inv_staleness_capped | shared/oracle.qnt:inv_staleness_capped | contracts/oracle/src/contracts.rs:666 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= MAX_ORACLE_STALENESS_S = 1h. |
| OR.inv_max_deviation_capped | shared/oracle.qnt:inv_max_deviation_capped | contracts/oracle/src/state.rs (Amendment 5) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | <= MAX_PRICE_DEVIATION_PCT. |
| OR.inv_trip_threshold_at_least_max_deviation | shared/oracle.qnt | contracts/oracle/src/state.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Sanity bound. |
| OR.inv_consumers_use_price_safe_structural | shared/oracle.qnt + composition | contracts/cdp/src/, contracts/liquidation-engine/src/, contracts/transmuter/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Every price read is gated by `price_safe`. |
| OR.aggregation_hierarchy | shared/oracle.qnt:aggregate_price | contracts/oracle/src/contracts.rs:648-984 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Pyth → Osmosis TWAP → median(USD-par TWAP) → asset/USD. |
| OR.inv_owner_governance_distinct | shared/oracle.qnt | packages/membrane/src/oracle.rs:92-108 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

#### Oracle route-health — Solidity port (`specs/ORACLE_ROUTE_HEALTH.md`)

Solidity-port-only hardening of the Disco-voted V3-route oracle path; no Rust
origin (the Rust oracle has no route-voting path). Source rows cite the `.sol`.

| Invariant ID | Quint location | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| ORH.inv_median_only_over_liquid_routes | solidity_lift/onboarding_oracle_voting.qnt:inv_median_only_over_liquid_routes | contracts/Oracle.sol:_scanSurvivors/_routeLiqUsd/getMedianRoutePrice; contracts/lib/V3PoolSelector.sol:evalRoute | `HEAD` | §4 USD liquidity floor. A sub-floor route can never be a median input; all-dropped ⇒ NoRouteSurvivors ⇒ legacy fallback (drop-with-fallback). |
| ORH.entry_maturity_authenticity | (no Quint var yet — cardinality var deferred) | contracts/lib/V3PoolSelector.sol:routeMinCardinality/routeIsCanonical; contracts/LtvDisco.sol:_routeHealthyForActive | `HEAD` | §5 entry-only maturity (`observationCardinality ≥ MIN_OBS_CARDINALITY`) + factory authenticity. Gated by `routeHealthGateEnabled`. inv_active_routes_mature pending a cardinality var. |
| ORH.L0_v3_boundary | test/Stream1/RouteHealth.t.sol:test_ISwap_AbiMatches_PoolMinimal,_ForkConformance | contracts/lib/V3PoolSelector.sol:IUniswapV3PoolMinimal,IUniswapV3Factory | `HEAD` | L0 pinned-selector (args) + fork-conformance (observe 2-array return, slot0 cardinality). |

#### Quote-asset switch governance — Solidity port (`ORACLE_ROUTE_HEALTH.md` §14)

Quint module `solidity_lift/onboarding_quote_governance.qnt` — typechecks + passes
`safety` under randomized model-checking. It caught the missing active-set re-filter
on adoption (see `inv_pending_quote_not_active` note).

| Invariant ID | Quint location | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| QG.inv_pending_quote_not_active | onboarding_quote_governance.qnt:inv_pending_quote_not_active | contracts/LtvDisco.sol:resolveQuoteWindow (_recomputeActiveSet on adoption); _recomputeActiveSet (allowed-quote filter) | `HEAD` | A non-allowed-quote route is never active. **Model-found fix**: SWITCH/ADD re-run _recomputeActiveSet to prune now-disallowed routes. |
| QG.inv_quote_vote_bounded_by_stake | onboarding_quote_governance.qnt:inv_quote_vote_bounded_by_stake | contracts/LtvDisco.sol:voteQuoteSwitch | `HEAD` | Each of add/switch/veto ≤ voter Disco-slot stake (non-exclusive). |
| QG.inv_totals_match_votes | onboarding_quote_governance.qnt:inv_totals_match_votes | contracts/LtvDisco.sol:voteQuoteSwitch (tally adjust) | `HEAD` | Window tallies == Σ current-window per-voter votes (re-vote correctness). |
| QG.inv_allowed_quotes_priceable | onboarding_quote_governance.qnt:inv_allowed_quotes_priceable | contracts/LtvDisco.sol:_adoptQuote (quoteHasExogenousPrice gate) | `HEAD` | Every allowed quote has an exogenous USD source (§14.5 normalization precondition). |

#### DeploymentVault — Solidity port (`AUTONOMOUS_COLLATERAL.md` §11.8)

Quint module `solidity_lift/deployment_vault.qnt` — typechecks + passes
`safety` under randomized model-checking (3000 traces × 50 steps). L7:
`scripts/targeted-mut-deployvault.sh` 10/10 KILLED. Audit doc:
`audit/STREAM6-DEPLOYMENT-VAULT-IMPL.md`.

| Invariant ID | Quint location | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| DV.inv_shares_conservation | deployment_vault.qnt:inv_shares_conservation | contracts/vaults/DeploymentVaultBase.sol (OZ ERC20Upgradeable supply accounting; non-transferable `_update`) | `HEAD` | totalSupply == Σ user shares; transfers disabled (mint/burn only). |
| DV.inv_value_conservation | deployment_vault.qnt:inv_value_conservation | contracts/vaults/DeploymentVaultBase.sol (internal ledgers; every receipt balance-delta'd) | `HEAD` | Fuzz mirror: `invariant_noValueCreation` (test/invariants/DeploymentVaultInvariants.t.sol). |
| DV.inv_claims_covered | deployment_vault.qnt:inv_claims_covered | contracts/vaults/DeploymentVaultBase.sol (floor claims; ceil burns) | `HEAD` | Fuzz mirror: `invariant_claimsCovered`. |
| DV.inv_retrievable_le_claim | deployment_vault.qnt:inv_retrievable_le_claim | contracts/vaults/DeploymentVaultBase.sol:retrievableCdt (`min(claim, liquid)`) | `HEAD` | Fuzz mirror: `invariant_retrievableNeverExceedsClaim`; mutation `retrievable_claim_cap` KILLED. |
| DV.inv_divested_no_deploy | deployment_vault.qnt:inv_divested_no_deploy | contracts/vaults/DeploymentVaultBase.sol:_deployExcess (divested guard) | `HEAD` | Deposits stay idle post-divest; deposits revert while divested. |
| DV.port.recall_never_reverts | port-only | contracts/vaults/DeploymentVaultBase.sol:repayUserDebt | `HEAD` | Best-effort recall: handler asserts NO revert across 12.8k fuzz calls; zero-retrievable returns 0 (LE skip path, no ban). Gas pins: retrievableCdt < 150k, repayUserDebt < 500k (`test_Gas_*`). |
| DV.port.transmuter_bound_mirrored | mirrors TRP.port.escrow_only_swap_bound | contracts/vaults/DeploymentVaultBase.sol:_liquidCdt | `HEAD` | USDC-vault retrievable mirrors the LIVE transmute STEP-4 bound + LP floor, MAX_USAGE_FEE haircut (conservative). |
| DV.port.withdraw_accrual_poke | solidity_lift/carry_spine.qnt (inv_no_retro_free consumer) | contracts/vaults/DeploymentVaultBase.sol:_pokeCoverageAccrual | `HEAD` | R4 (owner ruling 2026-09-06). `withdraw`/`redeem` best-effort `Cdp.accrue(owner,[stampedPid])` via the `ICdpAccruePoke` seam, so the covered window settles at PRE-withdraw coverage instead of being retro-charged by STEP 1b's `min(now, at-last-accrual)` clamp. Runs via the `pokeCoverageAccrual` modifier declared BEFORE `nonReentrant` — `coverageOf` returns 0 while the guard is entered, so an in-guard poke would stamp zero coverage (worse than none). Skipped on unset/code-less `cdpContract` (extcodesize precheck reverts in the caller, uncatchable) and on an unstamped owner; gas-capped (`ACCRUE_POKE_GAS`) + `try/catch` so every failure degrades to the pre-R4 charge side, never a blocked withdrawal. Tests: `test/CarrySpine.t.sol:CarrySpineWithdrawPokeTest` (real Cdp x real DeploymentVault4626) incl. `testFuzz_R4_exitLeavesNoUnaccruedWindow`. |
| DV.port.upgrade_delay | port-only | contracts/lib/UpgradeDelay.sol:_authorizeUpgrade | `HEAD` | Announce → 2d → execute, one-shot; renounce = permanent immutability. Mutation `upgrade_gate_drop` KILLED. |
| DV.port.l0_boundaries | port-only (L0) | contracts/interfaces/IExternalVenue4626.sol | `HEAD` | Also IAaveV3PoolMinimal.sol + IStakedUsdeMinimal.sol + IYearnV2VaultMinimal.sol. Pinned-selector + negative-control tests (test/DeploymentVault/L0Conformance.t.sol); fork conformance FORK_URL-gated. |
| DV.port.yearn_v2_share_conversion | port-only | contracts/vaults/DeploymentVaultYearnV2.sol | `HEAD` | Underlying→share conversion rounds UP (never under-withdraw), capped at balance; `_venueLiquid` = min(position, yVault idle funds) — strategy-locked value is priced but never promised to the LE. Mutations `yearn_share_round_down` + `yearn_idle_cap_drop` KILLED. |
| DV.port.curator_vault_recall | docs/CS3-CONTAINMENT-DESIGN.md §7 (ruling C5/C5a) | contracts/vaults/CuratorVault.sol:214,436,586-590,1338,1400,1468,1492,1535,1693,1731,1758,1814 | `78258f96f71cf3c030889c73e082a1dcd709d05e` | CS-3 CONTAINMENT: the whole `DeploymentVaultBase` carry surface ported UP one layer onto `CuratorVault` — `depositPrincipal` (mirrors `DeploymentVaultBase.sol:152`) with a DELIBERATE DIVERGENCE on the debit — `_debitPrincipalProRata` is `mulDiv(principal, sharesBurned, sharesBefore, Ceil)`, pure pro-rata by shares with no `min` against an assets term, because the DV's subtract-by-ASSETS shape (`:1078-1081`) leaves principal HIGH under a loss (free side) on a vault whose share price moves, `coverageOf` DIVERGES (OWNER RULING 2026-09-07, F3): it is `depositPrincipal[user]`, a pure O(1) flow ledger with NO external call, not the DV's `min(convertToAssets(balanceOf(u)), depositPrincipal(u))` mark (`:506-511`) — measurement (`test/CS3CoverageGas.t.sol`) showed the bounded claim walk stops completing inside `Cdp.VENUE_VIEW_GAS_LIMIT` past 3 real DeploymentVault venues and silently prices coverage off a stale `lastVenueTotal` cache, so the mark was laundering a cache rather than detecting losses; ACCEPTED TRADEOFF on the FREE side — an UNREALIZED loss is now invisible, and the intended compensating control (exclusion-on-redemption-failure, T6/T10) IS NOT IMPLEMENTED as of 2026-09-07 (`redemptionExposed` written once at `CuratorRegistry.sol:401`, `isListed` never cleared, and `slash` touches neither), so the gap is OPEN and documented rather than papered, `retrievableCdt` = `min(depositPrincipal[user], _liquidCdtBounded())` (the claim half deleted with the same ruling; the view is a probe and STEP 0 of `repayUserDebt` re-caps at the true claim, mirrors `:488-493`), `repayUserDebt` (mirrors `:546-633`) with the F2 single-top-walk ordering (`taPre = totalAssets()` before any mutation, reused as both the claim cap and the `Ceil` burn basis), a flat 120k `REPAY_RESERVE_GAS`, and a mandatory O(1) allocator/registry debit before the share burn; no optional AUM sync or vault-authored report remains. The R3 PRE-FEE `valueSpent` burn basis is unchanged, and a `pokeCoverageAccrual` modifier remains declared AHEAD of `nonReentrant` on `withdraw`/`redeem` (mirrors R4, `:185-211` — an in-guard poke would stamp `coveredAtLastAccrual = 0`, worse than no poke). A SINGLE new SET-ONCE `setCdpContract` owner setter (not a `CoreParams` field, `CuratorVault.sol:327-340` is constructor-immutable; precedent `Cdp.setDeploymentVaultFactory`, `Cdp.sol:1054-1061`) wires the C5 recall coupling — OWNER RULING 2026-09-07 DELETED `setLiquidationEngine(address)` outright and `onlyLiquidationEngine` now derives the engine live from `Cdp.liquidationEngine()`, so no engine address is stored or accepted anywhere — `p.deployedTo[]` is BOTH the coverage set and the set the LiquidationEngine recalls, so an un-recallable CuratorVault gets banned by `markVenueLiquidationFailed` on first liquidation failure, releasing the coverage stamp. Detail: `specs/verbose/04-infrastructure.md §5.2.2`. |
| CV.port.redemption_phi | PORT-ONLY (owner decisions T9/T13/T16/T17, 2026-09-08) | contracts/RedemptionEngine.sol:_walk; contracts/vaults/CuratorVault.sol:serveRedemption | `169c17c9` | φ uses the queue's trailing `realizedRate` key: below avoidance, withhold `max(live Transmuter utilization fee,50bp) × (a-o)/a`, capped at 5%, from CDT credited to the vault on actual USDC service. Lender remains at par; partial service is prorated; one bounded live quote and one aggregated plain CDT transfer replenish the immutable Transmuter recipient without crediting discovery/rates or fee ledgers. |
| CV.port.tracked_aum | PORT-ONLY (owner T3/T18, 2026-09-08) | contracts/CuratorAllocator.sol; contracts/CuratorRegistry.sol; contracts/vaults/CuratorVault.sol | `HEAD` | All counted CuratorVault capital enters through the immutable allocator, which measures canonical CDT/paired-asset inflow while minting nontransferable shares to the user. Direct deposits fail closed. Share burns atomically debit allocator principal and registry tracked AUM by `min(actual value, pro-rata principal)`. Recall-side debit is O(1) and marks rank dirty; permissionless `pokeRank`, payment, or allocation refreshes the last-settled bucket/avoidance cache. |
| CV.port.initcode_store | PORT-ONLY (factory size containment, 2026-09-08) | contracts/CuratorVaultFactory.sol:CuratorVaultInitCodeStore,createCuratorVault,predictCuratorVault | `HEAD` | The factory constructor creates an immutable runtime container equal to the exact `CuratorVault` creation bytecode. Deployment copies those bytes, appends the encoded constructor args, and executes CREATE2 from the factory itself, preserving factory-address prediction and deployed code while keeping base and Rule factory runtimes below EIP-170. |

#### LiquidationQueue cross-asset profile system — Solidity port (`DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A9, HP-50/51/52/52b/53)

Quint module `solidity_lift/lq_profiles.qnt` — typechecks + passes `safety`
under randomized model-checking (20000 traces × 25 steps). PORT-ONLY (N4): no
Rust analogue; `.sol` follows this gate (W3 impl). The load-bearing property
(HP-50) — *the queue never believes it has more consumable CDT than exists* —
is enforced along two independent seams; a deliberately-broken variant that
drops the eager cross-asset update (HP-52) violates the DEPTH seam in 65ms
while the CDT seam stays green, confirming the depth invariant catches
overstatement that conservation accounting alone cannot see.

| Invariant ID | Quint location | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| LQP.port.deferred_settlement | port-only (PROPOSAL D15, owner-ruled B6 2026-09-20) | contracts/LiqQueue.sol; contracts/test-harness/LiqQueueEagerReference.sol | `<pending-init-sync>` | A liquidation RECORDS a draw; the next bidder action (claim / retract / join) FOLDS it. Replaces the eager per-bid settlement walk. The old "bid arrays stay bounded" property is replaced by LAZY COMPACTION of dead records on claim/retract. Bidder payout can differ from the eager path by wei-level rounding in EITHER direction (worst measured 9,859 wei on 378e18, join-time snapshot) and strands as escrow dust; NOT steerable (200-round attacker test). PORT-ONLY vs Rust — Quint never modelled the settlement walk. Differential oracle: `LiqQueueEagerReference.sol` + `test/LiqQueueDeferredDifferential.t.sol`. CAPITAL_LOSS_SURFACE row GB-D15. |
| LQP.port.inv_grow_never_reinits_live_tier | port-only (D13, owner-accepted 2026-09-20) | contracts/LiqQueue.sol | `<pending-init-sync>` | `updateQueue`'s grow loop initialises a tier in `(oldMax, newMax]` IFF that tier is VIRGIN (`s.productSnapshot == 0`). A tier left occupied and drawn above a previously shrunk window keeps its `productSnapshot`, so `Σ live bids ≤ s.totalBidAmount` survives a shrink→grow round trip. Accepted side effects: the round trip is a true no-op (the claim-inflation lever is gone), and `getSlot().productSnapshot` on a re-exposed live tier returns the DRAWN value, not `1e18`. Verbose-spec row `V-LQ-26`; CAPITAL_LOSS_SURFACE row GB-D13. |
| LQ.inv_never_overstate_depth | lq_profiles.qnt:inv_never_overstate_depth | `<pending-W3-impl>` | `HEAD` | DEPTH seam (HP-50/52): `belief[slot] ≤ trueContrib(slot)` — eager cross-asset update keeps them equal; understatement is the safe direction. Bites on a missed cross-leg patch. |
| LQ.inv_no_overpay | lq_profiles.qnt:inv_no_overpay | `<pending-W3-impl>` | `HEAD` | CDT seam (HP-50/51): `cdtFilled ≤ physIn + potFunded` — never pay out more CDT than ever existed. |
| LQ.inv_pot_solvent | lq_profiles.qnt:inv_pot_solvent | `<pending-W3-impl>` | `HEAD` | HP-51 min-of pot clamp (`min(commitments, pot×usable)`, HP-47 fraction) keeps `pot ≥ 0`; a swap-drained pot deflates virtual bids gracefully (no phantom fill). |
| LQ.inv_conservation | lq_profiles.qnt:inv_conservation | `<pending-W3-impl>` | `HEAD` | `cdtFilled == physConsumed + potDrawn` — accounting closure across physical + virtual escrow (HP-51). |
| LQ.inv_registry_cap | lq_profiles.qnt:inv_registry_cap | `<pending-W3-impl>` | `HEAD` | HP-52b: ≤ C active profile legs per slot; native single-leg pool exempt (HP-53). C is a code constant (HP-54 gas profiling; §A11 pins 32 provisional). |
| LQ.inv_registry_dedup | lq_profiles.qnt:inv_registry_dedup | `<pending-W3-impl>` | `HEAD` | HP-52b: registry dedupes — one profile per unique election combo. |
| LQ.inv_native_counted | lq_profiles.qnt:inv_native_counted | `<pending-W3-impl>` | `HEAD` | HP-53: native pools never evicted/displaced — `belief[slot] ≥ nativePool[slot]`. |

### Osmosis Proxy

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| OX.inv_owners_nonempty | infrastructure/osmosis_proxy.qnt:inv_owners_nonempty | contracts/osmosis-proxy/src/state.rs:36 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | At least one owner always. |
| OX.inv_supply_nonneg | infrastructure/osmosis_proxy.qnt:inv_supply_nonneg | contracts/osmosis-proxy/src/state.rs:10-17 (TokenInfo) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | current_supply / burned_supply >= 0. |
| OX.inv_supply_under_cap | infrastructure/osmosis_proxy.qnt:inv_supply_under_cap | contracts/osmosis-proxy/src/contract.rs:779-789 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Mint cap enforced unless debt_auction. |
| OX.inv_supply_history_capped | infrastructure/osmosis_proxy.qnt:inv_supply_history_capped | contracts/osmosis-proxy/src/state.rs:54 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | One snapshot per day, capped. |
| OX.inv_at_least_one_admin_owner | infrastructure/osmosis_proxy.qnt:inv_at_least_one_admin_owner | contracts/osmosis-proxy/src/contract.rs:449 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | At least one owner with non_token_contract_auth. |
| OX.inv_mbrn_mint_restriction | (action precondition: MintTokens) | contracts/osmosis-proxy/src/contract.rs:753-761 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | If restrict_mbrn_mints, only debt_auction may mint MBRN. |
| OX.reply.CREATE_DENOM=1 | infrastructure/osmosis_proxy.qnt | contracts/osmosis-proxy/src/contract.rs (CREATE_DENOM_REPLY_ID) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| OX.reply.SWAP=2 | infrastructure/osmosis_proxy.qnt | contracts/osmosis-proxy/src/contract.rs (SWAP_REPLY_ID) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| OX.reply.USE_BALANCE_SWAP=3 | infrastructure/osmosis_proxy.qnt | contracts/osmosis-proxy/src/contract.rs (USE_BALANCE_SWAP_REPLY_ID) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |

### Neutron Proxy

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| NX.inv_owners_nonempty | infrastructure/neutron_proxy.qnt:inv_owners_nonempty | contracts/neutron-proxy/src/state.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Mirror of OX. |
| NX.inv_supply_nonneg | infrastructure/neutron_proxy.qnt:inv_supply_nonneg | contracts/neutron-proxy/src/state.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| NX.inv_supply_under_cap | infrastructure/neutron_proxy.qnt:inv_supply_under_cap | contracts/neutron-proxy/src/contract.rs (mint cap) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| NX.inv_at_least_one_admin_owner | infrastructure/neutron_proxy.qnt:inv_at_least_one_admin_owner | contracts/neutron-proxy/src/contract.rs (UpdateConfig auth) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | |
| NX.inv_vesting_can_mint | (MintTokens precondition) | contracts/neutron-proxy/src/contract.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | vesting_contract authorized for transmutation mints. |

### Discount Vault

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| DV.inv_amounts_nonneg | infrastructure/discount_vault.qnt:inv_amounts_nonneg | contracts/discount_vault/src/contracts.rs:127-185 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-deposit amount >= 0. |
| DV.inv_deposit_times_in_past | infrastructure/discount_vault.qnt:inv_deposit_times_in_past | contracts/discount_vault/src/contracts.rs:153 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | deposit_time <= now. |
| DV.inv_user_keys_match_records | infrastructure/discount_vault.qnt:inv_user_keys_match_records | contracts/discount_vault/src/state.rs (USERS map) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Map key = VaultUser.user. |
| DV.inv_deposits_were_accepted | infrastructure/discount_vault.qnt:inv_deposits_were_accepted | contracts/discount_vault/src/contracts.rs:137 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Deposit precondition; structural. |
| DV.inv_no_discount_vault_link | infrastructure/discount_vault.qnt:inv_no_discount_vault_link | (absence of cross-call) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | OPEN_QUESTIONS.md #5 — code/docs gap. |
| DV.inv_owner_governance_distinct | infrastructure/discount_vault.qnt | packages/membrane/src/discount_vault.rs:66-77 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Amendment 4. |

### Tokenfactory (interface contract)

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| TF.inv_authority_consistency | infrastructure/tokenfactory.qnt:inv_authority_consistency | osmosis-std::tokenfactory bindings | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | created_denoms ⇔ authority_for. |
| TF.inv_mint_burn_only_authority | infrastructure/tokenfactory.qnt:inv_mint_burn_only_authority | tokenfactory module behavior | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural. |
| TF.inv_no_unauthorized_mint | infrastructure/tokenfactory.qnt:inv_no_unauthorized_mint | tokenfactory module behavior | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Structural via Mint precondition. |

## Autonomous adapter-wiring — Solidity port-parity (`AAW.port.*`)

**PORT-ONLY, no Rust counterpart** (`membrane-core` onboarding is
governance-driven). Cross-organ mechanism spanning Oracle + Cdp +
LiquidationEngine + LiqQueue + LtvDisco + the new `contracts/oracle/` adapter
stack and `contracts/interfaces/` (`IOracleTemplateFactory`/`IOracleView`/`IERC4626Rate`).
Canonical source: design memo `docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md`
(rulings R1–R5, provenance date **2026-08-23**); canonical spec
`specs/AUTONOMOUS_COLLATERAL.md` §12; registered in
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`. Parity audits MUST NOT flag any
of it as drift. `.qnt` specs are intentionally NOT extended (PORT-ONLY); the
`<pending-init-sync>` marker keeps these rows out of the Rust-drift pass (Part 1)
while the Solidity-existence gate (Part 2) guards them.

| Invariant ID | Quint / origin | Solidity source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AAW.port.oracle_factory_gate | port-only (memo R1/A1/A2, 2026-08-23) | contracts/Oracle.sol:86,91,249,259 | `<pending-init-sync>` | `oracleFactory` + `adapterSource` state; `setOracleFactory` (AAW-A1) / `setAdapterSource` (AAW-A2) both `onlyOwner`, launch-window. `setAdapterSource` reverts `FactoryNotSet` / `NotFactoryAdapter` unless `IOracleTemplateFactory.isAdapter(adapter)`. Tests: `test/Oracle4626Adapter.t.sol`. |
| AAW.port.adapter_authoritative_failclosed | port-only (memo R2, 2026-08-23) | contracts/Oracle.sol:427-437,526-533 | `<pending-init-sync>` | STEP GP-0.5 (`getPrice`) / IPS-0.5 (`isPriceSafe`): a wired `adapterSource[asset]` outranks routes/legacy and is fail-closed — `ok==false` ⇒ `revert PriceUnavailable` / `isPriceSafe==false`, NO fallthrough. |
| AAW.port.adapter_stack | port-only (memo, 2026-08-23) | contracts/oracle/Adapter4626Base.sol, Erc4626UnwrapAdapter.sol, OracleTemplateFactory.sol | `<pending-init-sync>` | 4626-unwrap price stack (`share-rate × underlying-USD`); growth-clamp + realizability probe; factory MINTING permissionless, template set sealed by one-way `freezeRegistration()`; `isAdapter` gate. Interfaces: `IOracleTemplateFactory`/`IOracleView`/`IERC4626Rate`. Tests: `test/Oracle4626Adapter.t.sol`. |
| AAW.port.cdp_asset_token_create_once | port-only (memo R3, 2026-08-23; injectivity added 2026-09-17; re-keyed by SEGMENT + anchor-gated per owner ruling / refuter F1, 2026-09-19) | contracts/Cdp.sol:806,814,817,1083-1110; segment guard: 479,1093-1095,1122-1124,1126-1136; anchor guard: 489,1089-1092 | `<pending-init-sync>` | `setAssetToken` auth becomes owner-OR-`ltvDisco`; create-once per denom (`AssetTokenAlreadyWired`). Reuses the existing `ltvDisco` field as authoriser. INJECTIVE PER SEGMENT (2026-09-19, was per-token 2026-09-17): reverse map `denomOfSegment` (`Cdp.sol:479`) keyed by `segmentKey(token, ltvCap)` (`Cdp.sol:1093-1095`) rejects a token already wired under a different denom AT THE SAME `(token, ltvCap)` segment (`TokenAlreadyWired(token, existingDenom)`, `Cdp.sol:814`, reverted `:1095`), so `denomOfSegment[segmentOf(d)]==d` (`segmentOf`, `Cdp.sol:1122-1124`) for every wired denom `d` — a SECOND denom for the same token at a DIFFERENT cap is allowed, but ONLY for the owner (segment evolution). ANCHOR-GATED for the AUTONOMOUS caller (2026-09-19, refuter F1): `firstDenomOfToken` (`Cdp.sol:489`) records the first denom ever wired for a token; `setAssetToken` reads it (`Cdp.sol:1089`) BEFORE the segment check and, when `msg.sender==ltvDisco`, reverts `AutonomousSegmentNotAllowed(token, existingDenom)` (`Cdp.sol:817`, checked `:1090-1092`) if already set — so BA-7's self-wire may list a token only while it has NO segment yet at ANY cap, closing the free default-cap segment a permissionless `bootstrapAssetIfNeeded` could otherwise attach to an already-listed launch asset. `ltvCap` is read TOLERANT via `_ltvCapOf` (`Cdp.sol:1126-1136`; staticcall `collateral.ltvCap(bytes32)`, folds to 0 on revert/no-code/unregistered ⇒ plain one-denom-per-token until a cap-reporting Collateral is wired). Precondition: `denom` must be registered on `collateral` BEFORE its token is wired here (deploy script + LtvDisco STEP BA-5→BA-7 both register-then-wire); deploy conformance leg `cdp.denomOfSegment(cdp.segmentOf(d))==d` (`DeployFullSystem.s.sol:1475-1478`) catches a violation. Tests: `test/AutonomousCollateralWiring.t.sol`, `test/AssetTokenDenomInjectivity.t.sol`, `test/AssetTokenSegmentInjectivity.t.sol`. |
| AAW.port.engine_collateral_token_create_once | port-only (memo R3, 2026-08-23) | contracts/LiquidationEngine.sol:412,495,660-673 | `<pending-init-sync>` | New `ltvDiscoContract` + `setLtvDiscoContract` (owner, launch-window). `setCollateralToken` owner-OR-disco, create-once (`CollateralTokenAlreadyWired`). Tests: `test/AutonomousCollateralWiring.t.sol`. |
| AAW.port.liqqueue_third_authoriser | port-only (memo R3, 2026-08-23) | contracts/LiqQueue.sol:452,802-805,1057-1060 | `<pending-init-sync>` | New `ltvDiscoContract` + `setLtvDiscoContract` (owner, launch-window). `addQueue` gains disco as a third authoriser (owner/positions/disco); already create-once (`DuplicateQueue`). Tests: `test/AutonomousCollateralWiring.t.sol`. |
| AAW.port.ba7_self_wire | port-only (memo R3/R5, 2026-08-23) | contracts/LtvDisco.sol:422,684,2285-2286,3277-3298 | `<pending-init-sync>` | STEP BA-7: `_bootstrapAsset` self-wires all three organs in one tx iff `denom==bytes32(uint160(token))`; new `liqQueueContract` + `setLiqQueueContract`; band defaults `LQ_DEFAULT_MAX_PREMIUM=30`/`LQ_DEFAULT_BID_THRESHOLD=1e24`. No try/catch — any organ revert aborts the bootstrap. Permissionless + post-renounce. Tests: `test/AutonomousCollateralWiring.t.sol`. |
| AAW.port.r4_atomic_oracle_push | port-only (memo R4, 2026-08-23) | contracts/LtvDisco.sol:2494,3256-3274 | `<pending-init-sync>` | Production bootstrap (`oracleContract!=0 ∧ v3Factory!=0`) must land a route atomically or `revert BootstrapOracleRouteFailed(asset)` — replaces the swallowed `setRouteOracle` catch (half-onboard bug). `v3Factory==0` (route-voting path, `_syncRouteToOracle`) and `oracleContract==0` (harness) stay permissive. |

## Cross-organ compositions (Phase E / Amendment 10) — full coverage

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| X.inv_no_unilateral_capital_loss_path | compositions/membrane.qnt | (conjunction of all per-organ rows) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Top-level Amendment 4 invariant. |
| X.all_safety | compositions/membrane.qnt:all_safety | (every organ's `safety`) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Composite safety. |
| X.inv_bad_debt_visible_aggregate >= 0 | compositions/bad_debt_flow.qnt | contracts/cdp/src/liquidations.rs + transmuter + ltv_disco + auction | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Conservation aggregate. |
| X.inv_bad_debt_disco_freeze_implies_pending | compositions/bad_debt_flow.qnt | contracts/ltv_disco/src/state.rs:35 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Pending bad debt freezes unstake. |
| X.inv_clear_freeze_pairing | compositions/bad_debt_flow.qnt | contracts/auction/src/contracts.rs:1011-1018 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Auction emits ClearBadDebtFreeze on completion. |
| X.inv_no_double_count | compositions/bad_debt_flow.qnt | (cross-organ) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | One sink per dispatched msg. |
| X.inv_revenue_visible_aggregate >= 0 | compositions/revenue_flow.qnt | contracts/cdp/src/revenue.rs + revenue-distributor | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Conservation aggregate. |
| X.inv_split_sums_to_one | compositions/revenue_flow.qnt | revenue-distributor `RevenueSplit` | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Already enforced at module level. |
| X.inv_bad_debt_override_routes_to_cdp | compositions/revenue_flow.qnt | revenue-distributor `BAD_DEBT_ACTIVE` branch | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bad-debt-active routes all CDT to CDP. |
| X.inv_affiliate_points_pairing | compositions/revenue_flow.qnt | revenue-distributor reply.rs:64 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Affiliate pay → Points System call. |
| X.inv_step_in_range | compositions/liquidation_flow.qnt | contracts/liquidation-engine/src/state.rs:98-115 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 9-step IDs valid. |
| X.inv_propagation_iff_active | compositions/liquidation_flow.qnt | liquidation-engine state.rs:19-20 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Single in-flight invariant. |
| X.inv_chain_terminates | compositions/liquidation_flow.qnt | liquidation-engine reply.rs (Step 7 clears) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Apalache temporal: eventually(no_propagation). |
| X.inv_fee_cap_applied_step_2 | compositions/liquidation_flow.qnt | liquidation-engine reply.rs:362-388 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Lean theorem: LiqFeeCap.safe. |
| X.inv_timer_consistency | compositions/liquidation_flow.qnt | liquidation-engine state.rs:92 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Timer state ↔ TimerStarted outcome. |
| X.inv_bad_debt_recorded_when_unpaid | compositions/liquidation_flow.qnt | liquidation-engine reply.rs:932-941 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Step 7 records residual bad debt. |
| X.inv_acquisition_disco_owner_is_contract | compositions/acquisition_to_disco_flow.qnt | contracts/acquisition/src/contract.rs:1267 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | deposit_owner = acquisition_contract. |
| ~~X.inv_acquisition_disco_manager_is_user~~ | ~~compositions/acquisition_to_disco_flow.qnt~~ | ~~contract.rs:1269~~ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **DELETED** — `depositOnBehalf` dropped its `manager` param; acquisition no longer passes a manager (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23). |
| X.inv_acquisition_disco_revenue_dest_is_user | compositions/acquisition_to_disco_flow.qnt | contracts/acquisition/src/contract.rs:1271 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | revenue_destination = user. |
| X.inv_clawback_emits_disco_unstake_and_burn | compositions/acquisition_to_disco_flow.qnt | acquisition contract.rs:487-507 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Pre-cliff withdrawal triggers Disco RequestUnstake + Burn. |
| X.inv_claim_after_cliff_transfers_ownership | compositions/acquisition_to_disco_flow.qnt | acquisition contract.rs:1015-1046 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Cliff passed → UpdateDeposit deposit_owner = user. |
| X.inv_acquisition_total_matches | compositions/acquisition_to_disco_flow.qnt | acquisition contract.rs:1401-1433 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Transmuter ACQ_TOTAL ≈ window total ± 1. |

## Acquisition / Governance / Revenue

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| AQ.inv_emission_window_bounds | organs/acquisition.qnt:inv_emission_window_bounds | contracts/acquisition/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Adaptive emission bounded by config min/max per block. |
| AQ.inv_disco_clawback_ownership | organs/acquisition.qnt:inv_disco_clawback_ownership | contracts/acquisition/src/ (SubmitDeposit call); docs/organs/ltv-disco/README.md (acquisition section) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Acquisition-originated Disco deposits have `deposit_owner = acquisition_contract`. (The former `manager = user` clause is DELETED — `depositOnBehalf` dropped its `manager` param per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23.) |
| AQ.inv_intent_boost_bounded | organs/acquisition.qnt:inv_intent_boost_bounded | docs/README.md:139-144; contracts/acquisition/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | `boost = min(lock/ceiling, 1) * max_boost`. UserBoost currently zero. |
| ST.inv_unbond_period_elapsed | organs/staking.qnt:inv_unbond_period_elapsed | contracts/staking/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Unbonding queue FIFO; withdraw blocked until period elapsed. |
| GV.inv_vote_power_sourced | organs/governance.qnt:inv_vote_power_sourced | contracts/governance/src/; docs/organs/governance/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Vote weight = Staking + Disco deposits at proposal snapshot. |
| VS.inv_vesting_claim_monotone | organs/vesting.qnt:inv_vesting_claim_monotone | contracts/vesting/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Claimable only grows with time; no double claim. |
| RD.inv_promise_distribution_exact | organs/revenue_distributor.qnt:inv_promise_distribution_exact | contracts/revenue-distributor/src/ (SetPromises, DistributePromises) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Σ distributed == Σ promised. |
| AU.inv_debt_auction_closes_bad_debt | organs/auction.qnt:inv_debt_auction_closes_bad_debt | contracts/auction/src/ (SendMBRNForSale / ClearBadDebtFreeze) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Auction completion invokes `ClearBadDebtFreeze` on Disco/Transmuter. |

## Shared / Infrastructure

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| OR.inv_price_fresh | shared/oracle.qnt:inv_price_fresh | contracts/oracle/src/; docs/shared/oracle.md | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Quoted prices under configured staleness window. |
| SD.inv_discount_time_curve | shared/system_discounts.qnt:inv_discount_time_curve | contracts/system_discounts/src/; docs/README.md:131-137 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | First-month + remaining piecewise formula. |
| PS.inv_points_ledger_balanced | shared/points_system.qnt:inv_points_ledger_balanced | contracts/points-system/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Points issuance sums over ledgers match minted total. |
| OX.inv_mint_burn_conservation | infrastructure/osmosis_proxy.qnt:inv_mint_burn_conservation | contracts/osmosis-proxy/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Per-denom totals match CDP + Transmuter + Disco mint/burn calls. |
| NX.inv_mint_burn_conservation | infrastructure/neutron_proxy.qnt:inv_mint_burn_conservation | contracts/neutron-proxy/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Same as Osmosis proxy on Neutron chain. |
| DV.inv_lp_deposit_ledger | infrastructure/discount_vault.qnt:inv_lp_deposit_ledger | contracts/discount_vault/src/; docs/README.md (Discount Vault row) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Sum of user balances equals vault holdings per LP denom. |
| TF.inv_denom_namespace | infrastructure/tokenfactory.qnt:inv_denom_namespace | contracts/tokenfactory/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Denoms created under contract's factory namespace only. |

## Cross-organ compositions

| Invariant ID | Quint location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| X.inv_bad_debt_conserved | compositions/bad_debt_flow.qnt:inv_bad_debt_conserved | contracts/cdp/src/liquidations.rs; contracts/transmuter/src/contract.rs:827-894; contracts/ltv_disco/src/state.rs:35; contracts/auction/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Bad debt + in-flight msgs + sinks conserved across reply chain. |
| X.inv_revenue_conserved | compositions/revenue_flow.qnt:inv_revenue_conserved | contracts/cdp/src/revenue.rs; contracts/revenue-distributor/src/; contracts/staking/src/; contracts/ltv_disco/src/execute.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | CDP `take_revenue` sums equal RevDist distributed sums equal Staking+Disco receipts. |
| X.inv_cdt_monetary_conservation | compositions/membrane.qnt:inv_cdt_monetary_conservation | contracts/osmosis-proxy/src/; contracts/neutron-proxy/src/; CDP mint paths | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Total CDT minted by CDP equals held balances + burned. |
| X.inv_liquidation_reply_chain_complete | compositions/liquidation_flow.qnt:inv_liquidation_reply_chain_complete | docs/cross-organ/liquidation-flow.md; contracts/liquidation-engine/src/; contracts/liq-queue/src/ | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | 9-step reply chain always reaches a terminal state. |
| X.inv_acquisition_to_disco_binding | compositions/acquisition_to_disco_flow.qnt:inv_acquisition_to_disco_binding | contracts/acquisition/src/; docs/organs/ltv-disco/README.md (acquisition section) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | Deposits routed via acquisition carry `deposit_owner = acquisition_contract`. (The former `manager = user` clause is DELETED — `depositOnBehalf` dropped its `manager` param per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23.) |

## Lean arithmetic carve-out (Phase F / Amendment 11) — FULLY PROVED

All seven `sorry` placeholders replaced with concrete proofs. Mathlib pin at `master` (TODO: lock to a commit before first CI run).

| Theorem | Lean location | Rust source (file:lines) | Last synced commit | Notes |
|---|---|---|---|---|
| VTRate.roundtrip_le | lean/MembraneSpec/Arithmetic/VTRate.lean | packages/membrane/src/stability_pool_vault.rs (calculate_vault_tokens / calculate_base_tokens) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Round-trip never increases base; uses `Nat.div_mul_le_self` + `Nat.mul_div_cancel_left`. |
| VTRate.roundtrip_identity_at_unit_rate | lean/.../VTRate.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Identity when staked = supply. |
| VTRate.mint_empty_pool | lean/.../VTRate.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** First-deposit ratio = DEFAULT_VT_PER_BASE. |
| IsqrtMonotone.isqrt_le_isqrt | lean/.../IsqrtMonotone.lean | contracts/ltv_disco/src/ (isqrt usage); docs/README.md:121-127 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Direct `Nat.sqrt_le_sqrt` application. |
| IsqrtMonotone.isqrt_bounds | lean/.../IsqrtMonotone.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** `Nat.sqrt_le` + `Nat.lt_succ_sqrt`. |
| IsqrtMonotone.isqrt_strict_mono_lower_bound | lean/.../IsqrtMonotone.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Riskiest slot's weight is largest. |
| FeeSplit.fee_le_input | lean/.../FeeSplit.lean | contracts/transmuter/src/contract.rs:972-990 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Helper: fee ≤ input when d ≤ 1. |
| FeeSplit.fee_split_exact | lean/.../FeeSplit.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Floor-rounding residual lives entirely in `fee`. |
| InterestAccrual.accrued_additive | lean/.../InterestAccrual.lean | contracts/cdp/src/rates.rs | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Floor-rounded sum-of-parts bounded above by floor of sum. |
| InterestAccrual.accrued_zero | lean/.../InterestAccrual.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Identity at zero elapsed. |
| InterestAccrual.accrued_mono_elapsed | lean/.../InterestAccrual.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Monotone in time. |
| TrancheWaterfall.waterfall_bounds | lean/.../TrancheWaterfall.lean | contracts/transmuter/src/contract.rs:859-872 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Junior + senior loss = amount when amount ≤ j+s. |
| TrancheWaterfall.waterfall_nonneg | lean/.../TrancheWaterfall.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Trivial via `Nat`. |
| LiqFeeCap.liq_fee_cap_safe | lean/.../LiqFeeCap.lean | contracts/liquidation-engine/src/reply.rs:362-388 | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** `caller_fee * repay ≤ collateral` under cap. Both `min` arms covered. |
| DecimalMulRatio.multiplyRatio_eq_div | lean/.../DecimalMulRatio.lean | cosmwasm_std (Decimal::from_ratio) | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** Equality when den > 0. |
| DecimalMulRatio.multiplyRatio_le | lean/.../DecimalMulRatio.lean | same | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | **Proved.** ≤ form covers den = 0 branch. |

## Custody integration (PORT-ONLY, owner ruling 2026-09-08)

| Invariant ID | Quint location | Solidity source | Last synced commit | Notes |
|---|---|---|---|---|
| CU.port.extraction_conservation | — (no Rust/Quint custody analogue) | contracts/Cdp.sol | — | Funded engine fee/sell-wall extraction chooses the attached clone or the CDP pool and transfers the requested amount whenever it reports unskipped success. Detector: `testFuzz_Custody_ExtractionConservesTokens` in `test/CustodyFloorRecycling.t.sol`; both routes and holder tiers. |
| CU.port.explicit_floor | — (no Rust/Quint custody analogue) | contracts/Cdp.sol | — | `ensureUsdcCustody` reconciles at the same $5 floor as deposit/withdraw, returns zero if still pooled, and never creates a bypass clone. Detector: `test_Custody_EnsureRespectsFloorAndPromotesExistingBalance`. |
| CU.port.unavailable_valuation_preserves_custody | — (no Rust/Quint custody analogue) | contracts/Cdp.sol | — | Missing, reverting, unsafe or partially unavailable oracle data cannot move collateral between clone and pool or recycle the clone. Valid safe below-floor valuation restores ordinary demotion. Detector: `testFuzz_Custody_UnavailableValuationCannotChangeIsolation`. |
| CU.port.custody_is_default_on | — (no Rust/Quint custody analogue; PORT-ONLY N4, owner ruling 2026-09-18) | contracts/Cdp.sol (`isCustodiedDenom` derived view; `setAssetToken` `Cdp.sol:1079-1082` is its create-once sole input); contracts/LtvDisco.sol:3141-3162 (STEP BA-7) | — | Every denom with a wired `assetToken` is custodied with NO owner action; custody is derived (`assetToken[d] != 0` — a SINGLE conjunct, since the same-day follow-on ruling deleted the `isCustodyExempt` / `setCustodyExempt` opt-out), not registered and not configurable at all. Consequences pinned: an asset onboarded through the AUTONOMOUS path is custodied post-renounce (BA-7 wires `Cdp.setAssetToken`, and that wire is the activation); a denom with no wired ERC20 is never custodied (the old `CustodyConfigInvalid` invariant, now structural); the absence of a clone source keeps a position POOLED rather than reverting `CustodyImplUnset`; and the predicate is MONOTONIC (false→true only, because `setAssetToken` is create-once), which is what makes the withdraw/close payout-routing hazard of CU-1 unreachable. Detectors: `UsdcBlacklistAuction_DefaultOnCustodyTest` (3 cases incl. `test_DefaultOn_CustodyPredicateIsMonotonic`, `test/UsdcBlacklistAuction.t.sol`); `test_AutonomousBootstrap_AssetIsCustodiedWithNoOwnerCall` and `test_DefaultOnCustody_NoCloneSource_StaysPooledInsteadOfReverting` (`test/AutonomousCollateralWiring.t.sol`, real post-renounce bootstrap). Canonical spec: `specs/FROZEN_COLLATERAL.md` §"Default-on custody" + §"CLOSED BY CONSTRUCTION"; N2 rows CU-1 / CU-6. |
| CU.port.auction_lot_is_frozen_only | — (no Rust/Quint custody analogue; PORT-ONLY N4, owner ruling 2026-09-19) | contracts/Cdp.sol `quoteFrozenAuction` (`:3909`), `extractFrozenCollateral` (`:4399`), `_removeFrozenCustodiedCollateral` (`:4041`) | — | A blacklist auction sells ONLY the entries `_isFrozenFor(positionId, denom)` reports frozen — not, as before, every custodied entry the position held. `extractFrozenCollateral` runs three ordered steps: EVACUATE each non-frozen custodied balance out of the clone into the CDP pool via `PositionCustody.pushOut` (the reverse of the promote's raw-transfer + `syncIn`); remove ONLY the frozen entries; then `detach(winner)` and clear `custodyOf`. Healthy entries stay on the position, which is left POOLED and re-promoted by its next deposit/withdraw/close (re-promoting inline was rejected — this is an `onlyAuction` settlement tail and a revert there would strand a paid winner). Frozen entries still travel with the container because they are physically immovable. `observedFrozen` counts toward the predicate deliberately: it is the same predicate the delivery uses (quote and lot are the same SET) and the only detection an unknown-ABI issuer has. `routeFrozenToBadDebt`'s "EVERY remaining entry must be frozen" guard is unchanged AND its reachability ON THE UNSOLD BRANCH is unchanged — `Auction.concludeUnsoldBlacklistAuction` is the sole caller and runs INSTEAD OF extraction, so no evacuation has happened when it evaluates. What the change DOES make routine is the state a SOLD auction leaves: the position keeps healthy custodied entries, so a LATER unsold auction fails the guard and its record can be retired by no path at all (settle expired, cancel refused while frozen, conclude reverts) — the refusal is right, the wedge is an OPEN, UNRULED residual, and the guard's reachability in that shape is new. SETTLEMENT-TIME REPRICING (owner-approved 2026-09-19) closes the timing half: `Auction` still stamps `frozenFaceValue` at START but `_effectiveFrozenFace` re-reads `Cdp.quoteFrozenAuction` at settlement, and both `blacklistAuctionPrice` and `settleBlacklistAuction` decay THAT number with NO cap against the snapshot (owner ruling 2026-09-19, "charge for what's delivered, simple"), refusing `NothingToAuction` when the re-read is 0. INVARIANT (restated 2026-09-19): whenever the delivered lot can be valued at settlement, the winner pays the discounted oracle face of the lot ACTUALLY DELIVERED — exactly, not merely at most, because the charge is `mulRatio(liveFace, 1 - d)` and `liveFace` comes from the same `quoteFrozenAuction`, over the same `_isFrozenFor` predicate and the same live clone balances, that `extractFrozenCollateral` uses two calls later in the same transaction (exact to `mulRatio`'s floor, at most 1 wei of CDT and never in the buyer's favour). Two weaker forms are retired: "can never pay for an entry they do not receive" was refuted by SUBSTITUTION under the old cap (a priced entry unfreezes, an equal-or-more-valuable one freezes in its place, the live face does not fall, and the winner pays the full start price for a basket containing none of the original entry), and "never pays MORE than the face delivered" was true but one-sided — it permitted paying arbitrarily LESS, which is what the cap did when the lot GREW. Under the equality, per-entry payment holds again as a corollary. It lives in `Auction` because the CDP's only refund channel is `sendExcessTo`, the position owner — the party with the incentive to shrink the lot via the permissionless `probeFrozen`. The snapshot is now a degraded-oracle FALLBACK, not a ceiling and not the charge; one packed `bool` of new storage on `Auction`, none on the CDP. UNKNOWN IS NOT ZERO (2026-09-19): `_resolvePricesView` maps every pricing failure (breaker, stale/unsafe feed, missing route, reverting adapter, unset oracle) to a price of 0, so a frozen entry whose feed degraded mid-auction contributed nothing to the charge while still being delivered inside the container — free to the winner, and selected by the `min`. `quoteFrozenAuction` therefore returns a FOURTH value, `bool fullyPriced` (false iff a frozen entry with a non-zero deliverable amount priced at 0), and `_effectiveFrozenFace` discards the live face when it is false. A DEGRADED START SNAPSHOT IS NOT A FALLBACK EITHER (2026-09-19): `startBlacklistAuction` used to throw the start quote's flag away, so an auction opened during an outage stamped an understated face and — with that snapshot acting as a ceiling — stayed cheap for the whole seven-day window even after recovery. The flag is stored as `BlacklistAuction.startFullyPriced`, and the whole rule is: live `fullyPriced` ⇒ charge the discounted LIVE face of the lot delivered; live degraded + snapshot trusted ⇒ charge off the snapshot; live degraded + snapshot degraded ⇒ REVERT `BlacklistLotUnpriceable`; always ⇒ revert `BlacklistPriceAboveMax` above the buyer's `maxPrice`. The start is still allowed while degraded (it is the only door into the write-off), and `blacklistAuctionPrice` propagates the unpriceable revert rather than returning a sentinel, because `0` already means the genuinely worthless lot. "Worth zero" and "cannot price" therefore stay distinguishable: the former is priceable, returns face 0 and is refused `NothingToAuction` into the zero-face escape; the latter never reaches that check. EXPLICIT CONSENT (2026-09-19): `settleBlacklistAuction(uint256 positionId, uint256 maxPrice)` reverts `BlacklistPriceAboveMax` before any state is cleared or any CDT moves; a second parameter rather than an overload, so the consent-free selector cannot survive as a silent fallback. Two further 2026-09-19 fixes travel with it: `_removeFrozenCustodiedCollateral` CLEARS `observedFrozen` as each entry is removed (a sticky flag on a sold-away denom made the position's next re-deposit of it instantly auctionable with no live evidence), and `extractFrozenCollateral` STEP 1 writes each evacuated entry's `asset_amount` down to the balance the CDP actually received, with the matching `collateralRateAssurance` / supply-cap decrements (otherwise a fee-on-transfer shortfall on a SURVIVING healthy entry became a claim on the shared pool). Residuals: (i) CLOSED 2026-09-19 — this used to read "an entry that FREEZES between start and settlement still travels with the container for free" (equivalently, a lot that GROWS is charged the smaller start face). The `min` cap that caused it is gone, so a grown lot is charged at its larger live face; the cap's only justification was the missing `maxPrice`, and the buyer now states that ceiling themselves. Do not re-add it; (ii) evacuation uses `pushOut` (loud) not `seize`, so an unknown-ABI-frozen entry with no `observedFrozen` flag reverts settlement — deliberate, since the alternative silently hands the winner an unpriced entry; nobody is stranded (the bidder's CDT is pulled in the same transaction) and the cure is a permissionless `probeFrozen`. Detectors: `test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition` and `test_AfterSale_RedepositIsNotAuctionableWithoutFreshEvidence` (`test/UsdcBlacklistAuction.t.sol`); `test_SCAL6_settlementReprice_unfrozenEntryIsNotPaidFor`, `test_SCAL6_settlementReprice_fullyUnfrozenLotCannotBeTakenForFree`, `test_SCAL6_degradedOracle_unpriceableEntryDoesNotDiscountTheCharge`, `test_SCAL6_settleAboveMaxPriceReverts`, `test_SCAL6_settleAtMaxPriceSucceeds`, `test_SCAL6_lotThatGrowsAfterTheStartIsChargedFor`, `test_SCAL6_degradedStart_isNotPermanentlyCheapOncePricingRecovers` and `test_SCAL6_neitherLiveNorSnapshotTrusted_settlementRevertsAndIsNotAZeroFace` (`test/regression/N12BlacklistAuctionSolvent.t.sol`). Closes the SCA-L6 amplifier — option (2), CHOSEN and implemented, in `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`. Canonical spec: `specs/FROZEN_COLLATERAL.md` §"Blacklist auction (Auction.sol)". |
| CU.port.deposits_only_approve_the_cdp | — (no Rust/Quint custody analogue; PORT-ONLY N4, owner ruling 2026-09-19) | contracts/Cdp.sol `deposit` STEP 2 (`:1442`) | — | Every deposit — pooled or custodied, first or fiftieth — pulls from the depositor to the CDP under the ordinary `approve(cdp)` flow; an already-isolated position then has the funds moved into its clone INTERNALLY with the same raw-transfer + `syncIn` pattern `_reconcileCustody`'s PROMOTE branch uses. Replaces `IPositionCustody(clone).pullIn(token, msg.sender, amount)`, whose `safeTransferFrom(from, THE CLONE)` demanded an allowance against a per-position address that does not exist until the position does — the integration break that caused custody registration to be deferred (commit `74b0c183`) and that, under default-on custody, would have hit every depositor on every top-up. `PositionCustody.pullIn` still exists but the CDP no longer calls it. Fee-on-transfer: `credited` is still the balance DELTA the CDP received (audit fix F4), never the nominal amount, and `syncIn` credits the clone's own landed delta; a token skimming a SECOND time on the internal hop leaves the clone fractionally short — the pre-existing FEE-ON-TRANSFER CAVEAT on `_reconcileCustody`, inherited, not newly introduced. Detector: `test_Deposit_SecondDepositNeedsOnlyACdpApproval` (`test/UsdcBlacklistAuction.t.sol`). Canonical spec: `specs/FROZEN_COLLATERAL.md` §"Hybrid deposit/withdraw/close routing"; `specs/verbose/01-credit-core.md` §2.A.1. |
| CU.port.no_pooled_holder_fallback | — (no Rust/Quint custody analogue; PORT-ONLY N4, owner ruling 2026-09-19) | contracts/Cdp.sol `_isFrozenFor` (`:3619`), `probeFrozen` (`:3726`, `NoProbeHolder` declared `:745`, reverted `:3768`), `setUsdcCustodyImpl` (`:1113`) | — | REVERTS two 2026-09-18 widenings. `_isFrozenFor` derives the holder as `isCustodiedDenom(denom) ? custodyOf[positionId] : address(this)` and NOTHING ELSE — the `if (holder == address(0)) holder = address(this)` fallback is gone — and `probeFrozen` again reverts `NoProbeHolder(positionId, denom)` for a custodied denom whose position owns no clone. Reason: a pooled verdict is a SHARED verdict, so ONE issuer action against the CDP's own address would flip EVERY sub-floor position to frozen, and therefore auctionable at up to 99% off, in a single transaction. The gap closed does not matter because `CUSTODY_VALUE_FLOOR` ($5, `5e18`) sits deliberately BELOW `DEBT_MINIMUM` (library default `100e18`; SHIPPED deploy wires `debtMinimum = 20e18`, `script/DeployFullSystem.s.sol:192,394`) (`contracts/lib/DeploymentDefaults.sol:51,81`, dev note `:77-80`), so any position carrying debt is always isolated in its own clone; only never-borrowed dust is ever pooled, and dust with no debt is not liquidatable, so a freeze verdict on it enables nothing. Were the case ever reachable it belongs in ordinary individual liquidation, never a pooled verdict. CONSEQUENCE: a pooled position can read frozen only through `observedFrozen` planted by a real engine-gated seizure failure — per-position evidence rather than a shared verdict. Also here: `setUsdcCustodyImpl` now reverts `ZeroAddress` on `address(0)`, because unsetting was the only way to reach `_custodyMintable() == false` on a correctly-deployed system and so let a live misconfiguration hide behind `_reconcileCustody`'s promote-branch early return; with zero rejected that state is unreachable after a correct deploy. Detectors: `test_Custody_SubFloorStaysPooled_BlacklistNoOp` (`test/CustodyFloorRecycling.t.sol`), `test_PoolBlacklist_DoesNotFreezeASubFloorPosition` (`test/UsdcBlacklistAuction.t.sol`). Canonical spec: `specs/FROZEN_COLLATERAL.md` §"Detection — two sources, one verdict" + §"Three companion changes"; `specs/verbose/01-credit-core.md` §2.A.13. |

## Curator points follow-up (PORT-ONLY, owner ruling 2026-09-08)

| Invariant ID | Quint location | Solidity source | Last synced commit | Notes |
|---|---|---|---|---|
| CV.port.points_followup | owner decision 2026-09-08; NON-BLOCKING | contracts/vaults/CuratorVault.sol; contracts/vaults/AlignedVaultBase.sol | `<pending-init-sync>` | Preserve one current CuratorVault external-venue pool. Its points/affiliate/sacrifice/skin/vesting/fee-buffer/loss integration is future work, fully enumerated on the canonical agent board; no duplicate VenueVault template is introduced. |
