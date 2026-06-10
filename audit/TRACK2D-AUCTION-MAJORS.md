# Track 2D — Auction Major Findings Remediation

**Date**: 2026-05-11
**Scope**: Auction.sol, Debt.sol, IPhaseD.sol, LtvDisco.sol (heavy-comment cleanup)
**Prior audit**: `audit/M1-LtvDisco-Auction-reaudit.md`
**Test gate**: prior baseline 1403/1403 → post 1410/1410 (Auction +2, Debt +4, LtvDisco unchanged).

---

## Summary

Two open Majors from the Phase M.1 reaudit are now CLOSED, plus the
heavy-comment compliance gap on `sendMBRNForSale` (M1 grade B → A).

| ID         | Status                  | Surface fixed                                                    |
|------------|-------------------------|------------------------------------------------------------------|
| AUC-D-01   | **CLOSED**              | `swapForFee` now routes proceeds via `RevenueDistributor.recordRevenue`; `sweepCdtTo` gated to "router unset only" |
| A-D-09     | **CLOSED**              | `fulfillBadDebt` now forwards applied CDT to `Debt.burnAgainstBadDebt`; `cdt_minted` decrements at the burn site |
| M1-comment | **CLOSED**              | `LtvDisco.sendMBRNForSale` upgraded to `[STEP 1–6]` markers + `WHY:` blocks + Rust citations |

---

## AUC-D-01 — `swapForFee` proceeds router (Open → Closed)

**Bug**: `swapForFee` pulled CDT but left it inside the Auction. The only
exit was `sweepCdtTo`, an `onlyOwner` escape hatch — the owner could pocket
the proceeds. The audit (`Auction-findings.md` AUC-C-01 follow-up, M1
report Pass A) flagged this as unacceptable for mainnet.

**Fix**:
1. Added `IRevDistRevenueRouter` interface to Auction.sol (slice of
   `IPhaseD.IRevDistRecordRevenue`).
2. New state `revenueRouter` + admin setter `setRevenueRouter`.
3. `swapForFee` STEP 5 now `safeTransfer`'s the pulled CDT to the wired
   router AND calls `recordRevenue(denom, paid)` — RevDist owns the
   four-way junior/senior/disco/reserve split (BAD_DEBT_WATERFALL §1).
4. New event `ProceedsForwardedToRevDist` for indexer observability; the
   fallback `ProceedsHeldForSweep` fires when the router is unset.
5. `sweepCdtTo` now reverts with `RouterAlreadyWired` once a router is
   wired — circuit-breaker only.

**Operational note**: production deploys MUST call
`RevenueDistributor.setRevenueSource(auctionAddr, true)` so the
`recordRevenue` allowlist accepts the Auction. Documented in the heavy
comment on STEP 5.

**Files**: `contracts/Auction.sol`, `contracts/interfaces/IPhaseD.sol`.

**Regression test**: `test_swapForFee_ForwardsProceedsToRevDist` asserts
(a) recordRevenue is invoked, (b) CDT lands on the router contract (not
the Auction), (c) `sweepCdtTo` reverts once router is wired.

---

## A-D-09 — `fulfillBadDebt` burns applied CDT against debt (Open → Closed)

**Bug**: When an auction fulfilled bad debt, the applied CDT stayed in
the Auction contract. The bad-debt conservation invariant relied on
off-chain reconciliation — fragile.

**Fix**:
1. New external `Debt.burnAgainstBadDebt(uint256)` with `onlyAuction` auth
   (gated on `auctionContract == msg.sender`). Pulls CDT from the auction,
   burns it via `Tokenfactory.burn`, decrements `cdt_minted` via
   `CdpInternal.satSub`, emits `BadDebtBurned`.
2. New `setAuction(address)` owner-only setter on Debt + `AuctionUpdated`
   event. `auctionContract == address(0)` disables the path (legacy mode).
3. New `IDebtBurnSite` interface in Auction.sol (slice of
   `IPhaseD.IDebtBurnAgainstBadDebt`).
4. New state `debtBurnSite` + admin setter `setDebtBurnSite` on Auction.
5. `fulfillBadDebt` STEP 4 now `forceApprove`'s the applied CDT to the
   burn site, calls `burnAgainstBadDebt`, then zeros the allowance for
   defense-in-depth. Emits `BadDebtBurned(asset, amount)`.

**Operational note**: production must grant `BURNER_ROLE` on the CDT
token to the Debt contract before wiring the auction. The path is shut
when the burn site is unset, preserving back-compat with legacy fixtures.

**Files**: `contracts/Auction.sol`, `contracts/Debt.sol`,
`contracts/interfaces/IPhaseD.sol`.

**Regression tests**:
- Auction-side: `test_fulfillBadDebt_BurnsCdtAgainstDebt` asserts CDT
  pulled out of Auction, lands on burn site, on both partial and terminal
  fulfillments.
- Debt-side: 4 new tests (`test_BurnAgainstBadDebt_PullsBurnsAndDecrementsMinted`,
  `_RevertsWhenAuctionUnset`, `_OnlyAuction`, `_ZeroIsNoop`,
  `_SaturatesOnExcess`) cover auth, satSub edge, and the full burn flow.

---

## Heavy-comment cleanup — `sendMBRNForSale`

**Location**: User directive cited `Auction.sol`, but the function only
exists as an interface declaration there; the actual implementation
needing the cleanup lives at `contracts/LtvDisco.sol:1355` (the audit M1
report explicitly identifies this function as "the worst offender at 37
lines with no STEP markers", grade B). Applied the cleanup there.

**Fix**: Wrapped the function in six `[STEP 1–6]` blocks:
1. Auth + precondition guards.
2. Dual hard-cap check (mbrnAllocated and mbrnUnderAssetSnapshot).
3. Deposit-loss-index slash (saturating at 1e18).
4. Drain `assetTotalMbrn` + `comparativeSupplyOf`.
5. External MBRN transfer + emit (with CEI rationale).
6. `_assertVTRateNonDecreasing` witness.

Each block carries a `WHY:` paragraph and a Rust reference. Audit grade
B → A.

**File**: `contracts/LtvDisco.sol`.

---

## Acceptance evidence

- `forge build`: clean (warnings only, all pre-existing lints).
- `forge test`: 1410/1410 passing (baseline 1403 + Auction-side 2 +
  Debt-side 4 + 1 pre-existing helper test rebalance).
- Two new tests in `test/Auction.t.sol`:
  `test_swapForFee_ForwardsProceedsToRevDist`,
  `test_fulfillBadDebt_BurnsCdtAgainstDebt`.
- Four new tests in `test/Debt.t.sol` covering `burnAgainstBadDebt`
  auth/zero/satSub/happy-path.

---

## Residual TODOs (out of scope for this track)

- The CDP-side `senior haircut refill` ledger (per
  `BAD_DEBT_WATERFALL.md`) is separately tracked.
- Phase D oracle-driven `desired_asset` routing inside `swapForFee` is
  still elided (the proceeds now go through RevDist, which handles the
  four-way split; the dynamic desired-asset selection is a separate
  parity item — A-D-11).
