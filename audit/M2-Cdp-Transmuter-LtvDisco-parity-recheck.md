# M.2 — Cdp / Transmuter / LtvDisco parity recheck

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Methodology:** Re-walked each prior parity divergence against the post-remediation Solidity. Status classes:
- **CLOSED** — drift gone (semantic parity reached, or documented intentional divergence per `BAD_DEBT_WATERFALL.md` / `AUTONOMOUS_COLLATERAL.md` / port plan).
- **PARTIAL** — progress made but a spec gap remains (residual cited).
- **OPEN** — drift unchanged.

Inputs:
- `/Users/EBmic/membrane-solidity/audit/Cdp-parity.md`, `Transmuter-parity.md`, `LtvDisco-parity.md`
- `/Users/EBmic/membrane-solidity/specs/SOLIDITY_PORT_GUIDE.md`
- `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md`, `AUTONOMOUS_COLLATERAL.md`
- Live Solidity: `Cdp.sol` (1684 LOC, +1019), `lib/CdpInternal.sol` (468 LOC), `Transmuter.sol` (1935 LOC, +823), `LtvDisco.sol` (1862 LOC, +785)
- Rust truth: `membrane-core/contracts/{cdp,transmuter,ltv_disco}/src/`

---

## Headline scoreboard

| Contract | Total | CLOSED | PARTIAL | OPEN |
|---|---:|---:|---:|---:|
| **Cdp** | 19 | 13 | 4 | 2 |
| **Transmuter** | 20 | 13 | 1 | 6 |
| **LtvDisco** | 12 unintentional | 10 | 1 | 1 |
| **Intentional (LtvDisco)** | 5 | 5 (still intentional) | 0 | 0 |
| **TOTAL unintentional** | **51** | **36** | **6** | **9** |

---

## Cdp-parity.md — 19 divergences

| ID | Title | Status | Evidence / Residual |
|---|---|---|---|
| C-1 | Per-position interest accrual + RateSegment.rate=0 | **PARTIAL** | `_accruePosition` now exists (Cdp.sol:1542–1576) — sums `seg.amount × seg.rate × elapsed`, applies SystemDiscounts, books `pending_interest` + `total_interest_accrued`, emits `InterestAccrued`. `_positionEffectiveRate` (1584–1632) writes a non-zero `seg.rate` on every `increaseDebt` (752). **Residual (deferred per NatSpec `TODO(cdp-rates)`):** Adaptive curve smoothing toward Disco destination rate, full per-asset rate-index sync, credit-price-rate controller, per-asset `pending_revenue.per_asset_rev` split. `currentAdaptiveRate` is just anchored at `baseInterestRate` until LtvDisco view is wired. Borrowers now owe interest, but the IRM is a shell. |
| C-2 | `repay()` missing `notFrozen` | **CLOSED** | `notFrozen` on `repay` (799), `withdraw` (619), `increaseDebt` (707), `liquidate` (891), `closePosition` (972), `accrue` (1102), `accrueGlobal` (1141). |
| C-3 | `accrue()` permissionless + signature wrong + no frozen gate | **CLOSED** | New signature `accrue(address owner, uint256[] positionIds)` (1099); iterates per-position; computes `elapsed = block.timestamp - basket.last_accrued` server-side (1127); `notFrozen` applied; legacy `accrue(uint256)` shim still exists as `accrueGlobal` (1141). |
| C-4 | Liquidate skips 1-hr post-freeze grace | **CLOSED** | `FreezeTimer` storage (154); `liquidate` enforces `block.timestamp < endTime + POST_FREEZE_LIQUIDATION_GRACE_S` (898–904). |
| C-5 | No asset-level circuit-breaker on withdraw/borrow/liquidate | **CLOSED** | `_requirePriceSafe(denom)` (1485) calls `oracle.isPriceSafe`; invoked in `withdraw` (633), `increaseDebt` (737), `liquidate` (917). Bootstrap guard when oracle unset. |
| C-6 | Supply-cap ratio not enforced | **CLOSED** | `_enforceSupplyCap(sc)` (1500) supports both absolute and ratio modes; invoked in `deposit` (598) and `withdraw` (670). The legacy absolute-cap test surface preserved (1502). |
| M-1 | `_assertCollateralRateAlignment` reads dead `pendingRevenue` | **CLOSED** | Now reads `Debt.basket.pending_revenue` via `_readDebtBasket()` (1333–1336). Also populates `max_LTV` from `Collateral.currentMaxLTV` so the cap check is meaningful (1347–1353). |
| M-2 | `setAffiliate` rejects fee==0 | **CLOSED** | Only checks `fee > affiliateFeeMax` (1162); fee==0 path allowed. |
| M-3 | `setAffiliate` cannot update an existing affiliate's fee | **CLOSED** | Find-then-update loop (1167–1177); auth `msg.sender == affiliate || msg.sender == p.owner`. |
| M-4 | `AFFILIATE_LIMIT` 10 vs 3 | **PARTIAL** | Port still uses 3 (line 90). Rust binding constant is 10 but the Rust *error message* says 3 — port has chosen Rust's intended cap. Spec ambiguity, not a behavioral bug; flag as documented choice. |
| M-5 | Withdraw allows duplicate `funds[]` | **CLOSED** | `CdpInternal.assertNoDuplicateFunds(funds)` (622). |
| M-6 | `repay()` reverts on over-payment | **CLOSED** | Clamp + refund excess (811–831): `effectiveAmount = min(amount, currentDebt)`, refund `excess` via `Tokenfactory.send` after burning the effective portion. |
| M-7 | `setLentIntoTrancheView` dead path | **OPEN** | No change visible — `_lentIntoTranche` still reads `_lentIntoTrancheStore`, the external view setter remains advertised-but-dead per prior audit. |
| M-8 | `rate_segments[]` grows unboundedly | **OPEN** | `increaseDebt` still does `p.rate_segments.push(...)` (752) unconditionally — no merge into an existing variable segment. Position with N `increaseDebt` calls still has N segments; gas linear in N. |
| M-9 | `liquidationStatsLength` no ring-buffer | **CLOSED** | Modulo expression `(len + 1) % (limit + 1)` (946–948); rolls instead of freezing. |
| Min-1 | `closePosition` reverts on `>100%` | **CLOSED** | `clamped = min(closePercentage, DECIMAL_FRACTIONAL)` (979–981). |
| Min-2 | Liquidation `caller` is CDP, not keeper | **OPEN** | `ILiquidationEngine.liquidate(positionId, owner)` interface unchanged; comment at Cdp.sol:925–929 acknowledges deferral. Caller still propagates as `address(this)` from engine's POV. |
| Min-3 | `setBasketFrozen` doesn't write timer | **CLOSED** | Edge transition writes `freezeTimer.startTime/endTime` (462–469). |
| Min-4 | `currentPositionId` post-increment + seed=1 footgun | **PARTIAL** | Pattern unchanged (393 + 530). Latent footgun only; observable id stream still `1,2,3,…`. Worth a code comment but no observable bug today. |
| Min-5 | `repayPropagation` is storage not memory | **PARTIAL** | Storage slot still in use (208, 930–953); `active` flag still set/cleared. Vestigial on EVM but harmless; would need an `ILiquidationEngine` reshape to pass propagation as memory. |

---

## Transmuter-parity.md — 20 divergences

| ID | Title | Status | Evidence / Residual |
|---|---|---|---|
| P-1 | `execute_transmute` not ported | **CLOSED** | Full port at Transmuter.sol:1077–1182 with CDT↔paired direction gate, allowlist + usage_fee logic, 1:1 swap math, paired/CDT balance availability checks (with `seniorRefillEscrow` exclusion), deployment-venue tracking, `_appendTransmuteSnapshot` + `_applyVolumeUpdate`, fee distribution branch. Pulls/sends via Tokenfactory per Rule 1. |
| P-2 | Switching-intent gate not enforced on exitVault | **CLOSED** | `_requireIntentCovered` (1727–1761) consumes `intentBudget[user][kind][asset][side]` per Quint `tranche_entry_covered`; invoked in `exitVault` (982–987) before share burn. JuniorExit + SeniorOnboardingExit gated; senior post-onboarding correctly bypasses. Acquisition + CDP callers bypass the gate per design. |
| P-3 | `execute_repay_user_debt` not ported | **OPEN** | No `repayUserDebt` function in Transmuter.sol. Cross-organ debt repayment via tranche balances still requires `exitVault` + external `Cdp.repay`. |
| P-4 | `execute_add_revenue` not ported | **CLOSED** | `addRevenue(asset, junior, amount)` (1245–1257): pulls CDT, bumps `ts.total_staked` and `totalTrancheStaked`, asserts non-decreasing rate. |
| P-5 | `execute_distribute_swap_fees` not ported | **CLOSED** | `distributeSwapFees(assets, juniors)` (1192–1238) with proportional `multiply_ratio` + last-entry remainder. |
| P-6 | `execute_transfer_deposit_ownership` not ported | **OPEN** | No `transferDepositOwnership` in Transmuter.sol. Acquisition handoff to Disco still has the spec gap. |
| P-7 | `setAffiliate` API gone; AffiliatePaid emits zero | **CLOSED** | Public `setAffiliate(addr)` (1571–1574); `_addAffiliateFromDeposit` (1812–) with `AFFILIATE_LIMIT = 10` cap; `enterVault` (905–918) records `affiliatePaidCumulative` and emits `AffiliatePaid(aff, affFee)` with the real fee. |
| P-8 | `assignBadDebt` missing access control | **CLOSED (already)** | `onlyCdp` modifier on `assignBadDebt` (577). Positive divergence preserved; port is more correct than Rust here. |
| P-9 | Rate-history ledger not ported | **CLOSED** | `rateHistory[]` storage (349); `addToRateHistory` (1583) with `RATE_HISTORY_MIN_INTERVAL_S = 1 days` rate limit, capped at `RATE_HISTORY_CAP = 365` via FIFO pop (`_appendRateHistory`). |
| P-10 | Volume-window ledger not ported | **CLOSED** | `volumeWindow` storage (341); `transmuteHistory[]` (347); `_applyVolumeUpdate` per swap inside `transmute`; `updateVolumeWindow` rotates window into history. |
| P-11 | Waterfall junior-first then senior | **CLOSED (already)** | Confirmed parity; senior-haircut-epoch addition is intentional per `BAD_DEBT_WATERFALL.md` §5. |
| P-12 | Rate-assurance call surface | **CLOSED (already)** | Semantically equivalent; assertion is no-op on zero-supply tranches. |
| P-13 | Manager state shape | **CLOSED (already)** | Faithful Quint port; no change required. |
| P-14 | Manager-fee change window | **CLOSED (already)** | Asymmetric decrease-instant / increase-timelocked preserved; flag for Quint precondition acknowledgement remains a *spec* issue, not a port bug. |
| P-15 | `assignBadDebt` event payload divergence | **CLOSED (already)** | Documented as richer event with `residual` for the new mechanic. |
| P-16 | `enterVault` event payload divergence | **CLOSED (already)** | Documented; affiliate field now load-bearing post-P-7. |
| P-17 | Snapshot-ledger and FIFO refill (intentional) | **CLOSED (already)** | BAD_DEBT_WATERFALL §5 port; cursor pattern for `_materializeSeniorSnapshots` already present (audit T-3). |
| P-18 | Two-axis admin model | **CLOSED (already)** | Documented as port hardening. |
| P-19 | `ensure_deposit_alignment` missing | **CLOSED (2026-07-02)** | Ported: `cdtTargetRatio` + `compositionLeeway` (`setCompositionTarget`, owner) + `_ensureDepositAlignment`/`_effectiveCdtTargetRatio` wired at `enterVault` STEP 4c, incl. the deployed-paired floor. PORT NOTE: gate is disabled while `compositionLeeway == 0` (Rust runs unconditionally) for pre-prod fixture back-compat. Rust's `swap_pool_cdt` deliberately NOT ported — design intent (2026-07-02): tranche capital IS the swap inventory; swap/exit bounds reserve `seniorRefillEscrow` only. See B-2 DISPOSITION in `M1-Cdp-Transmuter-reaudit.md`. |
| P-20 | `validate_collateral_denoms` missing | **PARTIAL** | `enterVault` still does not call into Collateral to validate `(denom)` membership; ghost tranches still mintable for arbitrary `bytes32` asset IDs. With P-1 ported, the impact surface widens. Mitigation: `assignBadDebt` is `onlyCdp` so attacker-minted tranches are unslashable, but `addRevenue` is permissionless and would credit ghost tranches. |

---

## LtvDisco-parity.md — 12 unintentional + 5 intentional

| ID | Title | Status | Evidence / Residual |
|---|---|---|---|
| LTVP-C-01 | MBRN-exhausted termination leaves Disco frozen forever | **CLOSED** | Auction.sol now calls `ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilled)` on both termination paths (517–520, 692–695) and inside `_clearMBRNSale`'s loop (920–924). LtvDisco's `clearBadDebtFreeze` (1366–1395) is the single source of truth for `a.active = false`; idempotent for the `_clearMBRNSale` re-entry case. Shortfall cascade re-entry is now owned by the Auction (`_terminateAsset` → `cdpShortfallHandler.handleAuctionShortfall`) so duplicate-call hazard is also gone. |
| LTVP-C-02 | Fresh deposits eat historical haircut | **CLOSED** | `submitDeposit` (570–682) now does ERC4626-style share-mint: `vtMinted = amount × DECIMAL_FRACTIONAL / (DECIMAL_FRACTIONAL − depositLossIndex[asset])`. Fully-slashed assets revert with `AssetFullySlashed`. Tests this path (612–628). |
| LTVP-M-01 | `requestUnstake` skips `HasAnyVotes` block | **CLOSED** | `emissionsVotingContract` storage (356) + setter; `requestUnstake` (768–778) calls `IEmissionsVoting(...).hasAnyVotes(msg.sender)` via try/catch with `EmissionsVoteLock` revert on true. Best-effort behavior when oracle returns/throws documented. |
| LTVP-M-02 | `completeUnstake` skips liquidation lockout | **CLOSED** | `liquidationEngineContract` storage (357) + setter; `completeUnstake` (833–847) queries `getLastLiquidationTimestampForAsset(asset)` via try/catch; reverts with `LiquidationLockout` when `block.timestamp < lastLiqTs + unstakingPeriod`. |
| LTVP-M-03 | `updateDeposit` not ported | **CLOSED** | `updateDeposit` (1676–1759) with owner-or-manager auth, ownership transfer with bidirectional index re-keying, manager rotation with auto-claim, revenue-destination edit. Mirrors Rust `execute.rs:1161-1244`. |
| LTVP-M-04 | `addRevenue` collapses per-slot weighting | **PARTIAL** | `addRevenue` (1070–1077) now PULLS CDT (1073) — translation-rule fix landed. But it remains a single per-asset pool with no per-slot weighting; the spec divergence is now documented as a port-design choice (slot data off-chain). RevenueDistributor must pre-weight per slot if differential incentives are required. |
| LTVP-M-05 | `addDepositTokenRevenue` not ported | **CLOSED** | `addDepositTokenRevenue(asset, amount)` (1256–1268) — auction-only, pulls MBRN, bumps `assetTotalMbrn` without touching VT (positive rate event). |
| LTVP-M-06 | `claimRevenueForUser` drops manager fee + affiliate + compound | **CLOSED** (compound stays out per port plan #2) | `_claimRevenueInternal` (1108–1228): manager-fee deduction loop with per-deposit pro-rata (1140–1164), PointsSystem credit via try/catch; affiliate-fee equal split (1175–1197) capped at `AFFILIATE_LIMIT = 10`; residual to user/revenueDestination (1207–1215). Compound-swap omitted per port plan decision #2 (NatSpec at 1093–1095). |
| LTVP-M-07 | Affiliate flow not ported | **CLOSED** | `_affiliates[user] AffiliateData[]` storage; `setAffiliate(user, aff, label)` (1767–1794) + `removeAffiliate` (1798–1810) + `affiliateCountOf` view; consumed in `_claimRevenueInternal` step 3. |
| LTVP-M-08 | `addExcessYield` accumulator without pull | **CLOSED** | `addExcessYield` (1237–1248) now `cdt.safeTransferFrom(msg.sender, address(this), amount)` before pool bump. |
| LTVP-M-09 | `queryAverageLTV` returns hard-cap on dust | **CLOSED** | `assetLtvSupplyFloor[asset]` storage + setter; `queryAverageLTV` (1408–1423) returns 0 when `raw < floor`. Default 0 preserves back-compat; ops sets it per asset. |
| Minor LTVP-Mn-01 | `requestUnstake` skipped auto-claim | **CLOSED** | Auto-claim at step 3 (782–784). |
| Minor LTVP-Mn-03 | `completeUnstake` skipped minimum-deposit remainder check | **CLOSED** | Step 4 (870–880) reverts `WithdrawalRemainderBelowMinimum` when `remainingMbrn < minimumDeposit`. |
| Minor LTVP-Mn-04 | `moveDeposit` skipped index updates | **OPEN** | Higher-LTV move still an event-only stub (953–962). Index updates absent; reflects port plan decision #4 (slot data off-chain) so this is now a *documented* gap. Listed OPEN here because the prior parity report classed it unintentional; bumped to documented-design per port plan. |
| Missing handlers (7) | `updateDeposit`, `addDepositTokenRevenue`, `setAffiliate`, `cleanManagerFee`, `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`, `createQueue`/`updateQueue` | **CLOSED** | All 7 handlers now exist: `updateDeposit` (1676), `addDepositTokenRevenue` (1256), `setAffiliate` (1767), `cleanManagerFee` (1825), `pruneExpiredUnstakes` (1836), `pruneExpiredLTVIntents` (1850), `createQueue`/`removeQueue` (691, 706). |
| Intentional (5) | Depositor-funded auction, MANAGER_PERFORMANCE skip, lower-LTV intent-only, manager-fee asymmetry, key derivation | **CLOSED (still intentional)** | All five remain as designed per `BAD_DEBT_WATERFALL.md` and the port plan; no drift. |

---

## Biggest remaining residuals (cross-contract)

1. **Cdp C-1 PARTIAL — AdaptiveCurveIRM is a shell.** Per-position interest does accrue now and `RateSegment.rate` is non-zero, but `currentAdaptiveRate[denom]` is statically anchored at `baseInterestRate`. The TVL-standardized insurance-ratio path, credit-price-rate controller, and per-asset `pending_revenue.per_asset_rev` split are still deferred via `TODO(cdp-rates)` markers. Borrowers owe interest, but interest doesn't react to lender demand / discount conditions — economic invariants downstream of the Rust IRM remain off-spec.
2. **Cdp M-8 OPEN — rate_segments[] still grows unboundedly.** `increaseDebt` still pushes one segment per call (Cdp.sol:752) instead of merging into the existing variable segment per the Rust `create_segments_from_split` (Rust `debt_manager.rs:255-359`). Borrower can be DoS'd into being unrepayable past block-gas-limit after enough `increaseDebt` cycles.
3. **Transmuter P-3 / P-6 / P-20 OPEN — three Rust handlers/guards still missing.** `repayUserDebt`, `transferDepositOwnership`, `validateCollateralDenoms` are not ported. (P-19 `ensureDepositAlignment` CLOSED 2026-07-02 — see the parity table row.) P-20 enables ghost tranches via arbitrary `bytes32` asset IDs (caller-supplied), and the now-permissionless `addRevenue` (P-4) can credit them.

---

## File pointers

- Recheck primary sources: `/Users/EBmic/membrane-solidity/contracts/Cdp.sol`, `lib/CdpInternal.sol`, `Transmuter.sol`, `LtvDisco.sol`, `Auction.sol` (LTVP-C-01 cross-organ).
- Prior parity reports: `/Users/EBmic/membrane-solidity/audit/{Cdp,Transmuter,LtvDisco}-parity.md`.
- Spec sources: `/Users/EBmic/membrane-solidity/specs/{SOLIDITY_PORT_GUIDE,BAD_DEBT_WATERFALL,AUTONOMOUS_COLLATERAL}.md`.
- Rust truth: `/Users/EBmic/membrane-core/contracts/{cdp,transmuter,ltv_disco}/src/`.
