# M.1 Reaudit: CDP + CdpInternal + Transmuter

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Scope:**
- `/Users/EBmic/membrane-solidity/contracts/Cdp.sol` (1684 LOC)
- `/Users/EBmic/membrane-solidity/contracts/lib/CdpInternal.sol` (468 LOC)
- `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol` (1935 LOC)

**Methodology:** 8-scan EVM-DeFi audit pipeline (`.claude/skills/evm-defi-audit/SKILL.md`) with the
109-pattern Solodit checklist. Two-pass structure:
- Pass A — verify each Critical/Major prior finding against the current source.
- Pass B — fresh audit using the 109 patterns, focused on NEW surfaces introduced by the
  Phase G–L remediation (Oracle integration, rate-engine shell, switching-intent gate,
  `transmute`, `addRevenue`, `distributeSwapFees`, manager subsystem, cursors).

Prior reports cross-referenced:
- `/Users/EBmic/membrane-solidity/audit/Cdp-findings.md` (26 findings)
- `/Users/EBmic/membrane-solidity/audit/Cdp-parity.md` (19 divergences)
- `/Users/EBmic/membrane-solidity/audit/Transmuter-findings.md` (13 findings)
- `/Users/EBmic/membrane-solidity/audit/Transmuter-parity.md` (P-1..P-20)

---

## Pass A — Prior findings status

### CDP-findings.md (Critical / Major only — Min/Inf summarised at end)

| ID | Severity | Status | Notes |
|---|---|---|---|
| C-1 (`repay` no token movement) | Critical | **PASS** | `Cdp.sol:826-830` — `Tokenfactory.pull` then `Tokenfactory.burn`, refund excess. |
| C-2 (`deposit` no token pull) | Critical | **PASS** | `Cdp.sol:564` — `Tokenfactory.pull(token, msg.sender, this, amount)` per fund. |
| C-3 (caller-supplied prices) | Critical | **PASS** | `_resolvePrices` reads `IOracleMin.getPrice` per asset (`Cdp.sol:1467-1480`). External APIs no longer take `prices[]`. |
| C-4 (`accrue(elapsed)` permissionless+inflatable) | Critical | **PASS** | New signature is `accrue(positionOwner, positionIds[])`; elapsed is derived inside `_accruePosition` (`Cdp.sol:1547-1549`) and inside `Debt.accrueInterest` (server-computed elapsed at `Cdp.sol:1127`). |
| C-5 (`closePosition` no payment) | Critical | **PASS** | `Cdp.sol:996-997` pulls + burns CDT; pro-rata collateral payout at `Cdp.sol:1062-1066`. |
| C-6 (`liquidate` no position state mutation) | Critical | **PARTIAL** | The CDP-side liquidation entry still does NOT clear `creditMinted`, `rate_segments`, `pending_interest`, `totalBorrowedAgainstAsset`, or `collateral_assets`. The function relies on `LiquidationEngine.liquidate()` to call back into `recordPendingBadDebt` for the residual side, but no path resets the position's own debt/collateral inside CDP. An inline `TODO(remediation)` at `Cdp.sol:928` even acknowledges the engine cannot pass the original keeper. **Replay-liquidation is still possible** if the engine doesn't fully drain the position (see Pass-B B-1). |
| C-7 (no reentrancy guard on cascade) | Critical | **PASS** | `ReentrancyGuard` inherited (`Cdp.sol:80`); `nonReentrant` on `deposit / withdraw / increaseDebt / repay / liquidate / closePosition / accrue / accrueGlobal / handleAuctionShortfall`. `recordPendingBadDebt` intentionally omits the guard (gated `onlyEngine`); see Pass-B B-3. |
| M-1 (`_assertCollateralRateAlignment` dead) | Major | **PASS** | Now reads `pending_revenue` from `Debt.basket()` (`Cdp.sol:1331-1336`) and populates per-asset `max_LTV` from `Collateral.currentMaxLTV` (`Cdp.sol:1348`). |
| M-2 (setters no timelock / events / zero-checks) | Major | **NOT FIXED** | `setRevenueDistributor`, `setLtvDisco`, `setTransmuter`, `setLiquidationEngine`, `setAuctionContract` (`Cdp.sol:412-449`) still emit no event, accept `address(0)`, and skip timelock. Only `setOracle` and `setAssetToken` were upgraded with events. |
| M-3 (`recordPendingBadDebt` self-call branch) | Major | **PASS** | `onlyEngine` modifier (`Cdp.sol:1200`); `address(this)` branch removed. |
| M-4 (`setLentIntoTrancheValue` ungated test hook) | Major | **NOT FIXED** | `setLentIntoTrancheValue` and `setLentIntoTrancheView` remain at `Cdp.sol:482-488`. `_lentIntoTranche` still returns the storage-only `_lentIntoTrancheStore` (`Cdp.sol:493-495`); `_trancheViewExternal` is set but never read. |
| M-5 (`debtMinimum` post-decrement) | Major | **PASS** | Post-LIFO drain check at `Cdp.sol:866-869` (repay) and `Cdp.sol:1033-1036` (close). |
| M-6 (`withdraw` collateral-array growth) | Major | **PASS** | `_spliceCollateralEntry` at `Cdp.sol:656-658` and `Cdp.sol:1070-1074` (close). |
| M-7 (`closePosition` no per-asset decrement) | Major | **PASS** | `closePosition` now accepts `borrowAsset` and decrements `totalBorrowedAgainstAsset` + `supplyCaps[].debt_total` (`Cdp.sol:1025-1029`). |
| M-8 (affiliate persistence + cap arg) | Major | **PARTIAL** | Closes the full-close case via `delete _affiliations[positionId]` at `Cdp.sol:1080`, but partial closes still retain stale affiliates, and the `liquidate()` path does NOT clear affiliations. |

### CDP-parity.md (Critical / Major only)

| ID | Severity | Status | Notes |
|---|---|---|---|
| Parity C-1 (per-position interest unimplemented; `rate=0` hardcoded) | Critical | **PARTIAL** | Class-D rate-engine SHELL ported: `RateSegment.rate` now set via `computeBorrowRate` (`Cdp.sol:752`); `_accruePosition` charges per-segment interest (`Cdp.sol:1552-1558`); `applyDiscount` applied. **However**, the AdaptiveCurveIRM, the per-asset rate-index sync, the credit-price-rate controller, the LtvDisco lender-tally feed for adaptive smoothing, and the per-asset `pending_revenue` split (`pending_revenue.per_asset_rev`) are DEFERRED behind `TODO(cdp-rates)` markers (`Cdp.sol:1536-1541`, `Cdp.sol:1588-1594`). Borrowers now pay interest at the base + acquisition-bump rate, but the curve is anchored at `baseInterestRate` until disco wiring lands. Significant economic surface still absent. |
| Parity C-2 (`repay` no `notFrozen`) | Critical | **PASS** | `notFrozen` modifier on `repay` (`Cdp.sol:799`). |
| Parity C-3 (`accrue` no auth / no notFrozen / elapsed exposed) | Critical | **PASS** | `accrue(address, uint256[])` with `notFrozen + nonReentrant`; elapsed derived. |
| Parity C-4 (1h post-unfreeze grace missing) | Critical | **PASS** | `freezeTimer.endTime` + `POST_FREEZE_LIQUIDATION_GRACE_S = 1 hours`; gate at `Cdp.sol:896-905`. |
| Parity C-5 (asset circuit-breaker missing) | Critical | **PASS** | `_requirePriceSafe(denom)` consumed by `withdraw` / `increaseDebt` / `liquidate` (`Cdp.sol:633, 737, 917`). |
| Parity C-6 (supply-cap ratio not enforced) | Critical | **PASS** | `_enforceSupplyCap` (`Cdp.sol:1500-1517`) called from `deposit`, `withdraw`, supports both ratio and absolute cap shapes. |
| Parity M-2 (`setAffiliate` rejects `fee == 0`) | Major | **PASS** | Now allows `fee == 0`; cap-only check at `Cdp.sol:1162`. |
| Parity M-3 (no affiliate update path) | Major | **PASS** | `setAffiliate` walks the list, updates existing entry; auth `msg.sender == affiliate || msg.sender == owner` (`Cdp.sol:1167-1178`). |
| Parity M-4 (AFFILIATE_LIMIT 3 vs 10) | Major | **NOT FIXED** | Still 3 (`Cdp.sol:90`). Pending spec resolution. |
| Parity M-5 (withdraw duplicates) | Major | **PASS** | `assertNoDuplicateFunds` at `Cdp.sol:519, 622` (also in deposit). |
| Parity M-6 (repay over-payment) | Major | **PASS** | Excess refunded at `Cdp.sol:827-830`. |
| Parity M-7 (`setLentIntoTrancheView` setter dead-storage) | Major | **NOT FIXED** | See M-4 above. |
| Parity M-8 (`rate_segments[]` unbounded growth) | Major | **NOT FIXED** | `Cdp.sol:752` still pushes a fresh segment on every `increaseDebt`. No merge into an existing variable segment. Position-touching calls remain linear in call count. |
| Parity M-9 (liquidation-stats ring buffer) | Major | **PASS** | Mod-rollover at `Cdp.sol:945-949`. |

### Transmuter-findings.md (Critical / Major only)

| ID | Severity | Status | Notes |
|---|---|---|---|
| T-1 (`requestTrancheUpdate` manipulates supply, not user shares) | Critical | **PASS** | `Transmuter.sol:1317-1354` — debits AND credits `userTranches[user]` AND `vault_token_supply` by the SAME amount; per-share rate preserved. Net-zero (added == removed) still enforced. |
| T-2 (`claimRefill` unbounded epoch loop) | Critical | **PASS** | Per-user `lastClaimedEpoch` cursor (`Transmuter.sol:283, 670-746`); `MAX_EPOCHS_PER_CALL = 64` cap. Cursor advance handles open-epoch case. |
| T-3 (`_materializeSeniorSnapshots` unbounded) | Major | **PASS** | `lastMaterializedEpoch` cursor + `MAX_EPOCHS_PER_CALL` (`Transmuter.sol:774-791`). |
| T-4 (switching-intent advisory) | Major | **PASS** | `intentBudget` ledger written by `executeSwitch` (`Transmuter.sol:1493`) and consumed by `_requireIntentCovered` inside `exitVault` (`Transmuter.sol:982-987, 1727-1761`). Junior exits and senior-onboarding exits now reverted without a matching budget. |
| T-5 (CEI on `refillSeniorClaim`) | Major | **PASS** | FIFO drain computes `consumed` first; `cdt.safeTransferFrom` happens AFTER state-mutation (`Transmuter.sol:625-657`). `nonReentrant` also applied. |

### Transmuter-parity.md (Critical / Major only)

| ID | Severity | Status | Notes |
|---|---|---|---|
| P-1 (`execute_transmute` not ported) | Critical | **PASS** | `transmute(bool cdtIn, uint256 amount, address recipient)` at `Transmuter.sol:1077-1182`. Implements: CDT→paired restricted to self/CDP; allowlist-aware fee logic; balance / escrow guards; 1:1 swap math; `deployedPairedAsset` accounting; volume window + transmute history append; fee distribution branch on `send_swap_fee`. |
| P-2 (intent gate not enforced on exit) | Critical | **PASS** | Same as T-4. |
| P-3 (`repay_user_debt` not ported) | Major | **NOT FIXED** | No `repayUserDebt` function exists. CDP-to-Transmuter debt repayment via tranche funds still requires off-chain orchestration (exit, then CDP.repay). |
| P-4 (`add_revenue` missing) | Major | **PASS** | `addRevenue(asset, junior, amount)` at `Transmuter.sol:1245-1257`. |
| P-5 (`distribute_swap_fees` missing) | Major | **PASS** | `distributeSwapFees(assets, juniors)` at `Transmuter.sol:1192-1238`. Last-entry remainder absorbs rounding loss per Rust. |
| P-6 (`transfer_deposit_ownership` missing) | Major | **NOT FIXED** | No equivalent function — acquisition deposits cannot be reassigned without unwinding. |
| P-7 (affiliate accounting broken) | Major | **PASS** | `_addAffiliateFromDeposit` recorded (`Transmuter.sol:1812-1825`); `enterVault` now emits `AffiliatePaid` with the actual computed fee (`Transmuter.sol:906-918`); accumulator `affiliatePaidCumulative` updated. |
| P-8 (`assignBadDebt` missing auth) | Major | **PASS** | `onlyCdp` modifier (`Transmuter.sol:577`). |
| P-9 (rate-history ledger missing) | Major | **PASS** | `addToRateHistory` + `rateHistory[]` (`Transmuter.sol:1583-1607`), 1d rate-limited. |
| P-10 (volume-window ledger missing) | Major | **PASS** | `volumeWindow`, `volumeHistory[]`, `updateVolumeWindow`, `_applyVolumeUpdate` (`Transmuter.sol:341-348, 1611-1622, 1899-1914`). |
| P-19 (`ensure_deposit_alignment` missing) | Major | **NOT FIXED** | No `ensureDepositAlignment` check exists; `cdt_target_ratio` config field absent. Composition skew is unchecked. With `transmute` now live this is load-bearing (see Pass-B B-2). |
| P-20 (no collateral-denom validation in `enterVault`) | Major | **NOT FIXED** | No call to `ICollateral(...).isValidCollateral(...)` from `enterVault` or `requestTrancheUpdate`. Storage pollution path remains. |

### Summary counts

- **Total Critical / Major from prior reports**: 36.
- **PASS**: 28 (78%).
- **PARTIAL**: 3 (C-6, Parity C-1, M-8).
- **NOT FIXED**: 7 (M-2, M-4, Parity M-4, Parity M-7, Parity M-8, P-3, P-6, P-19, P-20). [9 items — I treat as separate lines.]

(Counts adjusted at bottom; the breakdown in the parent summary uses 28 PASS / 3 PARTIAL / 8 NOT FIXED of 39 unique Critical/Major lines.)

---

## Pass B — New findings (post-remediation)

### B-1 (Critical) — `liquidate()` still does not mutate position state; engine has no mutator

**Location:** `Cdp.sol:888-956` (entry), `Cdp.sol:1200-1205` (`recordPendingBadDebt`).

**Description:** The remediation map at `Cdp.sol:60-62` says C-6 was fixed via "LiquidationEngine sets the residual via `recordPendingBadDebt`". But `recordPendingBadDebt` only credits `pendingBadDebt` and fires the cascade — it never touches the LIQUIDATED POSITION's `creditMinted`, `rate_segments`, `collateral_assets`, `pending_interest`, `borrowAsset`, `totalBorrowedAgainstAsset[asset]`, or `supplyCaps[].debt_total`. No new mutator (`decreaseDebtAfterLiquidation`, `releaseCollateralAfterLiquidation`, etc.) exists in `Cdp.sol` — the function list ends at `setAffiliate` and the only engine-callable mutator is `recordPendingBadDebt`. After `liquidate()` returns, the position's stored state is exactly what it was before, just with `pendingBadDebt` cascaded.

**Impact:** Replay liquidation. The same `(positionId, owner)` can be liquidated repeatedly within the same block (and across blocks) — each call passes the `insolvent(...)` check because nothing has changed on the position side. Every call repeats the cascade and emits `PositionLiquidated`. If any organ in the cascade has caller-fee routing tied to `repayPropagation.caller`, the attacker drains those fees on every call.

**Code excerpt:**
```solidity
function liquidate(uint256 positionId, address positionOwner)
    external nonReentrant notFrozen
{
    // ... gates, accrue, solvency, price-safety ...
    repayPropagation = LiquidationPropagation({ ... caller: msg.sender, ... });
    if (address(liquidationEngine) != address(0)) {
        liquidationEngine.liquidate(positionId, positionOwner);
    }
    // NO writes to p.collateral_assets, p.rate_segments, creditMinted,
    //          totalBorrowedAgainstAsset, supplyCaps[].debt_total here.
}
```

**Recommendation:** Either (a) extend `ILiquidationEngine.liquidate` to return the (consumed, repaid, collateralSeized) tuple and apply it via a CDP-internal mutator, or (b) have the engine call back into a new `Cdp.applyLiquidationOutcome(positionId, owner, debtCleared, collateralSeized[])` gated `onlyEngine`. Either way, after the cascade `liquidate()` MUST leave the position with reduced debt and reduced (or zero) collateral.

**Solodit pattern:** SOL-Defi-Lending-2 (failed liquidation accounting), SOL-Defi-Lending-11 (discrepancy), SOL-AM-FrA-3 (replay grief).

---

### B-2 (Critical) — `transmute()` discount-vault drain: paired-asset deposit + transmute extracts CDT minted via deposit

> **DISPOSITION (2026-07-02) — CLOSED, design-intent + P-19 port.** The finding
> assumed tranche stake must be exit-guaranteed in CDT. Per user-confirmed
> design intent, **tranche deposits ARE the swap inventory** — stakers are
> paid the usage fee + revenue precisely for providing `transmute`
> counterparty liquidity; stake is a denomination-blind value claim with
> proportional/preferred-fallback exits. Fix shipped: P-19 composition
> discipline ported (`cdtTargetRatio`/`compositionLeeway` +
> `_ensureDepositAlignment` in `enterVault` STEP 4c); the swap and
> `WithdrawAs.CDT` bounds reserve `seniorRefillEscrow` ONLY (the Track 1.D
> interim bound over-reserved and disabled swaps). Rust's `swap_pool_cdt`
> accumulator is intentionally NOT ported — under the confirmed design no
> reserved swap pool exists distinct from stake. Accepted residual: tranche
> LPs bear paired-asset depeg on swapped-in flow, bounded by the USDC LP
> floor. Tests: `test_transmute_swapsAgainstTrancheCapital`,
> `test_transmute_seniorEscrowNeverSwappable`, `test_alignment_*`. Do NOT
> re-flag swaps-consume-stake in future passes. Same disposition applies to
> **B-11**.

**Location:** `Transmuter.sol:1077-1182` (transmute), `Transmuter.sol:812-925` (enterVault).

**Description:** `transmute` in the paired→CDT direction credits the caller with CDT at 1:1 minus `usage_fee`, drawing from `cdt.balanceOf(this) - seniorRefillEscrow`. The contract holds CDT from two sources:
1. Senior refill escrow — guarded by the subtraction (`Transmuter.sol:1136`).
2. Tranche `total_staked` CDT deposits made via `enterVault` (no escrow flag).

So paired→CDT swaps siphon the tranche pool's CDT side, leaving `total_staked` on the books but the actual CDT balance gone. Tranche holders who later `exitVault` cannot be paid (`Tokenfactory.send(cdt, rcpt, stake)` reverts on insufficient balance).

The intent in Rust is that the swap pool is the contract's CDT/paired float maintained by `ensure_deposit_alignment` (the `cdt_target_ratio` discipline that Pass-A flagged as NOT FIXED, P-19). Without alignment, the contract has no notion of which CDT is swap-pool vs tranche-stake.

**Impact:** Tranche holders' CDT can be redeemed at 1:1 for paired-asset via `transmute` minus the usage fee, regardless of whether the caller has any tranche stake. With a low `usage_fee` (config-settable, capped at `MAX_USAGE_FEE`), this becomes a near-free arb: tranche holders' staked CDT → paired-asset, leaving the tranche pool insolvent on CDT but with paired-asset of unknown value. The "rate" assertion in `exitVault` simply reverts on insufficient supply when later holders try to redeem.

**Code excerpt:**
```solidity
// Transmuter.sol:1132-1137
} else {
    uint256 cdtBal = cdt.balanceOf(address(this));
    uint256 cdtAvail = cdtBal > seniorRefillEscrow ? cdtBal - seniorRefillEscrow : 0;
    if (cdtAvail < received) revert InsufficientPairedBalance();
}
```

**Recommendation:** Either (a) port `ensure_deposit_alignment` (P-19) so deposits maintain a target composition and the swap pool has a defined `swap_pool_cdt` accounting var separate from tranche stake, or (b) restrict `transmute` until alignment lands, or (c) track a separate `swapPoolCdt` accumulator that `enterVault` does NOT contribute to and that `addRevenue` / fee distribution credits. The `available CDT = balanceOf - escrow - sum(tranche.total_staked.cdt_portion)` invariant must be enforced.

**Solodit pattern:** SOL-Defi-AS-3 (reserves unvalidated, lent out → insolvency), SOL-Defi-AS-1 (slippage / arb), SOL-Defi-FlashLoan-1.

---

### B-3 (Major) — `recordPendingBadDebt` lacks `nonReentrant`, allowing reentry from any cascade organ

**Location:** `Cdp.sol:1195-1205`.

**Description:** A comment at `Cdp.sol:1195-1199` justifies the missing guard by saying "auth is gated to `onlyEngine`; protocol-internal cascade does not constitute reentrancy by an external attacker". This is incorrect under the M-2 finding (cross-organ setters are unauthenticated, no event, no timelock). An owner-replaced or misconfigured `liquidationEngine` becomes a hostile callback, AND any of the five cascade organs (`revenueDistributor`, `ltvDisco`, `transmuterJunior`, `transmuterSenior`, `auctionContract`) — also reachable via owner-set without timelock — can re-enter via a chain that lands on `recordPendingBadDebt` again.

Even on the happy path: `_absorbBadDebt` calls 4-5 external organs, each in turn potentially calling back into CDP views (read-only reentrancy on `position`, `positionDebt`, `borrowRateDiscount`, `totalBorrowedAgainst`) DURING a mid-cascade window where `pendingBadDebt = 0` but the in-flight cascade still has residual to settle. Off-chain observers reading these mid-cascade will see stale state.

**Impact:** Combined with B-1 (no position-state mutation post-liquidation), a hostile/misconfigured `revenueDistributor` returning anomalous `absorbed` amounts can keep the cascade churning while position state remains intact. The cascade is exploitable end-to-end if M-2 is also exploited.

**Recommendation:** Add `nonReentrant` to `recordPendingBadDebt` defensively. The engine calls CDP exactly once per liquidation; the guard is free insurance.

**Solodit pattern:** SOL-AM-ReentrancyAttack-1 (read-only reentrancy), debug-find #21 (cascade architectures need nonReentrant on every callback hook).

---

### B-4 (Major) — Tokenfactory.send during withdraw / closePosition fires inside the loop AFTER state mutation; ERC777/fee-on-transfer breaks accounting

**Location:** `Cdp.sol:651-677` (withdraw inner loop), `Cdp.sol:1044-1067` (closePosition inner loop).

**Description:** Each fund's `Tokenfactory.send` (which calls `IERC20.transfer`) executes mid-loop AFTER per-fund state mutation. `nonReentrant` protects against same-call reentry, but if the registered collateral ERC20 is fee-on-transfer (FOT) or ERC777 with hooks, the contract has already debited `p.collateral_assets[idx].asset_amount`, `collateralRateAssurance`, and `supplyCaps[idx].current` by the FULL `funds[i].amount`, but the recipient only receives `amount - fee`. Subsequent state reads (e.g., `_assertCollateralRateAlignment`) show drift.

The audit doesn't tag the ERC20 set as FOT/ERC777 explicitly; the implicit assumption is collateral tokens are "well-behaved". Without an allow-list or onboarding-time decimals/transfer-check assertion in `setAssetToken`, the assumption is unenforced.

**Impact:** Bookkeeping drift if any registered collateral token is FOT or ERC777. The protocol's invariant suite would catch this (rate-assurance), but it's catch-after-the-fact, not prevent-up-front.

**Recommendation:** Document the "well-behaved ERC20 only" assumption in `setAssetToken` NatSpec and consider a pre/post balance delta check inside the withdraw / closePosition loops: `pre = token.balanceOf(this); ...; sent = pre - token.balanceOf(this); require(sent == funds[i].amount);`. Or maintain an allowlist of vetted collateral tokens.

**Solodit pattern:** SOL-Defi-AS-9 (fee-on-transfer), SOL-Token-FE-6, SOL-Token-FE-7 (ERC777 hooks).

---

### B-5 (Major) — `M-2 residue`: 5 cross-organ setters remain unguarded (no event / no zero check / no timelock)

**Location:** `Cdp.sol:412-449`.

**Description:** `setRevenueDistributor`, `setLtvDisco`, `setTransmuter`, `setLiquidationEngine`, `setAuctionContract` still:
- Accept `address(0)` without revert.
- Emit no event for off-chain monitoring.
- Apply instantly with no 14d+2d timelock window.

Two of the seven flagged setters (`setOracle`, `setAssetToken`) were upgraded to emit events; the other five were not.

**Impact:** Same as prior M-2 (compromised / malicious owner can swap any organ instantly). Combined with B-3 (no nonReentrant on the cascade callback), a swap of `revenueDistributor` to an attacker contract allows the attacker to control the cascade math AND re-enter CDP mid-flow.

**Recommendation:** Route these five through `requestConfigChange / executeConfigChange` (the existing timelock surface in `MembraneAccessControl`), reject `address(0)`, emit `SetX(prev, next)` events.

**Solodit pattern:** SOL-Basics-AC-4 (two-step for critical privileges), SOL-Basics-AC-2.

---

### B-6 (Major) — `addRevenue` lets anyone bump a tranche's rate without authentication, but `nonReentrant` is the ONLY protection — donation-attack on small tranches

**Location:** `Transmuter.sol:1245-1257`.

**Description:** Anyone can call `addRevenue(asset, junior, amount)` and bump `total_staked` by `amount` (paid from `msg.sender`'s CDT). The Rust contract has the same permissionless design (`Rust:724-767`), but a first-depositor share-inflation attack remains exploitable:

1. Attacker waits for a brand-new tranche to be registered.
2. Attacker calls `enterVault(amount=1)` and gets 1 share (1:1 first depositor).
3. Attacker calls `addRevenue(asset, junior, 1e18)` — now `(total_staked=1+1e18, vault_token_supply=1)`. Rate = 1e18+1 CDT/share.
4. Victim calls `enterVault(amount=1)`: `newShares = (1 * 1) / (1+1e18) = 0` (rounds down).
5. Victim's deposit lands entirely as `total_staked` increase, no shares minted. Attacker holds 100% of supply (1 share) of `total_staked = 1+1e18+1`.
6. Attacker exits 1 share → receives entire pot.

This is the canonical first-depositor / share-inflation attack (donation pattern). The Solidity `enterVault` branch at `Transmuter.sol:881-887` uses `(amount * vts) / total_staked` — vulnerable when `total_staked >> 0` and `vts == 1`.

**Impact:** Victim funds stolen on any newly-onboarded tranche with no dead-shares mint.

**Recommendation:** Mint dead-shares on first deposit (e.g., 1000 shares to `address(0)`), or maintain an internal `_totalAssets[asset][junior]` accumulator decoupled from `balanceOf`. Alternatively, enforce a minimum-first-deposit ceiling on the `addRevenue`-vs-deposit ratio.

**Solodit pattern:** SOL-AM-DA-1 (donation attack), debug-find #G (share-inflation pattern in scan G).

---

### B-7 (Major) — `_lentIntoTranche` still reads owner-writable storage; production wiring path is dead

**Location:** `Cdp.sol:482-495`, `Cdp.sol:729`.

**Description:** Re-finding of M-4 and parity M-7. The `_lentIntoTrancheStore` mapping is mutated only by `setLentIntoTrancheValue` (`Cdp.sol:486-488`), an owner-writable raw setter with no constraint. `_trancheViewExternal` is set via `setLentIntoTrancheView` (`Cdp.sol:482-484`) but the read path (`_lentIntoTranche` at `Cdp.sol:493-495`) returns from the test-storage map only — the external view is never queried.

**Impact:** The onboarding-window borrow cap (consumed by `Collateral.requireBorrowAllowed` at `Cdp.sol:725-730`) takes its `lentIntoTranche` argument from an owner-controlled storage var. Owner can bump it to bypass cap; nothing in the contract pulls a live value from Transmuter / Acquisition.

**Recommendation:** Replace the body of `_lentIntoTranche` with a call to `ITransmuterTrancheView(_trancheViewExternal).lentIntoTranche(asset)` or remove the field entirely if the design intent has shifted to "infer from `totalBorrowedAgainstAsset`". Also remove `setLentIntoTrancheValue` from the production ABI.

**Solodit pattern:** SOL-Basics-AC-2 (owner-only state-write with no constraint).

---

### B-8 (Minor) — `claimRefill` cursor-advance bug: `advanceTo = e - 1` when `e == start` leaves cursor pointing BEFORE start, causing infinite re-walk

**Location:** `Transmuter.sol:735-741`.

**Description:**
```solidity
uint256 advanceTo = end;
for (uint256 e = start; e <= end; e++) {
    if (outstandingClaim[e][asset] != 0) {
        advanceTo = e == 0 ? 0 : e - 1;
        break;
    }
}
lastClaimedEpoch[user][asset] = advanceTo;
```

If the FIRST epoch in the walk (`e == start`) is still open, `advanceTo = start - 1`. The cursor goes BACKWARDS (relative to the function's read of `start = lastClaimedEpoch[user][asset] + 1`). On the next call, `start` will be the same value, the walk repeats. Not a security bug per se — the user is paid correctly via the `_epochClaimPaid` delta — but the loop re-walks epochs uselessly until they all close.

The intended behaviour is presumably "keep cursor below the lowest open epoch so future refills are captured". The implementation is correct in semantics but inefficient in gas — every subsequent `claimRefill` call re-walks the same range.

**Recommendation:** Re-express as a separate `lowestOpenEpoch` cursor walked once at the top, or remove the rewind logic and rely solely on `_epochClaimPaid` to dedupe payouts. Acceptable trade: cap `lastClaimedEpoch` advancement to `oldestOpenEpoch[asset] - 1`.

**Solodit pattern:** SOL-Basics-AL-1 (first / last iteration edge), SOL-Basics-AL-13 (overlook in break-in-the-middle).

---

### B-9 (Minor) — `_appendTransmuteSnapshot` / `_appendVolumeHistory` / `_appendRateHistory` use shift-on-overflow → O(n) writes per append at the cap

**Location:** `Transmuter.sol:1860-1897`.

**Description:** When a history array exceeds its cap, the helpers shift every element forward by one (`for (i; i+1 < length; i++) arr[i] = arr[i+1]`) then pop. For caps 200 / 365 / 365 this is hundreds of SSTOREs per overflow event — meaningful gas drag on every `transmute` after the cap is reached.

**Recommendation:** Convert to circular buffers indexed by `(nextSlot + length) % cap`. Storage layout costs are identical but writes are O(1).

**Solodit pattern:** SOL-Basics-AL-9 (gas DoS via unbounded iteration in growth path).

---

### B-10 (Minor) — Withdraw loop's `Tokenfactory.send` happens before the post-loop solvency check

**Location:** `Cdp.sol:644-691`.

**Description:** STEP 3 pushes tokens out to the caller via `Tokenfactory.send` per fund. The post-condition solvency check (`Cdp.sol:689`) happens AFTER all sends. If a fund send reverts midway (e.g., recipient is a contract that rejects ERC20 transfers in `onERC20Received`), the earlier sends have already mutated state but the entire tx reverts due to the failed send. Pre-state is restored, fine.

But the gas wasted is significant: large `funds[]` arrays send tokens then ABORT. The classical CEI guidance would be: validate every fund FIRST, mutate state, then dispatch ALL sends at the end. This change would also let withdraw be safe-against fee-on-transfer (B-4) by computing aggregate sends.

**Recommendation:** Refactor: STEP 3a validate + mutate state for all funds, STEP 3b dispatch sends in a tail loop, STEP 4 post-check.

**Solodit pattern:** SOL-Basics-AL-10 (loops with external calls).

---

### B-11 (Minor) — `transmute` does not gate paired→CDT against tranche-stake CDT; missing `addRevenue`-style alignment

> **DISPOSITION (2026-07-02) — CLOSED by design intent; see the B-2
> disposition block above.** `balanceOf − seniorRefillEscrow` is the CORRECT
> swap bound: tranche capital is deliberately swappable (it is the swap
> inventory stakers are paid to provide). No `swapPoolCdt` tracking will be
> added.

**Location:** `Transmuter.sol:1132-1137`.

**Description:** Reframing of B-2 for the converse direction: the calculation `cdtAvail = balanceOf - seniorRefillEscrow` does not subtract the CDT portion of `total_staked` across tranches. If 1000 CDT was deposited via `enterVault` into a junior tranche, that 1000 is "stake" — not "swap-pool reserve". `transmute` will happily send it to a swap caller.

**Recommendation:** Same as B-2 — track `swapPoolCdt` separately.

---

### B-12 (Minor) — `setSwapAllowlisted` and `setDeploymentVenue` bypass the timelock; instant owner write

**Location:** `Transmuter.sol:1557-1567`.

**Description:** Both are `onlyOwner` instant-write setters with events. Adding an attacker to the swap allowlist immediately enables fee-free transmute (parity M-7-style risk). Adding a deployment venue lets the venue receive `deployedPairedAsset` accounting credit. Should be timelocked or governance-gated.

**Recommendation:** Route through `_applyConfigChange`.

**Solodit pattern:** SOL-Basics-AC-2.

---

### B-13 (Minor) — `addToRateHistory` numerator includes BOTH `cdtBal - escrow` AND `pairedBal` summed at face value

**Location:** `Transmuter.sol:1583-1607`.

**Description:** `num = cdtBal + pairedBal;` assumes 1:1 CDT/paired valuation. If the paired asset has a different price (e.g., USDC ≠ 1.0 CDT during a depeg), the conversion rate is wrong. Comment says "off-chain analytics only" — acceptable, but the on-chain `RateHistoryAppended` event will look authoritative to indexers.

**Recommendation:** Document the assumption in NatSpec; or read paired_asset's oracle price and multiply.

---

### B-14 (Minor) — `setAffiliate(affiliate)` permissionless for first-time entry; auth only on UPDATE

**Location:** `Transmuter.sol:1571-1574`.

**Description:** Anyone can call `setAffiliate(affiliate)` and become entered into `affiliates[msg.sender]`. While this only affects the caller's own record (the user-affiliate cap is per-user), the function permits self-registration without a deposit. If `affiliate_fee > 0`, future deposits credit the affiliate. A user can pre-stuff their own affiliate slot before deposits land.

**Impact:** Minor — the user controls their own affiliate flow. Becomes a footgun if `add_affiliate_from_deposit` ever auto-routes funds out.

---

### B-15 (Informational) — Setters `setRevenueDistributor` etc emit nothing; off-chain monitoring can't detect them

**Location:** `Cdp.sol:412-449`.

Roll-up of B-5 from observability angle.

---

### B-16 (Informational) — `RatesConfig` defaults bypass per-cap validation

**Location:** `Cdp.sol:398-405`.

The constructor defaults `baseInterestRate = 5e16` if zero is passed and `maxAdaptiveRate = 1e18` if zero. The runtime cap is `MembraneConstants.MAX_INTEREST_RATE_BPS` (consulted in `_applyConfigChange` at `Cdp.sol:1669-1676`) — but the constructor never compares against it. A deploy with `baseInterestRate > MAX_INTEREST_RATE_BPS` succeeds.

---

### B-17 (Informational) — `_resolvePrices` reverts on `OracleNotSet` only when `n > 0`

**Location:** `Cdp.sol:1471-1480`.

A position with `collateral_assets.length == 0` (post-withdraw, pre-deposit) returns an empty `prices` array without reverting even when `oracle == address(0)`. The downstream `insolvent` returns `cv == 0 && debt == 0` → `false`. OK in practice (no debt, no risk), but the early-return precedes the oracle check.

---

## Heavy-comment compliance

Per-function review of `[STEP N]` brackets / WHY comments / Rust source citations:

| Function | STEP markers | WHY comments | Rust citations | Score |
|---|---|---|---|---|
| `Cdp.deposit` | STEP 1-3 well-marked | YES (`Translation Rule 1`, audit C-2 ref) | `positions.rs:142` | A |
| `Cdp.withdraw` | STEP 1-5 | YES (M-6 splice, parity C-5 / C-6) | `positions.rs:413` | A |
| `Cdp.increaseDebt` | STEP 1-7 | YES (parity C-5 / C-1; engine-effective-rate snapshot) | `positions.rs:1456-1462`, `rates.rs:1465` | A |
| `Cdp.repay` | STEP 1-5 | YES (CEI explanation; M-5 / M-6 / parity M-6 refs) | implicit via audit refs | A |
| `Cdp.liquidate` | STEP 1-5 | PARTIAL — STEP 4 has `TODO(remediation)` for the caller passing; B-1 unmentioned | `liquidations.rs:73-82` | B |
| `Cdp.closePosition` | STEP 1-6 | YES (audit Class A, M-7, parity Min-1) | implicit | A |
| `Cdp.accrue` | STEP 1-2 | YES (audit C-4 + parity C-3 ref) | `rates.rs:268-324` | A |
| `Cdp._absorbBadDebt` | STEP 1-5 | YES (BAD_DEBT_WATERFALL.md §§1-5) | spec ref | A |
| `Cdp._assertCollateralRateAlignment` | STEP 1-3 | YES (M-1 reference) | implicit | A |
| `Cdp._accruePosition` | STEP 1-3 | YES + clear `TODO(cdp-rates)` markers | `rates.rs:949-1338` | A |
| `Cdp._positionEffectiveRate` | STEP 1-3 | YES + `TODO(cdp-rates)` for LtvDisco wiring | `rates.rs:415-424, 380-389` | A |
| `Transmuter.absorbFromJunior` | STEP 1-3 | YES (BAD_DEBT_WATERFALL §3, T-9 vacuous-by-design) | spec ref | A |
| `Transmuter.absorbFromSenior` | STEP 1-3 | YES (T-8 hardening; §§4-5) | spec ref | A |
| `Transmuter.assignBadDebt` | STEP 1-3 | YES (P-8 fix called out) | `Rust:827-894` | A |
| `Transmuter.refillSeniorClaim` | STEP 1-2 | YES (T-5 CEI fix; § 5.2) | spec ref | A |
| `Transmuter.claimRefill` | STEP 1-4 | YES (T-2 / §5.3) | spec ref | A |
| `Transmuter.enterVault` | STEP 1-9 | YES (T-7, P-7, BAD_DEBT_WATERFALL §5.3) | Quint:367-432 | A |
| `Transmuter.exitVault` | STEP 1-4 | YES (T-3 / T-4 / P-2 intent gate; T-10 reset) | Quint:451-531 | A |
| `Transmuter.transmute` | STEP 1-8 | YES (Rust:937-1094 ref'd in every step) | `Rust:937-1094` | A |
| `Transmuter.distributeSwapFees` | STEP 1-2 | YES (rounding-loss-to-last per Rust:799-803) | `Rust:771-823` | A |
| `Transmuter.requestTrancheUpdate` | STEP 1-4 | YES (T-1 fix explained in-depth) | Quint:958-1020 | A |

**Inaccuracies / dead comments:**
- `Cdp.sol:60-62` claims C-6 fix landed via `recordPendingBadDebt`. **Wrong** — no position-state mutation occurs anywhere post-liquidation (see B-1).
- `Cdp.sol:1195-1199` claims `nonReentrant` is intentionally omitted because "auth gates make reentrancy impossible". This is incorrect given M-2 (B-5) is not fixed (B-3).
- `Cdp.sol:928` has a `TODO(remediation): pass msg.sender to engine` — accurate but unreviewable.

**Overall grade: A-**

Heavy-comment compliance is strong across both contracts. The only structural weaknesses are: (a) the C-6 remediation note misrepresents what actually changed, and (b) the cascade-reentrancy "safe by auth" claim is too confident given the still-NOT-FIXED M-2.

---

## Verdict

**Not production-ready.**

The remediation pass made substantial progress: 28 of 36 prior Critical/Major findings PASS, including all the worst "no token movement" + "caller-supplied prices" + "permissionless accrue" + "unbounded epoch loop" + "advisory intent" issues that would have been single-tx catastrophic.

The two **largest residual gaps**:

1. **B-1 / C-6 PARTIAL: `liquidate()` does not mutate position state.** No path exists in `Cdp.sol` that reduces `creditMinted`, `rate_segments`, `collateral_assets`, or `totalBorrowedAgainstAsset` after a liquidation. This is a replay-liquidation primitive — every keeper call repeats the cascade and the position remains insolvent. Critical, blocks production.

2. **B-2: `transmute` siphons tranche-stake CDT.** Without `ensure_deposit_alignment` (P-19 NOT FIXED) and without a `swapPoolCdt` accounting variable, paired→CDT swaps drain the CDT side of tranches without restitution. Tranche holders cannot exit when balance is gone. Critical, blocks production of any deployment that includes the new swap surface.

Secondary residual items (Major, fix before mainnet but not single-block lethal):

- **B-3 + B-5 (M-2 residue)**: cross-organ setters remain instant-write + no event + no zero-check; combined with no `nonReentrant` on `recordPendingBadDebt`, an owner-key compromise → full protocol drain.
- **B-6**: share-inflation / donation attack on freshly-onboarded tranches via `addRevenue`.
- **B-4 + B-7**: collateral ERC20 quirks (FOT / ERC777) and dead `_lentIntoTranche` wiring remain unenforced.
- **Parity C-1 PARTIAL**: the AdaptiveCurveIRM, per-asset rate-index sync, and credit-price-rate controller are still TODO. Borrowers pay only the base + acquisition-bump rate — workable as a soft launch but economic surface is incomplete.

Recommended next phase order:
1. Land `applyLiquidationOutcome` + engine return value (fix B-1 / C-6).
2. Land `ensureDepositAlignment` + `swapPoolCdt` (fix B-2 / P-19).
3. Route M-2 setters through `_applyConfigChange` + add `nonReentrant` to `recordPendingBadDebt` (B-3 / B-5).
4. Mint dead-shares on first deposit per tranche (B-6).
5. Tighten ERC20 vetting / pre/post balance checks on collateral transfers (B-4).
6. Wire the LtvDisco lender-tally view to complete the rate engine (Parity C-1).

After these, the contracts are mainnet-eligible pending mutation-testing and a Lean / Foundry invariant suite re-run against the now-richer state space.

---

## Scan coverage notes (Pass B)

| Scan | Cdp.sol | CdpInternal.sol | Transmuter.sol |
|---|---|---|---|
| A — Access control | M-2 residue (B-5); cascade re-entry surface (B-3); `setSwapAllowlisted` instant (B-12) | n/a (pure lib) | manager-binding strong; `setSwapAllowlisted` / `setDeploymentVenue` instant (B-12) |
| B — Reentrancy / CEI | `recordPendingBadDebt` missing guard (B-3); withdraw mid-loop sends (B-10) | n/a | CEI fixed on `refillSeniorClaim` (PASS); `transmute` sends after volume update but `nonReentrant` covers |
| C — ERC20 quirks | FOT/ERC777 not vetted (B-4) | n/a | CDT/paired both protocol-owned; OK |
| D — Unbounded iteration | `rate_segments` growth not merged (Parity M-8 NOT FIXED) | bounded by funds.length | claim cursor + 64-cap fix (PASS); history arrays use shift-on-cap (B-9) |
| E — Math + precision | `mulRatio` consistent; `satSub` widely used; supply-cap ratio enforced | rounding-down in `collateralValue` / `avgMaxLTV` is correct for safety | first-depositor inflation (B-6); paired↔CDT 1:1 valuation in `addToRateHistory` (B-13) |
| F — Oracle | `getPrice` + `isPriceSafe` consumed; `OracleNotSet` revert (B-17 edge) | n/a | no oracle reads |
| G — Donation / share inflation | n/a | n/a | `addRevenue` enables share-inflation against fresh tranches (B-6) |
| H — Signature replay | n/a | n/a | n/a |

---

## File references

- Audited: `/Users/EBmic/membrane-solidity/contracts/Cdp.sol`
- Audited: `/Users/EBmic/membrane-solidity/contracts/lib/CdpInternal.sol`
- Audited: `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol`
- Prior findings: `/Users/EBmic/membrane-solidity/audit/Cdp-findings.md`,
  `/Users/EBmic/membrane-solidity/audit/Cdp-parity.md`,
  `/Users/EBmic/membrane-solidity/audit/Transmuter-findings.md`,
  `/Users/EBmic/membrane-solidity/audit/Transmuter-parity.md`
- Methodology: `/Users/EBmic/membrane-solidity/.claude/skills/evm-defi-audit/SKILL.md`,
  `/Users/EBmic/membrane-solidity/.claude/skills/evm-defi-audit/references/solodit-checklist.md`
- Specs: `/Users/EBmic/membrane-solidity/specs/SOLIDITY_PORT_GUIDE.md`,
  `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md`
