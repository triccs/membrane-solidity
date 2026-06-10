# Phase M.2 — Rust ↔ Solidity Parity Recheck

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Scope:** Auction, LiquidationEngine, LiqQueue, RevenueDistributor, Staking, Oracle
**Methodology:** Walk each divergence from the prior per-contract parity
reports (`audit/*-parity.md`) and classify against the live Solidity ports
plus the Rust sources. CLOSED = no longer present in port; PARTIAL =
remediated but acknowledged TODO / narrow gap remains; OPEN = the original
gap is still observable in the port.

---

## 1. Auction (`Auction.sol`)

Per-divergence status. Prior report: `audit/Auction-parity.md` (14 items).

| # | Status | Notes |
|---|---|---|
| A-D-01 (swapForFee body / oracle / router) | **PARTIAL** | Port now pulls `paid` CDT and pushes `payout` of the registered fee asset (lines 327–380). The four-way oracle proceeds router (MBRN→Disco, CDT→RevDist, else→Staking/Governance) is NOT wired; CDT is parked in-contract until `sweepCdtTo`. Explicitly marked TODO(remediation) at lines 367–377. |
| A-D-02 (`_buy` per-asset distribution) | **PARTIAL** | Recursive carry is now an INTERNAL loop (line 581–597) walking allocations via `_firstActiveAsset` rather than an external self-call. The even-split policy (Rust spreads CDT EVENLY across ALL active assets) is NOT adopted — port still drains lowest-index first. |
| A-D-03 (MBRN-exhaustion freeze-lift) | **CLOSED** | `_buy` now clears the freeze on BOTH `mbrnExhausted` and `cdtCovered` edges (line 688–696). AUC-C-02 is fixed. |
| A-D-04 (`_clearMBRNSale` freeze-lift per asset) | **CLOSED** | `_clearMBRNSale` iterates `saleAssets` and calls `clearBadDebtFreeze` for every active allocation BEFORE deletion, with try/catch defense (lines 906–936). |
| A-D-05 (`startAuction` pull) | **CLOSED** | `startAuction` pulls via `safeTransferFrom` when `feeAssetToken[denom]` is mapped (lines 285–288). Legacy back-compat mode preserved for tests when unmapped. |
| A-D-06 (DebtAuction removal) | **CLOSED** | Confirmed dropped. ✓ |
| A-D-07 (`per_asset_distribution` accumulation) | **OPEN** | `FeeAuction` struct still has no `perAssetDistribution` field; `startAuction(bytes32 denom, uint256 amount)` two-arg signature unchanged. Required for the future proceeds router. |
| A-D-08 (`startMBRNSale` accumulation) | **CLOSED** | Existing allocations now accumulate `mbrnAllocated` and `cdtBadDebt` (lines 438–452) instead of reverting. Matches Rust. |
| A-D-09 (`fulfillBadDebt` debt forwarding) | **OPEN** | Applied CDT still pulled into Auction and never forwarded to debt/CDP for burn (lines 502–505); explicit TODO comment at 467–469. Bad-debt conservation invariant remains broken. |
| A-D-10 (overpay refund UX) | **CLOSED** | Net-of-pull design preserved; documented. ✓ |
| A-D-11 (delay window for `mbrn_denom`) | **OPEN** | `_getDiscountRatio` does NOT zero the delay when desired_asset == mbrn_denom (lines 838–852). Dormant until A-D-01 is fully wired. |
| A-D-12 (discount-cap representation) | **CLOSED** | Mathematically equivalent. ✓ |
| A-D-13 (`SelfCallRequired` recursive auth) | **CLOSED** | Guard preserved; now functionally dead since recursion is an internal loop. ✓ |
| A-D-14 (even-split, covered by A-D-02) | **PARTIAL** | Same as A-D-02. |

**AUC-C-01 swapForFee transfer wiring + AUC-M-03 startAuction safeTransfer (priority items): CLOSED for the safeTransferFrom side; the proceeds-routing portion of AUC-C-01 remains PARTIAL.**
**AUC-C-02 freeze symmetry to LtvDisco: CLOSED.**

Tally: CLOSED 8, PARTIAL 3, OPEN 3.

---

## 2. LiquidationEngine (`LiquidationEngine.sol`)

Prior report: `audit/LiquidationEngine-parity.md` (14 items).

| # | Status | Notes |
|---|---|---|
| LE-D-01 (step-9 fee transfer) | **CLOSED** | `_step9_feeTransfer` no longer `view`; invokes `ICollateralFeeExtractor.pullFee` per (denom,amount) tuple for both caller-fee and protocol-fee fan-out (lines 839–854). |
| LE-D-02 (LiqQueue maxAmount conversion) | **CLOSED** | `_step4_lqQueue` converts via `maxAmount = collAmount * cAssetPrices[i] / creditPrice` (lines 936–944). |
| LE-D-03 (step-4 collateral delivery to LiqQueue) | **CLOSED** | `_step3_lqQueueTransfer` now performs `pullFee(..., recipient=liqQueue)` for every non-zero collateral asset (lines 873–899). |
| LE-D-04 (step-1 mutating accrue) | **CLOSED** | `_step1_debtAccrue` is non-view and calls `accrueAndReadDebt` (lines 589–611). `positionDebt` retained as legacy view shim. |
| LE-D-05 (SavedByDelay branch) | **CLOSED** | Step 2 emits `SavedByDelay` stat, clears the timer, and short-circuits via `earlyExit` (lines 670–689). |
| LE-D-06 (dynamic caller fee rate) | **CLOSED** | `callerRate = currentLtv > avgMaxLtv ? currentLtv - avgMaxLtv : 0` (line 769). |
| LE-D-07 (Outcome_Immediate provenance) | **CLOSED** | Step 6 only stamps Immediate when prior outcome was `Pending` (line 1096). |
| LE-D-08 (fee unit mismatch) | **CLOSED** | `_feeAmountForAsset` converts to collateral units via per-asset price (lines 1218–1254). |
| LE-D-09 (fee-cap formula equivalence) | **CLOSED** | Equivalent. ✓ |
| LE-D-10 (creditPrice==0 short-circuit) | **CLOSED** | Now reverts `CreditPriceZero` when totalDebt>0 and creditPrice==0 (line 604). |
| LE-D-11 (sell-wall provenance) | **CLOSED** | `_step5_sellWall` expands `additional` across `cAssetRatios` with dust attached to first slot (lines 1006–1066). |
| LE-D-12 (step-8 bad-debt residual collateral threshold) | **OPEN** | All residual bad debt still routes to MBRN sale regardless of remaining collateral value; explicit TODO at lines 1150–1154 and 1169–1171. |
| LE-D-13 (CDP bad-debt sink wiring) | **CLOSED** | Intentional port choice. ✓ |
| LE-D-14 (timer_started_at on stat) | **CLOSED** | `LiquidationEvent` carries `timerStartedAt` (lines 235–242). |

**LE-D-01/03/04 (priority): all CLOSED.**

Tally: CLOSED 13, PARTIAL 0, OPEN 1.

---

## 3. LiqQueue (`LiqQueue.sol`)

Prior report: `audit/LiqQueue-parity.md` (15 items).

| # | Status | Notes |
|---|---|---|
| LQ-D-01 (`_drainSlot` claim recovery) | **CLOSED** | `_drainSlot` now PRE-ACCRUES each bid's share before bumping epoch and ZEROs principal (lines 864–914). Bids + `bidIndex` survive the drain; `claimLiquidations` post-drain pays out the captured pending collateral. NOTE: implementation is a "pre-accrue + zero" hybrid, not the Liquity two-portion lookup, but the bidder-loss bug is resolved. |
| LQ-D-02 (collateral pull on liquidate) | **CLOSED** | `liquidate` pulls `sentAmount` via `collateralToken[asset].pull` BEFORE state mutation (lines 572–576); refunds residue when supply was short (lines 649–654). |
| LQ-D-03 (`set_slot_total` activation) | **CLOSED** | `_processWaitingBids(asset, premium)` invoked at head of every per-slot liquidate walk (lines 582–584, 989–1038). |
| LQ-D-04 (retract minimum_bid residual) | **CLOSED** | `retractBid` reverts `InvalidWithdrawal(residue, minimumBid)` when residue > 0 but < minimumBid (lines 506–510). |
| LQ-D-05 (residue claim mechanic) | **OPEN** | `residueCollateral` / `residueBid` fields still declared but never read or written. Liquity dust-handling guarantee remains unimplemented. |
| LQ-D-06 (scale-bump elided) | **OPEN** | `_partialDraw` still clamps `newProduct == 0 → 1` without scale-bump (lines 953–955). Explicit TODO(remediation) at lines 923–929. Long-lived slots remain at precision-rot risk. |
| LQ-D-07 (active+waiting split on submit) | **OPEN** | `submitBid` is still all-or-nothing: `fitsActive` → active OR entire bid → waiting (lines 411–447). No split path. |
| LQ-D-08 (minimum_bid floor on submit) | **CLOSED** | `submitBid` reverts `BidTooSmall` when `bidAmount < config.minimumBid` (line 400). |
| LQ-D-09 (retract waiting/active divergence) | **CLOSED** | Minor UX-only difference, documented and functionally equivalent. ✓ |
| LQ-D-10 (`newProduct = 1` floor) | **PARTIAL** | The clamp survives; full fix is gated on LQ-D-06 scale-bump implementation. |
| LQ-D-11 (filled-flag vs break) | **CLOSED** | Equivalent. ✓ |
| LQ-D-12 (second-portion math) | **PARTIAL** | The drain-side pre-accrue closes the loss-of-funds aspect of LQ-D-12, but the formal Liquity two-portion claim path (first_portion + second_portion/1e9) is NOT wired. `_accrualDeltaWithEpoch` returns 0 on cross-epoch (lines 843–846) and relies on the eager pre-accrual being exhaustive. Marked TODO(remediation) at line 829–831. |
| LQ-D-13 (premium → 1% per slot) | **CLOSED** | `s.liqPremium = p * 1e16` (line 326). ✓ |
| LQ-D-14 (validate_position_owner) | **CLOSED** | Zero-check default-to-msg.sender. ✓ |
| LQ-D-15 (collateral ERC20 explicit) | **CLOSED** | `addQueue` accepts `IERC20 collateral`. ✓ |

**LQ-D-01/D-12 (priority `_drainSlot` rewrite): CLOSED in the loss-prevention sense; PARTIAL on full Liquity two-portion math fidelity.**
**LQ-D-02 collateral pull: CLOSED.**

Tally: CLOSED 10, PARTIAL 2, OPEN 3.

---

## 4. RevenueDistributor (`RevenueDistributor.sol`)

Prior report: `audit/RevenueDistributor-parity.md` (20 items).

| # | Status | Notes |
|---|---|---|
| RDP-1 (recordRevenue auth) | **CLOSED** | Gated on `cdpContract` + `revenueSources` allowlist; reverts `NotAuthorized` for anyone else (lines 329–352). |
| RDP-2 (split math semantics) | **CLOSED** | Sum-to-one invariant enforced at `_validateSplit`. Documented divergence retained. ✓ |
| RDP-3 (affiliate-promise flow) | **OPEN** | Intentional simplification; no `setPromises` / `failedDistributions` retry surface. Documented. |
| RDP-4 (refillSeniorClaim priority) | **CLOSED** | Verified at lines 449–478 with `forceApprove`/clear pattern. ✓ |
| RDP-5 (WithdrawReserve removed) | **CLOSED** | `absorbFromReserve` is sole exit; clamps to balance (R-5 defense). ✓ |
| RDP-6 (senior tranche credit) | **CLOSED** | `_creditTrancheRevenue(asset, seniorOut, junior=false)` invoked at lines 490–501 via `creditSeniorRevenue` hook. |
| RDP-7 (junior tranche credit) | **CLOSED** | `_creditTrancheRevenue(asset, juniorPortion, junior=true)` at lines 509–516. |
| RDP-8 (empty-lender routing) | **PARTIAL** | When `lendersFor == 0`, share routes to disco via `addExcessYield` (lines 537–547). When >0, CDT physically stays in this contract with no on-chain claim path — documented divergence retained. |
| RDP-9 (window enforcement) | **CLOSED** | `distribute` reverts `WindowNotElapsed` when `revenueDispersalWindowS > 0` and window not elapsed (lines 403–408). |
| RDP-10 (CEI on distribute) | **CLOSED** | `nonReentrant` + epoch zeroed and `lastDistributionTime` bumped BEFORE external calls (lines 436–438). |
| RDP-11 (bad-debt inhibit semantics) | **CLOSED** | Documented inhibit-only path; CDP cascade owns fulfillment via `absorbFromReserve` (lines 392–395). |
| RDP-12 (`keep_raw_cdt` flag) | **OPEN** | Intentional omission. |
| RDP-13 (`add_non_cdt_revenue` to auction) | **OPEN** | Intentional omission. |
| RDP-14 (failed-distributions retry) | **OPEN** | Intentional omission. |
| RDP-15 (`take_revenue_from_basket` pull) | **OPEN** | Intentional omission; relies on push via recordRevenue. |
| RDP-16 (cross-organ window propagation) | **OPEN** | `setRevenueDispersalWindow` is still local-only. |
| RDP-17 (PER_ASSET_REVENUE_ATTRIBUTION fan-out) | **OPEN** | Mapping is written by `recordRevenue` but never read in distribute logic — analytics-only. |
| RDP-18 (window unit days vs seconds) | **CLOSED** | Documented divergence acceptable. ✓ |
| RDP-19 (50% per-component cap) | **CLOSED** | Verified at `_validateSplit` (lines 737–748). ✓ |
| RDP-20 (rounding direction) | **CLOSED** | Verified at line 419. ✓ |

**R-1 recordRevenue access control: CLOSED. RDP-6/RDP-7 junior+senior credit wiring: CLOSED.**

Tally: CLOSED 13, PARTIAL 1, OPEN 6 (most OPEN items are intentional port simplifications).

---

## 5. Staking (`Staking.sol`)

Prior report: `audit/Staking-parity.md` (20 items).

| # | Status | Notes |
|---|---|---|
| ST-1 (new-staker overpay) | **CLOSED** | `stake` walks `seenDenoms` and snapshots `lastIdx[user][depositIndex][dn] = accFeePerUnit[dn]` (lines 239–243). `depositFee` registers new denoms via `denomSeen`/`seenDenoms` (lines 352–355). |
| ST-2 (per-MBRN rate equivalence) | **CLOSED** | Intentional & verified equivalent given ST-1 fix. ✓ |
| ST-3 (Bug02 regression) | **CLOSED** | `restake` only clears `unstakeStartTime`; totals decrement only at `withdrawMatured` (line 301). Regression test referenced at `test/regression/Bug02.t.sol`. ✓ |
| ST-4 (unstake marks ALL deposits) | **OPEN** | Loop at lines 263–271 still marks every non-perpetual deposit unconditionally. FIFO/partial-mark not adopted. |
| ST-5 (per-denom vs all-denoms claim) | **OPEN** | `claimRewards(denom, sendTo)` remains per-denom; no `claimAllRewards`. |
| ST-6 (delegations) | **OPEN** | Intentional omission. |
| ST-7 (MBRN emissions) | **OPEN** | Intentional omission. |
| ST-8 (buyback-and-burn) | **OPEN** | Intentional omission. |
| ST-9 (governance interlock) | **OPEN** | `unstake(uint256, bool hasActiveGovernanceLock)` still caller-supplied (line 252). No on-chain query against an emissions/governance contract. |
| ST-10 (lock indiscriminate) | **OPEN** | `lock(Lock)` still stamps every unlocked deposit (lines 406–416); no amount parameter / split. |
| ST-11 (MIN_UNBONDING_PERIOD_S floor) | **CLOSED** | Enforced at `_validateConfig` and `_applyConfigChange` (lines 478, 528). ✓ |
| ST-12 (refreshLock permissionless) | **CLOSED** | Verified at lines 420–431. ✓ |
| ST-13 (unstake doesn't refresh) | **OPEN** | No pre-refresh loop in `unstake`. |
| ST-14 (vesting bookkeeping) | **OPEN** | `stakingTotals.vestingContract` never written. |
| ST-15 (vesting multiplier formula) | **OPEN** | Same root cause as ST-14. |
| ST-16 (votePower simplification) | **CLOSED** | Acceptable simplification. ✓ |
| ST-17 (lock_duration_ceiling units) | **CLOSED** | Documented unit difference acceptable. ✓ |
| ST-18 (MIN_STAKE units for 18-dec MBRN) | **OPEN** | Constant still literally `1_000_000` (line 63); fails the "≥ 1 MBRN" intent at 18 decimals. |
| ST-19 (depositFee perUnit zero-guard) | **CLOSED** | Verified at line 372. ✓ |
| ST-20 (refreshLock perpetual vs intended) | **OPEN** | `refreshLock` gate is `intendedLockDays > 0` (line 426), not `perpetual_lock.is_some()`. |

**ST-1 lastIdx initialization (priority): CLOSED.**
**Bug02 regression intact (priority): CLOSED.**

Tally: CLOSED 8, PARTIAL 0, OPEN 12 (most OPEN items are intentional reductions documented in the original port plan).

---

## 6. Oracle (`Oracle.sol`)

Prior report: `audit/Oracle-parity.md` (20 items).

| # | Status | Notes |
|---|---|---|
| OR-1 (Pyth→UV3 + operator) | **CLOSED** | Verified two-tier replacement. ✓ |
| OR-2 (UV3 staleness dropped) | **CLOSED** | Verified. ✓ |
| OR-3 (is_usd_par cap) | **CLOSED** | Verified at lines 358–360. ✓ |
| OR-4 (cb trip strict `>`) | **CLOSED** | Verified at line 276. ✓ |
| OR-5 (tripCircuitBreaker re-reads UV3) | **CLOSED** | `tripCircuitBreaker` ignores the hint argument and re-reads UV3 via `_readUniswap(src)`; reverts `NoUniswapObservation` when UV3 unavailable (lines 253–285). |
| OR-6 (setFallbackPrice escape hatch) | **CLOSED** | `forceClearFallback(bytes32)` (lines 306–309) wipes cached fallback so the next set is unbounded. Independent of `resetCircuitBreaker`. |
| OR-7 (TWAP minimum window) | **CLOSED** | `MIN_TWAP_SECS = 300` constant; `_validateSource` reverts `TwapWindowBelowMin` (lines 591–593). |
| OR-8 (decimals ambiguous) | **OPEN** | `OracleSource.decimals` still a single field; `baseDecimals` / `quoteDecimals` not split. |
| OR-9 (single-feed-per-asset) | **OPEN** | Documented as intentional but no chain-feed extension. |
| OR-10 (oracle_time_limit) | **CLOSED** | Acceptable simplification. ✓ |
| OR-11 (basket_id) | **CLOSED** | Acceptable simplification. ✓ |
| OR-12 (MAX_ORACLE_STALENESS_S hard cap) | **CLOSED** | Verified at `_validateStaleness` (line 598). ✓ |
| OR-13 (MAX_PRICE_DEVIATION_PCT cap) | **CLOSED** | Verified at `_validateDeviation` (line 604). ✓ |
| OR-14 (two-role admin) | **CLOSED** | Verified. ✓ |
| OR-15 (observationCardinality validation) | **OPEN** | `_validateSource` still skips cardinality. |
| OR-16 (auto-trip unreachable) | **OPEN** | Branch at lines 222–225 remains dead code under `cbTripThresholdPct >= maxDeviationPct` invariant. |
| OR-17 (`_deviationPct(_,0) == 0` no-op) | **PARTIAL** | OR-5 fix moves the observation source to UV3 internally, so caller can no longer pass 0; OR-17's "feed-died" signal is still mooted because UV3 returning invalid → revert, not trip. |
| OR-18 (provenance lost) | **CLOSED** | Acceptable. ✓ |
| OR-19 (median-of-feeds fallback dropped) | **OPEN** | Intentional but no median surface. |
| OR-20 (clone-config bootstrap) | **OPEN** | Intentional omission. |

**OR-5 (priority — tripCircuitBreaker re-reads UV3): CLOSED.**
**OR-6 (priority — setFallbackPrice escape hatch): CLOSED.**

Tally: CLOSED 13, PARTIAL 1, OPEN 6.

---

## Aggregate

| Contract | CLOSED | PARTIAL | OPEN | Total |
|---|---|---|---|---|
| Auction | 8 | 3 | 3 | 14 |
| LiquidationEngine | 13 | 0 | 1 | 14 |
| LiqQueue | 10 | 2 | 3 | 15 |
| RevenueDistributor | 13 | 1 | 6 | 20 |
| Staking | 8 | 0 | 12 | 20 |
| Oracle | 13 | 1 | 6 | 20 |
| **Total** | **65** | **7** | **31** | **103** |

Note: a majority of the OPEN items in Staking and RevenueDistributor are
INTENTIONAL omissions documented in `SOLIDITY_PORT_GUIDE.md` (delegations,
MBRN emissions, buyback-burn, affiliate promises, take-revenue pull,
keep_raw_cdt, etc.). True "drift" OPEN items concentrated in:

## Three biggest residual parity gaps

1. **Auction A-D-01 / A-D-07 / A-D-09 (proceeds router + per-asset
   distribution + debt forwarding)** — the four-way oracle-priced proceeds
   router (`mbrn_denom`→Disco / `cdt_denom`→RevDist / else→Staking or
   Governance), the `perAssetDistribution` accumulation on `startAuction`,
   and the `fulfill_bad_debt` forwarding-to-burn step are all still
   missing. Combined effect: fee-auction revenue still pools in the
   Auction contract, and bad-debt conservation across the cascade is
   broken.

2. **LiqQueue LQ-D-06 + LQ-D-12 (scale-bump + Liquity two-portion claim
   math)** — drain-side loss is closed by the eager pre-accrual, but the
   full Liquity scale-bump (`< 1e9 → currentScale += 1`) and the
   `(closed_sum + next_sum / 1e9)` cross-scale claim path are still TODOs.
   Long-lived slots remain at precision-rot risk; cross-epoch claims
   silently return 0 in `_accrualDeltaWithEpoch`.

3. **Staking ST-4 / ST-9 / ST-10 (unstake/lock granularity + governance
   interlock)** — `unstake` still marks ALL non-perpetual deposits
   regardless of `mbrnAmount`; `lock` stamps every unlocked deposit with
   no amount parameter; `unstake` still trusts the caller-supplied
   `hasActiveGovernanceLock` boolean rather than querying an
   emissions/governance contract on-chain. Combined: a partial-unstake or
   partial-lock action is unsupported on EVM, and the governance-lock
   check is non-binding.

## File written

`/Users/EBmic/membrane-solidity/audit/M2-Auction-LE-LiqQueue-RevDist-Staking-Oracle-parity-recheck.md`
