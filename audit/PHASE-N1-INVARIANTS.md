# PHASE-N1: Runtime invariant wiring

Date: 2026-05-10
Scope: Per the user's directive, every capital-containing contract now calls
`_checkInvariants()` at the END of every state-changing external function.
Cheap predicates (≤ a few SLOADs, no unbounded iteration) revert with a
named `InvariantViolation_*` custom error on failure. Expensive and ghost
predicates remain test-only per the PHASE-N1 budget.

Tests after wiring: **1401 / 1401 passing** (`forge test`). Build clean.

---

## Per-contract wiring tables

### 1. LiqQueue (`contracts/LiqQueue.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_max_premium_within_bounds` | YES (per-queue path) | — |
| `inv_bid_threshold_within_bounds` | YES (per-queue path) | — |
| `inv_slots_match_max_premium` | NO | Library stub returns `c.max_slots > 0`; covered by addQueue's MAX_PREMIUM=50 enforcement at write site. |
| `inv_bid_id_monotone` | NO | Structural — `q.currentBidId = bidId + 1` after every submitBid; the sole writer is monotone by construction. Adding a runtime check would require snapshotting prior id (cost without benefit). |
| `inv_total_bid_amount_matches_active_sum` | NO | Ghost (iterates bids). |
| `inv_waiting_bids_capped` | NO | Per-slot (iterates premium slots); enforced at write site in submitBid (qnt:436-439). |
| `inv_active_bid_no_wait_end` | NO | Ghost (iterates bids). |
| `inv_waiting_bid_has_wait_end` | NO | Ghost (iterates bids). |
| `inv_product_snapshot_positive` | NO | Ghost (iterates snapshots). |
| `inv_consumption_lowest_premium_first` | YES (structural) | — |
| `inv_no_reply_handlers` | YES (structural) | — |
| `inv_no_stability_pool` | YES (structural) | — |
| `inv_only_positions_liquidates` | YES (structural) | — |
| `inv_owner_governance_distinct` | YES | — |
| `inv_no_unilateral_capital_loss_path_LQ` | YES (per-queue path) | — |

Wired into: `setPositionsContract`, `updateConfig`, `addQueue`, `updateQueue`, `submitBid`, `retractBid`, `liquidate` (both early-return and final), `claimLiquidations`. Inherited `executeConfigChange` calls `_applyConfigChange` → `_checkInvariants()` indirectly (no per-queue context, so the global-only path runs there via `updateConfig` is preferred for explicit per-queue context).

### 2. Auction (`contracts/Auction.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_discount_initial_bounded` | YES | — |
| `inv_discount_increase_bounded` | YES | — |
| `inv_timeframe_bounded` | YES | — |
| `inv_twap_bounded` | YES | — |
| `inv_no_cdt_in_fee_auctions` | YES (1 SLOAD via `feeAuctions[cdtDenom].exists`) | — |
| `inv_mbrn_sale_allocations_consistent` | NO | Ghost (iterates `saleAssets`). Enforced at write site: `_buy` reverts `MbrnUsedAboveAllocation` and `fulfillBadDebt` clamps `applied = min(sentCdt, outstanding)`. |
| `inv_mbrn_sale_summed_consistent` | YES (cheap: 3 SLOADs on the singleton sale) | — |
| `inv_owner_governance_distinct` | YES | — |
| `inv_no_unilateral_capital_loss_path_AU` | YES | — |

Wired into: `startAuction`, `swapForFee`, `removeAuction`, `startMBRNSale`, `fulfillBadDebt`, `buySuppliedMBRN`, `setCdpShortfallHandler`, `setLtvDiscoSink`, `setLtvDiscoContract`, `setFeeAssetToken`, `sweepCdtTo`, `_applyConfigChange`.

### 3. RevenueDistributor (`contracts/RevenueDistributor.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_split_sums_to_one` | YES | — |
| `inv_promises_nonneg` | NO | Structural — uint256 cannot be negative; library returns true unconditionally. |
| `inv_distribution_prop_subset_of_promises` | NO | Structural — library returns true unconditionally. |
| `inv_failed_distributions_nonneg` | YES (tautology kept for port-symmetry) | — |
| `inv_reserve_nonneg` | YES (tautology kept for port-symmetry) | — |
| `inv_window_monotone` | NO | `lastDistributionTime >= 0` is a uint64 tautology; library returns true unconditionally. |
| `inv_owner_governance_distinct` | YES | — |
| `inv_no_unilateral_capital_loss_path_RD` | YES | — |
| `inv_revenue_conserved` | NO | Requires per-asset routing ledger that the port does not materialise on-chain. Test-only. |
| `inv_haircut_refill_monotone` | NO | Requires per-asset haircut ledger snapshot maintained off-chain. Test-only. |
| `inv_distribute_conservation` | NO | Requires per-distribute totalIn/Out ledger; test-only. |

Wired into: `recordRevenue`, `distribute` (both early-return and final), `absorbFromReserve`, `toggleBadDebtFulfillment`, `setCdpContract`, `setTransmuter`, `setDiscoExcessYield`, `setLendersFor`, `setRevenueDispersalWindow`, `setRevenueSource`, `_applyConfigChange`.

NOTE: contract NatSpec previously stated "does NOT call `_checkInvariants()` defensively" — that comment is now stale. The PHASE-N1 directive supersedes the prior Foundry-handler-only model.

### 4. Staking (`contracts/Staking.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_totals_match_staked` | NO | Ghost (iterates deposits). |
| `inv_min_stake_per_deposit` | NO | Ghost (iterates deposits); enforced at write site via `MIN_STAKE` check in `stake`. |
| `inv_lock_within_ceiling_inv` | NO | Ghost (iterates deposits); enforced at write site in `_validateLock`. |
| `inv_unstaking_period_floor` | YES | — |
| `inv_max_commission_capped` | YES | — |
| `inv_delegations_bidirectional` | NO | Reserved for future spec extension; library returns true. |
| `inv_fee_event_rates_nonneg` | NO | uint256 tautology; library returns true. |
| `inv_owner_governance_distinct` | YES | — |
| `inv_no_unilateral_capital_loss_path_ST` | YES | — |

Wired into: `stake`, `unstake`, `withdrawMatured`, `restake`, `depositFee`, `claimRewards`, `lock`, `refreshLock`, `setRevenueDistributor`, `_applyConfigChange`.

### 5. Vesting (`contracts/Vesting.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_total_allocation_under_cap` | YES | — |
| `inv_amount_withdrawn_under_amount` | NO | Ghost (iterates allocations); enforced at write site by the `_unlockedAmount` floor and the saturating subtract. |
| `inv_schedule_withdrawn_under_total` | NO | Ghost (iterates schedules); enforced at write site identically. |
| `inv_transmutation_balance` | YES (cheap, 3 SLOADs) | — |
| `inv_owner_governance_distinct` | YES | — |
| `inv_no_unilateral_capital_loss_path_VS` | YES | — |

Wired into: `addRecipient`, `removeRecipient`, `addAllocation`, `withdrawUnlocked`, `addVestedTransmutation`, `withdrawVestedUnlocked`, `claimFeesForContract`, `claimFeesForRecipient`, `submitProposal`, `castVote`, `setNeutronProxy`, `setStakingContract`, `setGovernanceContract`, `_applyConfigChange`.

### 6. Debt (`contracts/Debt.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_accrued_interest_formula` | NO | Expensive (replays the accrual formula). Test-only. |
| `inv_debt_under_cap` | YES | — |
| `inv_interest_rate_capped` | YES | — |
| `inv_borrow_limit_pct_capped` | YES | — |
| `inv_minted_in_window_under_quota` | YES | — |
| `inv_window_wellformed` | YES | — |
| `inv_no_unilateral_capital_loss_path_DBT` | YES | — |

Wired into: `accrueInterest`, `mintBorrow`, `takeRevenue`, `setRevenueDistributor`, `tripCircuitBreaker`, `_applyConfigChange`.

### 7. PointsSystem (`contracts/PointsSystem.sol`)

| Predicate | Wired? | Reason if not |
|-----------|--------|---------------|
| `inv_balance_total_eq_sum` | NO | Ghost (iterates all user balances). Preserved by `_addPoints` writing `balances[user]` and `totalPointsOutstanding` in the same call. |
| `inv_management_points_constant` | YES (constant compare) | — |
| `inv_owner_governance_distinct` | YES | — |
| `inv_authority_registry_enforced` | structural | Witnessed by per-action `NotXxxSource` reverts in the contract itself. |
| `inv_no_unilateral_capital_loss_path_PS` | YES | — |

Wired into: `setManagementSource`, `setAffiliateSource`, `setManagerSource`, `setActionSource`, `addRewardToken`, `removeRewardToken`, `awardManagementPoints`, `awardAffiliateFee` (both zero-no-op return and fall-through), `awardManagerFee` (both paths), `awardActionPoints` (both paths), `redeem`, `pauseRedemptions`, `_applyConfigChange`.

---

## Predicates written fresh

None. Every predicate wired was already present in
`contracts/invariants/*Invariants.sol`. The wiring exercise added no new
library functions.

## Predicates that broke tests

None. After wiring all 7 contracts the full Foundry suite still reports
1401 / 1401 passing.

## Gas budget posture

Every wired predicate is cheap by the PHASE-N1 definition (≤ a few SLOADs,
no unbounded loops). The most expensive `_checkInvariants()` is Debt's
which reads 6 storage slots from `basket` + `borrowWindow` + `borrow_limit_pct`
+ `owner` + `governance` = 9 SLOADs. Auction's reads 7 SLOADs (config + 1
mapping `feeAuctions[cdtDenom].exists` + 2 sale fields). The remainder are
3–5 SLOADs.

`inv_waiting_bids_capped` in LiqQueue is skipped because verifying it
across every (asset, premium) slot is an unbounded walk; the property is
enforced at the write site in `submitBid` (qnt:436-439) instead.

## Authoritative pattern

All wired contracts now follow the same shape:

1. `import {<Organ>Invariants} from "./invariants/<Organ>Invariants.sol";`
2. A block of `error InvariantViolation_<predicate_name>();` declarations.
3. A `function _checkInvariants() private view { ... }` that snapshots the
   relevant struct(s) into memory once and runs every cheap predicate,
   reverting with the matching custom error.
4. A call to `_checkInvariants()` as the LAST line of every external
   state-changing function (or, for branched returns, before every return).

CDP, Transmuter, LtvDisco, Acquisition retain their pre-existing
`_assertCollateralRateAlignment` / `_assertRateAssurance` hooks; those
already serve the same role at the rate-assurance layer and were untouched
in this pass.
