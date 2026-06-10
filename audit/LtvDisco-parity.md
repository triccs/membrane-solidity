# LtvDisco — Rust ↔ Solidity Parity Audit

**Auditor**: parity audit (Rust truth ↔ Solidity port)
**Targets**:
- Rust truth: `/Users/EBmic/membrane-core/contracts/ltv_disco/src/` (3.6k LOC across `execute.rs`, `state.rs`, `reply.rs`, `contract.rs`)
- Solidity port: `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol` (1077 LOC)
- Quint spec: `/Users/EBmic/membrane-core/specs/quint/organs/ltv_disco.qnt`
- Canonical spec deltas: `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md`
- Prior security findings: `/Users/EBmic/membrane-solidity/audit/LtvDisco-findings.md`

**Date**: 2026-05-10
**Methodology**: walk each Rust action handler, identify Solidity counterpart, compare guards/state mutations/transfer wiring/reply chains. Bidirectional state (`MANAGED_DEPOSITS` ↔ `manager`) checked in every mutator. NEW port-specific behavior (`depositLossIndex`, `assetAuction[*].active`, `reservedCdt`, cascade re-entry) judged against `BAD_DEBT_WATERFALL.md` for self-consistency. INTENTIONAL divergences (depositor-funded auction, MANAGER_PERFORMANCE skip, lower-LTV-intent-only) flagged but not classed as bugs.

## Summary

| Severity | Count | Notes |
|---|---:|---|
| Critical (unintentional) | 2 | Both cross-organ wiring gaps; both also flagged in `LtvDisco-findings.md`. |
| Major (unintentional)   | 4 | Missing handlers / behavior the Rust contract had, port silently dropped. |
| Minor (unintentional)   | 6 | Missing guards, dropped index updates, partial-unstake math, dust-LTV report. |
| Intentional divergence  | 5 | depositor-funded auction (per BAD_DEBT_WATERFALL §2), MANAGER_PERFORMANCE skip (OQ#2), lower-LTV intent-only, manager-fee asymmetry, key-derivation. |

**Total unintentional divergences: 12.**

Headline: the port implements the new bad-debt cascade and per-asset freeze cleanly, but is **missing seven Rust handlers** entirely (`AddDepositTokenRevenue`, `UpdateDeposit`, `SetAffiliate`, `CleanManagerFee`, `PruneExpiredUnstakes`, `PruneExpiredLTVIntents`, `CreateQueue` / `UpdateQueue`) and one major-impact guard (`HasAnyVotes` block on unstake; `LastLiquidationTimestamp` lockout on complete-unstake). The two CRITICAL findings (LTVP-C-01, LTVP-C-02) are the same as `LtvDisco-findings.md` LTV-C-01/02 — restated here for completeness because they are also semantic divergences from the spec, not just security bugs.

---

## Action-by-action coverage table

For each Rust action handler the table lists the Solidity counterpart and a divergence summary.

| Rust action (execute.rs / reply.rs) | Solidity counterpart | Divergence summary |
|---|---|---|
| `create_queue` (execute.rs:229-305) | **MISSING** | No `createQueue` / `addAsset` in port. Asset is implicit per-key; no LTV slot configuration. Port `slot` is a `uint256` parameter not validated against any per-asset range. → Major / Intentional under "off-chain slot data" plan (port plan note: "slot data lives off-chain") but at minimum the per-asset onboarding path is gone. |
| `update_queue` (execute.rs:310-379) | **MISSING** | Same as above. Min/max LTV are not tracked per asset. → Major / dependent on the slot-storage off-chain decision. |
| `submit_deposit` (execute.rs:384-596) | `submitDeposit` (Sol:417-471) | **Major:** several semantics dropped: (a) no validate-slot-exists / is-active-slot check; (b) no auto-claim-before-topup (port treats each call as a new deposit by `++nextDepositId`); (c) port does NOT support "top-up existing deposit" — `deposit_id` parameter is removed; (d) Rust mints VTs via `calculate_vault_tokens(amount, total_deposit_tokens, total_vault_tokens)` (rate-aware), port uses `vaultTokens = amount` 1:1, which **embeds the LTVP-C-02 critical bug** (new entrants eat historical haircut); (e) no daily-TVL / daily-deposit tracker; (f) no `USER_TOTAL_DEPOSITS` update; (g) no `affiliateFee` add-affiliate-from-deposit handling — `affiliateAddress` parameter is absent on the port signature. |
| `request_unstake` (execute.rs:601-722) | `requestUnstake` (Sol:494-520) | **Major (LTVP-M-01):** Rust BLOCKS unstake when `emissions_voting_contract` reports `has_votes == true` (Rust:637-647). Port does NOT consult any emissions-voting oracle. Direct semantic loss; users can unstake while holding active emissions votes. **Minor (LTVP-Mn-01):** Rust auto-claims revenue and sends CDT before recording the request; port records the request and skips auto-claim. **Minor (LTVP-Mn-02):** Rust uses `pending_bad_debt[asset]` as the freeze flag; port uses `assetAuction[asset].active` (intentional — see Intentional 4). |
| `complete_unstake` (execute.rs:725-924) | `completeUnstake` (Sol:523-557) | **Major (LTVP-M-02):** Rust BLOCKS completion when the last liquidation event for the asset (queried from `liquidation_engine_contract`) was within `unstaking_period` (Rust:751-762). Port does NOT consult any liquidation-engine oracle. Direct semantic loss; users can complete-unstake immediately after a liquidation. **Minor (LTVP-Mn-03):** Rust validates the partial-withdrawal remainder against `config.minimum_deposit` (Rust:835-839); port allows arbitrarily small post-withdrawal vault balances. **Minor:** Rust does the auto-claim + CDT send before the unstake; port skips. |
| `cancel_unstake` (execute.rs:927-966) | `cancelUnstake` (Sol:560-567) | OK, with the noted **Inf:** port allows cancel after `expireTime` (matches `LtvDisco-findings.md` LTV-Inf-02). Rust does not reject either, so this is parity. |
| `move_deposit` (execute.rs:971-1156) | `moveDeposit` (Sol:604-613) | **Intentional divergence 3:** port collapses move to an event-only stub for higher-LTV and routes lower-LTV through the intent flow. Rust performs the actual VT rebalancing (calculate base, compute new vault tokens at destination rate, rate-assurance both slots, manager / `MANAGED_DEPOSITS` rekeying). The port abdicates all per-slot accounting because slot data lives off-chain. **Minor (LTVP-Mn-04):** port's `moveDeposit` does NOT update `_userDepositKeys` / `_managedDepositKeys` mirror indices nor reset `lastClaimedAt`. If slot-tracking is ever re-on-chain'd, those indices will be stale. |
| `update_deposit` (execute.rs:1161-1244) | **MISSING** | Port has no `updateDeposit`. The Rust contract allowed (re)setting `manager`, `revenue_destination`, and `deposit_owner` post-deposit (with auto-claim on manager change to settle prior fees). Port: once a deposit is submitted, those fields are immutable. → Major (LTVP-M-03). |
| `add_bad_debt` (execute.rs:1931-1982) | `addBadDebt` (Sol:770-774) → `_queueAuctionInternal` (Sol:782-804) | **Intentional divergence 1 (depositor-funded auction):** Rust freezes via `PENDING_BAD_DEBT[asset]` only and queues `StartMBRNSale(max_cdt=amount, mbrn_allocation=total_mbrn)`. Port snapshots `mbrnUnderAssetSnapshot`, reserves `reservedCdt = min(residual, snapshot)` at 1:1 parity, sets `assetAuction[asset].active=true`, and emits `AuctionQueued`. This is the canonical port-only model per BAD_DEBT_WATERFALL §2.1. NOT A BUG. |
| `send_mbrn_for_sale` (execute.rs:1445-1580) | `sendMBRNForSale` (Sol:808-846) | **Intentional divergence 1+:** Rust slashes per-slot (riskiest-first walk) and emits `Msg_BankSend` of MBRN to the buyer. Port slashes via `depositLossIndex[asset]` pro-rata (NEW model) AND enforces the dual hard-cap `mbrnUsed ≤ mbrnAllocated ≤ mbrnUnderAssetSnapshot`. NOT A BUG. **Minor (LTVP-Mn-05 — dropped):** Rust attributes per-manager `manager_bad_debt` via `update_manager_performance`; port drops this entirely (intentional under OQ#2, see Intentional 2). The port also drops the per-slot riskiest-first walk; this is by design (slot data off-chain). |
| `clear_bad_debt_freeze` (execute.rs:1411-1439) | `clearBadDebtFreeze` (Sol:851-870) | **Critical (LTVP-C-01) — RESTATED:** Rust's freeze is `PENDING_BAD_DEBT[asset]`, lifted by saturating-subtraction on every termination path the auction takes (covered, MBRN-exhausted, admin remove). Port's freeze is `assetAuction[asset].active`, lifted ONLY on `cdtCovered` (Auction.sol:478-484). On `mbrnExhausted && !cdtCovered`, `_terminateAsset` runs but `clearBadDebtFreeze` is NOT called → freeze persists permanently. ALSO on `Auction.removeAuction`, `_clearMBRNSale` wipes Auction-side state but does not notify Disco → freeze persists. Direct semantic divergence from the new model (BAD_DEBT_WATERFALL §2.3: "lift the per-asset freeze and call CDP.handleAuctionShortfall on EITHER termination path"). |
| `add_revenue` (execute.rs:1249-1340) | `addRevenue` (Sol:721-728) | **Major (LTVP-M-04):** Rust computes per-slot `weight = 1/sqrt(deposits_above + avg_slot_size)`, distributes `slot_revenue = revenue × weight`, appends a `RevenueEvent { amount_per_vt, timestamp, amount_to_be_claimed }` per slot, and updates `REVENUE_TRACKING` cumulative ledgers per slot. Port collapses to a single `revenuePoolOf[asset] += amount` accumulator with no per-slot weighting and no per-event ledger. Subsequent `claimRevenueForUser` pays `share = pool × userVt / totalVt`, which means revenue is paid PRO-RATA to vault tokens REGARDLESS of slot LTV. The intentional "off-chain slot data" decision pushes weight computation off-chain, but the on-chain semantics no longer match the spec's risk-weighted revenue distribution. Caller must rely on `RevenueDistributor` doing the weighting pre-call. |
| `add_deposit_token_revenue` (execute.rs:1343-1407) | **MISSING** | Port has no `addDepositTokenRevenue`. Rust allowed the Auction contract to push deposit-token revenue (MBRN) and proportionally bump each active slot's `total_deposit_tokens` (effectively a positive rate event). Port has no equivalent path — if the Auction needs to yield-route MBRN back into Disco, there is no entry point. → Major (LTVP-M-05). |
| `claim_revenue_for_user` (execute.rs:1670-1925) | `claimRevenueForUser` (Sol:733-752) | **Major (LTVP-M-06):** several behaviors dropped: (a) manager fee deduction is GONE (`managerFee[manager]` mapping exists but is never consulted in claim flow); (b) affiliate fee distribution is GONE (`AFFILIATES` storage does not exist on the port); (c) compound-swap (the Quint COMPOUND_SWAP_REPLY_ID = 3 path that was supposed to collapse to a synchronous call per port plan decision #2) is GONE; (d) per-event ledger walk + `amount_to_be_claimed` decrement is GONE — port uses a single-shot `revenueClaimedOf[user][asset] = share` watermark. **Minor (LTVP-Mn-06):** off-chain consumers cannot reconstruct claim history without the per-event ledger; `revenueClaimedOf` is overwritten on every call. |
| `update_config` (execute.rs:1987-2079) | `_applyConfigChange` (Sol:1056-1076) | **Minor (LTVP-Mn-07):** port supports only 4 of 9 config fields (already flagged as `LTV-Mn-02`). Rust supported full config replacement. |
| `execute_rate_assurance` (execute.rs:2102-2136) | `_assertVTRateNonDecreasing` (Sol:1029-1049) | OK, with **Minor (LTVP-Mn-08):** Rust's check is per-(asset, slot); port aggregates per-asset (`assetTotalMbrn`, `assetTotalVT`). Loss of granularity at the slot level. Also the port exempts during `assetAuction[asset].active=true` and re-baselines `lastVTRate[asset] = rate` to the post-slash low watermark, which is intentional (matches `LtvDisco-findings.md` LTV-M-04) but worth noting as a divergence. |
| `set_manager_fee` (execute.rs:2141-2176) | `requestManagerFeeChange` (Sol:673-694) | **Intentional divergence 4:** Rust applies new fee instantly (after `MAX_MANAGEMENT_FEE` cap check) with no timelock asymmetry. Port enforces "decrease instant, increase timelocked" (matches Transmuter's pattern from port plan). This is a deliberate spec upgrade per the port plan. NOT A BUG. **Minor (LTVP-Mn-09):** Rust requires `managed_deposits[manager].non_empty()` before allowing the fee to be set (only managers with active deposits can set fees); port has no such check. |
| `clean_manager_fee` (execute.rs:2179-2203) | **MISSING** | Port has no `cleanManagerFee`. Rust let anyone remove a manager's `MANAGER_FEE` entry once the manager had zero managed deposits — useful for storage GC. Port: `managerFee[manager]` persists forever after the last deposit is closed. → Minor (LTVP-Mn-10). |
| `execute_set_affiliate` (execute.rs:2348-2392) | **MISSING** | Port has no `setAffiliate` and no `AFFILIATES` storage. Rust let users set up to 10 affiliates, time-decay their fee splits via `split_affiliate_fee`, and route revenue through `update_affiliates`. → Major (LTVP-M-07; this is a significant feature gap, not a security bug). |
| `PruneExpiredUnstakes` (qnt:498-531) | **MISSING** | Quint spec defines a permissionless GC for expired unstake requests (and stake-out windows). Port has no `pruneExpiredUnstakes`; expired requests stay in `unstakeRequests` forever (unrecoverable once the window closes). → Minor (LTVP-Mn-11). |
| `PruneExpiredLTVIntents` (qnt:1304-...) | **MISSING** | Same GC pattern for `lowerLTVIntents`. → Minor (LTVP-Mn-12). |
| `update_manager_performance` (state.rs:135-166) | **NOT PORTED — INTENTIONAL** | Per OQ#2 / port plan decision #5, `MANAGER_PERFORMANCE` is deliberately omitted; manager P&L surfaces as events (`ManagerEarnedFee`, `ManagerLossAbsorbed`). Verified absent — no `managerPerformance` storage. NOT A BUG. **Intentional divergence 2.** |
| `handle_compound_swap_reply` (reply.rs:14-114) | **COLLAPSED — INTENTIONAL** | Per port plan decision #2, the compound-swap reply chain is supposed to collapse to a synchronous call. Verified collapsed (no reply IDs on the port). However, the synchronous swap-and-redeposit is also NOT implemented (the `compoundClaims` field is stored but never read — also flagged as `LTV-Mn-03`). → Effectively absent feature, intentional-collapse but feature-gap. |
| `acquisition_unstake` (Rust: not in execute.rs; uses generic path) | `acquisitionUnstake` (Sol:570-595) | OK structurally. Port enforces `msg.sender == acquisitionContract` AND `d.depositor == msg.sender`, matching the Quint `depositor_ok` clause. The freeze check is `assetAuction[asset].active` (port-specific). |
| (Phase D NEW) `queueAuction` | `queueAuction` (Sol:777-804) | NEW port-only entry point. Matches BAD_DEBT_WATERFALL §2.1. Verified: CDP-only auth, snapshot, reservation, freeze-on, `IAuctionForLtvDisco.startMBRNSale` queued. NOT A BUG. **Intentional divergence 1.** |
| (Phase D NEW) `addExcessYield` | `addExcessYield` (Sol:756-762) | NEW port-only entry point. **Major (LTVP-M-08 — already flagged as LTV-M-01 in `LtvDisco-findings.md`):** unlike `addRevenue`, no `cdt.safeTransferFrom` — increments accumulator without pulling. Translation rule violation per port plan rule #1. |
| (Phase D NEW) `queryAverageLTV` | `queryAverageLTV` (Sol:879-891) | NEW port-only IDiscoOracle view. **Major (LTVP-M-09 — already flagged as LTV-M-03):** returns `MAX_LTV_HARD_CAP` (90%) for any non-zero deposit before any slash. No minimum-supply floor; 1-wei dust deposit pegs the asset to ceiling. Collateral.currentMaxLTV consumes this value directly. |

---

## Detailed unintentional divergences

### LTVP-C-01 — MBRN-exhaustion termination leaves Disco frozen forever (CRITICAL)

Restated from `LtvDisco-findings.md` LTV-C-01 because it is also a parity bug against `BAD_DEBT_WATERFALL.md` §2.3.

- **Rust (truth):** `pending_bad_debt[asset]` is the freeze key; `clear_bad_debt_freeze` (execute.rs:1411-1439) does saturating-subtraction. Auction can call repeatedly; final call zeros it. Termination path is implicit because the freeze auto-lifts as `cdt_amount` is debited.
- **Port (under audit):** `assetAuction[asset].active = true` is the freeze key. Lift happens ONLY in `LtvDisco.clearBadDebtFreeze` (Sol:851-870). Auction.sol calls `clearBadDebtFreeze` ONLY on `cdtCovered` (Auction.sol:482-484), NOT on `mbrnExhausted && !cdtCovered`. The shortfall handler is invoked but the freeze stays.
- **Spec (canonical):** BAD_DEBT_WATERFALL §2.3 lines 419: "On auction termination (`mbrn_used == mbrn_allocated` OR `cdt_fulfilled == cdt_bad_debt`), lift the per-asset freeze and call `Cdp.handleAuctionShortfall(asset, shortfall)`".
- **Impact:** Permanent DoS on all deposit/unstake operations for the asset after a fully-slashed auction. Asset is unrecoverable without governance intervention (which does not exist on the port).
- **Recommendation:** see `LtvDisco-findings.md` LTV-C-01.

### LTVP-C-02 — Fresh deposits to a previously-slashed asset eat the historical haircut (CRITICAL)

Restated from `LtvDisco-findings.md` LTV-C-02; this is also a parity bug because Rust's `calculate_vault_tokens(amount, total_deposit_tokens, total_vault_tokens)` correctly handles the rate-decay case via the standard share-mint formula.

- **Rust (truth):** `submit_deposit` (execute.rs:421-425) calls `calculate_vault_tokens(deposit_amount, slot.total_deposit_tokens, slot.total_vault_tokens)`. When the slot has already been slashed (lower `total_deposit_tokens`), the formula mints PROPORTIONALLY MORE VTs so the new depositor's effective balance is `amount` (1:1).
- **Port (under audit):** `submitDeposit` (Sol:441) hardcodes `vaultTokens = amount` and adds 1:1 to both `assetTotalMbrn` and `assetTotalVT`. `_effectiveBalance(asset, vt) = vt × (1 − loss_index)` then immediately reduces the depositor's effective balance by the historical haircut.
- **Spec:** BAD_DEBT_WATERFALL §2.2 line 171 says "per-user effective deposit balances are computed as `raw_balance × (1 − deposit_loss_index[asset])`" — this is correct for EXISTING depositors at slash time. The spec does NOT specify how NEW deposits enter post-slash; the implicit assumption (per "ERC4626-style share-mint" idiom in the recommendation) is that fresh entries mint shares scaled by `1 / (1 − loss_index)`.
- **Impact:** Direct loss of funds for any post-slash depositor. Asset becomes uninvestable after any haircut.
- **Recommendation:** see `LtvDisco-findings.md` LTV-C-02.

### LTVP-M-01 — `requestUnstake` skips `HasAnyVotes` block (MAJOR)

- **Rust (truth):** `request_unstake` (execute.rs:637-647) queries `EmissionsVotingQueryMsg::HasAnyVotes { user }` and rejects with "Cannot unstake while you have active emissions votes" if true.
- **Port (under audit):** `requestUnstake` (Sol:494-520) has no emissions-voting check. The `emissionsVotingContract` cross-organ wiring is not even declared.
- **Impact:** A user with active emissions votes can request-unstake, draining stake while their votes still apply on the emissions oracle. Inflated vote weight relative to actual stake.
- **Recommendation:** Add an `IEmissionsVoting` interface declaration and a settable `emissionsVotingContract` field. Inside `requestUnstake`, call `emissionsVotingContract.hasAnyVotes(msg.sender)` and revert if true. Best-effort no-op if the address is `address(0)` per port plan rule #3.

### LTVP-M-02 — `completeUnstake` skips liquidation lockout (MAJOR)

- **Rust (truth):** `complete_unstake` (execute.rs:751-762) queries `LiquidationEngine::GetLastLiquidationTimestampForAsset { asset }` and rejects with `UnstakeLiquidationLockout { lockout_until = last_liq_ts + config.unstaking_period }` if within the cooldown window.
- **Port (under audit):** `completeUnstake` (Sol:523-557) has no liquidation-engine check. The `liquidationEngineContract` cross-organ wiring is not declared.
- **Impact:** Users can complete-unstake immediately after a liquidation event for the asset, exiting before the liquidation's bad-debt cascade has had time to land on Disco. Direct bad-debt allocation evasion.
- **Recommendation:** Add an `ILiquidationEngine` interface with `getLastLiquidationTimestampForAsset`. Inside `completeUnstake`, gate on `block.timestamp >= lastLiqTs + config.unstakingPeriod`.

### LTVP-M-03 — `updateDeposit` not ported (MAJOR)

- **Rust (truth):** `update_deposit` (execute.rs:1161-1244) lets a user (or current manager, for the manager field only) change `manager`, `revenue_destination`, and `deposit_owner` on a live deposit. Manager change auto-claims revenue first and updates `MANAGED_DEPOSITS` on both old and new manager.
- **Port (under audit):** **no `updateDeposit`**. Fields are immutable once set on `submitDeposit`.
- **Impact:** Users cannot change revenue destination, transfer ownership, or fire / hire a manager post-deposit. The only escape is full unstake → re-deposit, which loses revenue history and resets vault-token age (relevant if any time-weighted yield is added).
- **Recommendation:** Port the Rust `update_deposit` handler. Preserve the bidirectional `_managedDepositKeys` swap on manager change and emit `ManagerAssigned` (already declared).

### LTVP-M-04 — `addRevenue` collapses per-slot weighted distribution to flat pool (MAJOR)

- **Rust (truth):** `add_revenue` (execute.rs:1249-1340) computes `weight = 1/sqrt(deposits_above + avg_slot_size)` per active slot, distributes proportionally, appends per-slot `REVENUE_EVENTS` and bumps cumulative `REVENUE_TRACKING`. Riskier slots get LESS revenue per VT (because `deposits_above` is smaller, so `weight` is HIGHER for safer slots).
- **Port (under audit):** `addRevenue` (Sol:721-728) just does `revenuePoolOf[asset] += amount`. No per-slot weighting, no per-event ledger.
- **Spec (Quint):** the action body is abstract in Quint (qnt:684-718) — the per-slot RevenueEvent append is in the Rust body, not the Quint spec. So this divergence is partially explainable as "Quint was abstract; port followed Quint, not Rust". But the off-chain slot data assumption means callers MUST do weighted distribution themselves before calling `addRevenue` per slot, which is incompatible with the port's single-pool model.
- **Impact:** Revenue distribution is no longer risk-weighted. Depositors in 90%-LTV slots receive the same revenue per VT as those in 50%-LTV slots, removing the spec-intended incentive structure.
- **Recommendation:** Either (a) reintroduce per-slot revenue accounting on-chain, or (b) document that the port intentionally flattens revenue and rely on `RevenueDistributor` to do per-slot routing via multiple `addRevenue(asset_slot_pseudo_key, ...)` calls. Option (b) requires extending the key from `bytes32 asset` to `(asset, slot)`, which is a breaking change.

### LTVP-M-05 — `addDepositTokenRevenue` not ported (MAJOR)

- **Rust (truth):** `add_deposit_token_revenue` (execute.rs:1343-1407) is auction-only and proportionally bumps each active slot's `total_deposit_tokens`. This is the auction's yield-routing path (positive rate event for depositors).
- **Port (under audit):** **no equivalent**. Auction has no on-chain way to route deposit-token (MBRN) yield back to Disco depositors.
- **Impact:** If the auction ever produces a net surplus of MBRN (e.g., over-allocated MBRNSale partially fills then terminates with `cdt_covered`), the surplus has no return path to depositors. It sits in the Auction contract or the protocol treasury.
- **Recommendation:** Add `addDepositTokenRevenue(bytes32 asset, uint256 amount) external` callable only by `auctionContract`. Pull MBRN via `mbrn.safeTransferFrom(auctionContract, address(this), amount)`, increment `assetTotalMbrn[asset] += amount`. The VT side stays unchanged, so the rate per VT goes UP (positive rate event).

### LTVP-M-06 — `claimRevenueForUser` drops manager fee, affiliate fee, and compound swap (MAJOR)

- **Rust (truth):** `claim_revenue_for_user` (execute.rs:1670-1925) does five things: (1) computes per-deposit `claim_revenue_for_deposit` walking `REVENUE_EVENTS`; (2) deducts manager fee per deposit and sends to manager (with `GivePointsForManagerFee` to PointsSystem); (3) handles compound-swap reply chain when `should_compound`; (4) splits affiliate fees via `split_affiliate_fee` and sends per-affiliate (with `GivePointsForAffiliateFee` to PointsSystem); (5) sends residual to user/recipient.
- **Port (under audit):** `claimRevenueForUser` (Sol:733-752) does ONE thing: `paid = mulRatio(pool, userVt, totalVt) - already`, transfer to user, update watermark.
- **Impact:** Managers earn nothing (despite `managerFee` mapping existing and being writable). Affiliates earn nothing. Compound option is a no-op. The PointsSystem integration is dead.
- **Recommendation:** Port the full Rust handler. Specifically: read `managerFee[d.manager]`, deduct, route via `cdt.safeTransfer` to manager, emit `ManagerEarnedFee`. Compute affiliate fees from `affiliates[user]` storage (which doesn't exist on the port — see LTVP-M-07). Compound-swap should call the synchronous swap path (port plan decision #2) on chain proxy. Each manager/affiliate send should call `PointsSystem.givePointsFor*` via a try/catch as Rust does (`reply_on_error`).

### LTVP-M-07 — Affiliate flow not ported (MAJOR)

- **Rust (truth):** `execute_set_affiliate` (execute.rs:2348-2392), `add_affiliate_from_deposit` (execute.rs:2314-2345), `split_affiliate_fee` (execute.rs:2395-2437), `update_affiliates` (execute.rs:2440-2467), plus `AFFILIATES: Map<String, Vec<AffiliateData>>` storage (state.rs:67) and `AFFILIATE_LIMIT = 10`.
- **Port (under audit):** **no `setAffiliate`, no `AFFILIATES` storage**. `submitDeposit` does NOT have an `affiliateAddress` parameter (Rust does at execute.rs:393).
- **Impact:** Entire affiliate feature is gone. Revenue-share program cannot operate.
- **Recommendation:** Port if affiliate program is in scope for the EVM port. Otherwise document removal in port plan.

### LTVP-M-08 — `addExcessYield` accumulator without pulling CDT (MAJOR — restated from LTV-M-01)

See `LtvDisco-findings.md` LTV-M-01. Translation rule #1 violation (Quint `Msg_BankSend` → inline ERC20 call). Counter-flag: `addRevenue` is correct; `addExcessYield` is missing the pull. The asymmetry is exactly what port-plan rule #1 was designed to catch.

### LTVP-M-09 — `queryAverageLTV` reports `MAX_LTV_HARD_CAP` on dust deposits (MAJOR — restated from LTV-M-03)

See `LtvDisco-findings.md` LTV-M-03. The Rust contract had `query_average_ltvs` returning a real average over per-deposit data; the port collapses to a `assetTotalMbrn / assetTotalVT` ratio that floors to 1:1 on the fresh-deposit path.

### Minor unintentional divergences

| ID | Divergence | Impact |
|---|---|---|
| LTVP-Mn-01 | `requestUnstake` skips auto-claim-and-pay | Users lose pending revenue if they unstake without claiming first. |
| LTVP-Mn-02 | Freeze flag changed from `PENDING_BAD_DEBT` to `assetAuction.active` | Intentional under the new model. Listed for completeness. |
| LTVP-Mn-03 | `completeUnstake` skips minimum-deposit check on remainder | Allows tiny residual deposits below `minimumDeposit`. |
| LTVP-Mn-04 | `moveDeposit` skips index updates and `lastClaimedAt` reset | Stale indices if slot data goes back on-chain. |
| LTVP-Mn-05 | `sendMBRNForSale` drops per-manager bad-debt attribution | Intentional under OQ#2 (events-only P&L). Listed for completeness. |
| LTVP-Mn-06 | `claimRevenueForUser` uses watermark; Rust uses event ledger | Off-chain claim-history reconstruction broken. |
| LTVP-Mn-07 | `_applyConfigChange` supports 4 of 9 fields | Already flagged as LTV-Mn-02. |
| LTVP-Mn-08 | Rate assurance is per-asset; Rust is per-(asset, slot) | Loss of slot-level granularity. |
| LTVP-Mn-09 | `set_manager_fee` precondition (must have active deposits) dropped | Anyone can set `managerFee[self]`; harmless because it's only consulted when there ARE deposits. |
| LTVP-Mn-10 | `clean_manager_fee` not ported | Storage cannot be GC'd. |
| LTVP-Mn-11 | `PruneExpiredUnstakes` not ported | `unstakeRequests` entries leak forever. |
| LTVP-Mn-12 | `PruneExpiredLTVIntents` not ported | `lowerLTVIntents` entries leak forever. |

---

## Intentional divergences (NOT bugs — documented for review)

1. **Depositor-funded MBRN auction with per-asset freeze, `depositLossIndex`, and cascade re-entry.** Specified in `BAD_DEBT_WATERFALL.md` §2. Replaces Rust's "auction sells Disco's separate untracked MBRN treasury, deposits untouched" model. Touchpoints: `queueAuction`, `sendMBRNForSale`, `clearBadDebtFreeze`, `_effectiveBalance`, `_assertVTRateNonDecreasing` exemption during active auction.

2. **`MANAGER_PERFORMANCE` not ported (per OQ#2 / port plan decision #5).** Manager P&L is events-only (`ManagerEarnedFee`, `ManagerLossAbsorbed`). Verified: no `managerPerformance` storage; `_sendMBRNForSale` does not attribute per-manager.

3. **Lower-LTV moves are intent-only.** `moveDeposit(isLowerLTV=true)` reverts; users must `requestLowerLTVMove` → wait 14d+2d → `executeLowerLTVMove`. Higher-LTV moves are an event-only stub since slot data lives off-chain. Per port plan decision #4.

4. **Manager fee asymmetry: decrease-instant, increase-timelocked.** Rust applies the fee instantly with only a cap check; port enforces the asymmetric timelock to protect depositors (mirrors Transmuter's pattern). Documented in `LtvDisco-findings.md` positive observation #8.

5. **Key derivation via `keccak256(abi.encode(asset, slot, user, depositId))`.** Rust uses string concatenation (`"asset:slot:user:deposit_id"`). The hash key is the conventional EVM port pattern (per port plan note for LTV Disco). The mirror map `assetOfDeposit[key]` reconstructs the asset from the key.

---

## Cross-cutting observations

- **Bidirectional state pair `MANAGED_DEPOSITS` ↔ `manager`**: verified in port via `_attachManager` / `_detachManager` (Sol:973-997) and `_removeDeposit` (Sol:999-1021). Both directions written in every mutator. NO drift on the paths the port supports. However, because `updateDeposit` is missing, the manager-rekey path (Rust execute.rs:1208-1216) has no port equivalent — managers can never be changed.
- **Reply chain consolidation (port plan rule #4)**: COMPOUND_SWAP_REPLY_ID is supposed to collapse to a synchronous swap. Port skips the swap entirely (compound is unimplemented). Per port plan decision #2, that's the consolidation; per OQ-resolution, it's also a feature gap.
- **Translation rule #1 (`Msg_BankSend`/`Msg_Tokenfactory_*` → inline ERC20)**: `addRevenue` pulls; `addExcessYield` does NOT (LTVP-M-08). `sendMBRNForSale` correctly pushes MBRN to buyer. `completeUnstake` / `acquisitionUnstake` correctly push MBRN. `submitDeposit` correctly pulls. One asymmetry.
- **Translation rule #2 (`prices: List[…]` → inline oracle query)**: not applicable — Disco's actions don't accept caller-supplied prices.
- **Translation rule #3 (cross-organ reads)**: port wires `cdpContract`, `auctionContract`, `acquisitionContract`, `revenueDistributor` as settable fields (default zero). MISSING: `emissionsVotingContract`, `liquidationEngineContract`, `pointsSystemContract`, `chainProxyContract` (for compound swap). LTVP-M-01 and LTVP-M-02 are the direct safety consequences.
- **Withdrawal-freeze symmetry (port plan rule)**: matches `LtvDisco-findings.md` LTV-C-01 / LTV-M-02 cross-organ wiring gaps. Both terminations and admin paths leave Disco frozen.

## File pointers

- Rust `submit_deposit` (key VT-mint formula): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:421-425`
- Rust `add_revenue` (per-slot weighted distribution): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:1249-1340`
- Rust `claim_revenue_for_user` (manager fee + affiliate + compound): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:1670-1925`
- Rust `request_unstake` (HasAnyVotes block): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:637-647`
- Rust `complete_unstake` (liquidation lockout): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:751-762`
- Rust `update_deposit` (missing on port): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:1161-1244`
- Rust `clear_bad_debt_freeze` (sat-sub): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:1411-1439`
- Rust `send_mbrn_for_sale` (riskiest-first slot walk + manager attribution): `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:1445-1580`
- Port `_queueAuctionInternal`: `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol:782-804`
- Port `sendMBRNForSale` (loss-index slash + dual hard cap): `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol:808-846`
- Port `clearBadDebtFreeze` (lift-only-on-call): `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol:851-870`
- Port `_assertVTRateNonDecreasing` (auction exemption): `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol:1029-1049`
- Auction-side termination (LTVP-C-01 root cause): `/Users/EBmic/membrane-solidity/contracts/Auction.sol:477-484` + `:642-660`
- Canonical port-only model: `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md` §2.1–§2.3
- Prior security findings (overlapping issues): `/Users/EBmic/membrane-solidity/audit/LtvDisco-findings.md`

