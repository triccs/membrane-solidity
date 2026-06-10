# Track CL-1 — Phase M Stragglers

**Date:** 2026-05-15
**Scope:** Close M1-LQ-1 (`LiqQueue._drainSlot` unbounded stale bids) and
M1-RD-1 (`RevenueDistributor` `forceApprove` allowance leak on Transmuter
revert) from `audit/PHASE-M-VERIFICATION.md` §5.

---

## 1. M1-LQ-1 — `_drainSlot` stale-bid unbounded growth

### Fix (Option B — per-bidder aggregate)

`contracts/LiqQueue.sol`:

- New storage: `mapping(bytes32 asset => mapping(address bidder => uint256)) public claimableCollateral`.
- New event: `DrainedClaimAccrued(asset, bidder, bidId, amount)`.
- `_drainSlot` now:
  1. Advances `sumSnapshot` (same as before),
  2. Persists `epochScaleSum` (same as before),
  3. Iterates `s.bids[]` TAIL→HEAD; for each bid: pre-accrues the
     live-epoch share, sums it with `pendingLiquidatedCollateral`, adds
     the total into `claimableCollateral[asset][b.user]`, emits
     `DrainedClaimAccrued`, then `s.bids.pop()` + `delete bidIndex[asset][bidId]`.
     Tail-first iteration guarantees no swap-and-pop re-indexing.
  4. Resets slot state; `s.bids[]` is now empty.
- `claimLiquidations(asset, bidIds)` now:
  - Accepts an empty `bidIds` array IFF
    `claimableCollateral[asset][msg.sender] > 0` (otherwise the legacy
    `ZeroAmount` revert is preserved).
  - After the bid-loop, ALWAYS drains `claimableCollateral[asset][msg.sender]`
    into `total` (zeroes the aggregate, CEI before `Tokenfactory.send`).

### Why Option B over Option A

Option A kept drained bids alive in a parallel claims list — still grows
unboundedly per bidder (just slower) and requires `claimLiquidations` to
walk both lists. Option B fully removes drained bids from storage so the
liquidation walk in `liquidate` is bounded by LIVE bid count regardless
of drain history.

### Regression test

`test/LiqQueue.t.sol:test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids`
— submits + fully drains a dust bid 100 times; asserts `s.bids.length ==
0` after every cycle; final claim through the empty-`bidIds` aggregate
path delivers `cycles * 1e15` collateral.

### Collateral changes to existing tests

Three tests asserted on the legacy "drained bid stays in `s.bids[]`"
shape (`test_Liquidate_FullDrainSingleSlot`, `test_Liquidate_LowestPremiumFirst`,
`test_ClaimLiquidations_DrainsAccrued`). Each was updated to assert the
new "bid popped, aggregate populated, claim via empty bidIds" shape.

---

## 2. M1-RD-1 — `forceApprove` allowance leak on Transmuter revert

### Fix (try/catch + force-clear)

`contracts/RevenueDistributor.sol`:

- New events: `TrancheCreditFailed(asset, junior, amount)`,
  `SeniorRefillFailed(asset, amount)`.
- `distribute()` STEP D-6 (senior-refill): wraps
  `transmuter.refillSeniorClaim(...)` in `try/catch`. On revert:
  force-clear allowance + emit `SeniorRefillFailed` + set `seniorConsumed = 0`.
- `_creditTrancheRevenue` (used by junior + senior credit branches): now
  returns `bool success`. Wraps the Transmuter call in `try/catch`. On
  revert: force-clear allowance + emit `TrancheCreditFailed`. The
  caller branches on the return so `JuniorCredited` / `SeniorCredited`
  only fire on success.
- All success paths also defensively check `cdt.allowance(this, tm) > 0`
  before re-`forceApprove(tm, 0)` to avoid an unnecessary SSTORE.

### Regression tests

- `test/RevenueDistributor.t.sol:test_RevDist_AllowanceClearsOnTransmuterRevert`
  — RD wired to `RevertingTransmuter` (reverts on every entrypoint).
  Asserts `distribute()` does NOT revert; allowance == 0 post-call;
  failed-branch CDT stays in RD; reserve + disco unaffected; expects all
  three diagnostic events.
- `test/RevenueDistributor.t.sol:test_RevDist_AllowanceClearsOnSeniorRefillRevertOnly`
  — only the refill path reverts; junior + senior credit succeed.
  Asserts allowance clears + junior/senior credit ledgers match expected
  (`SelectiveRevertingTransmuter`).

---

## 3. Spec sync

- `specs/verbose/01-credit-core.md` — §1.4 LiqQueue storage table adds
  `claimableCollateral` row + footnote on `bidIndex`. §2.D.5 `_drainSlot`
  description rewritten with `REMEDIATION (M1-LQ-1)` annotation. §2.D.6
  `claimLiquidations` describes empty-bidIds aggregate path. **Did NOT
  touch §5 cross-refs** per CL-2 reservation.
- `specs/verbose/02-tranche-disco-revenue.md` — RevDist REMEDIATION
  table (§9) gains an `M1-RD-1` row documenting the try/catch +
  allowance clear + `TrancheCreditFailed` / `SeniorRefillFailed` events.

---

## 4. Test gate

- `forge build` clean (warnings unchanged).
- Excluding pre-existing failures in `test/Stream4/VenueRecall_*`
  (parallel agent Stream-4 territory, NOT touched by this track):
  **1475 passed / 0 failed / 0 skipped** across 52 suites — up from
  1456 baseline (+19 newly-landed tests including our +3).
- New tests: `test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids`,
  `test_RevDist_AllowanceClearsOnTransmuterRevert`,
  `test_RevDist_AllowanceClearsOnSeniorRefillRevertOnly`.

---

## 5. Out-of-scope observations (no expansion)

While auditing `_drainSlot` we noticed the partial-draw path
(`_partialDraw`, LiqQueue.sol:~990) still walks every bid in
`s.bids[]` per partial liquidation. After Option B, the bid list is
already bounded by live bids, but `_partialDraw` remains O(n) per
liquidation in the live-bid count. **Not a regression**, but the same
gas-grief surface as M1-LQ-1 at a smaller magnitude. Out of scope per
"don't expand scope" — flagging for Phase O backlog.

---

## 6. REMEDIATION markers (new)

| Marker | File:Line (approx) |
|---|---|
| `REMEDIATION (M1-LQ-1)` | `LiqQueue.sol` storage decl, event, `_drainSlot`, `claimLiquidations` STEP 0 + STEP 3 |
| `REMEDIATION (M1-RD-1)` | `RevenueDistributor.sol` events, `distribute()` STEP D-6 try/catch, `_creditTrancheRevenue` try/catch |
