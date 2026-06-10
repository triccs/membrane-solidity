# Track CL-5 — `_partialDraw` optimization + 3 LiqQueue tests

**Date:** 2026-05-15
**Scope:** Close the three named-but-missing CL-4 follow-ups in
`specs/verbose/01-credit-core.md` §5 LiqQueue and dispose of the
`_partialDraw` walk optimization carried over from CL-1.

---

## 1. Gate

- `forge build`: clean (lint notes only — `asm-keccak256`, unrelated).
- `forge test`: **1514 passed / 0 failed / 0 skipped** across 59 suites
  (1511 prior + 3 new).
- `forge test --match-contract LiqQueueTest`: 69 passing (66 prior + 3 new).

---

## 2. CL-5 tests added (3 / 3)

| §5 row | Spec marker | Test | Mechanic exercised |
|---|---|---|---|
| 1143 | LQ-D-01 / Finding #1 | `test_DrainSlot_PreservesPending` | After a full drain, `claimableCollateral[asset][bidder]` carries the pre-drain pending; `claimLiquidations` empty-`bidIds` path returns exactly that. `s.bids[]` popped, `bidIndex` cleared. |
| 1145 | LQ-D-03 | `test_WaitingBids_PromoteOnLiquidate` | Negative branch: slot total > threshold AND `waitEnd > block.timestamp` → no promotion. Positive branch: `vm.warp(waitEnd + 1)` triggers the `waitElapsed` predicate inside `_processWaitingBids` at the head of `liquidate`. Asserts `waitEnd == 0`, `waiting == false`, principal preserved, `totalBidAmount` updated. |
| 1148 | LQ-D-08 / Finding #16 | `test_SubmitBid_RejectsBelowMinimum` | `submitBid(asset, premium, 999, …)` reverts `BidTooSmall(999, 1000)`; boundary 1_000 succeeds; large 999_999 succeeds; existing `ZeroAmount` gate still fires on 0. |

Each test cites the §5 row in a header comment so a future audit can
trace the row → test mapping at-a-glance.

### Test gotchas surfaced

`test_WaitingBids_PromoteOnLiquidate` v1 placed both branches' supply
in slot 2; the ascending-walk in `liquidate(...)` consumed slot-1
active fill BEFORE reaching slot 2, drifting `s.totalBidAmount` by the
tiny consumption budget. Final form: separate supply at premium 0 so
slot-0 absorbs the budget and slot-1 stays untouched, while
`_processWaitingBids` still runs across every premium (STEP 3 walks
`for p in 0..=maxPremium`).

`fitsActive` predicate is `slot.total + amount < threshold + minBid`,
not `≤`. To force the negative branch (slot above threshold), the
active fill needs to push slot total ABOVE `bidThreshold`. With
`bidThreshold=5_000_000` and `minimumBid=1_000`, the maximum first-bid
that lands active is 5_000_999 — that puts slot total
strictly greater than threshold so `capacityAvailable` evaluates false
in `_processWaitingBids`.

---

## 3. `_partialDraw` optimization — DEFERRED

### Cost / benefit analysis

Post-M1-LQ-1 (CL-1), `_drainSlot` pops drained bids → `s.bids[]` is
bounded by LIVE bid count. The unbounded-growth attack surface is
already closed. `_partialDraw` still walks `s.bids[]` O(num_active),
but no longer O(num_drained_ever_observed). Per the CL-1 report §5
("Out-of-scope observations"), this is "a non-regression, smaller-
magnitude variant of the M1-LQ-1 gas-grief surface" — already flagged
for Phase O.

### Refactor surface

The Liquity-style "compute principal on read" pattern requires:
1. Add `Bid.initialAmount` (or repurpose `amount` as "initial-at-
   submission") and store P/S snapshots as-is.
2. Compute live principal at read time: `amount * P_now /
   P_snapshot` (Liquity `_getCompoundedDepositFromSnapshots`).
3. Update `_partialDraw` STEP 3 to `s.totalBidAmount = total *
   remaining / total` (O(1)).
4. Update every reader of `b.amount`:
   - `retractBid` (3 sites: available, b.amount -=, b.amount == 0)
   - `_accrualDelta` view + mutating variants (2 sites)
   - `pendingCollateral` view
   - `_drainSlot` pre-accrue loop (uses `_accrualDelta` → `b.amount`)
   - `_processWaitingBids` promotion path (mem.amount → totalBidAmount)
   - `submitBid` (s.totalBidAmount += bidAmount)
   - `getActiveBid` view (ABI change: returns initialAmount, not live)
5. Per-bid accrual delta math changes: gain = `initialAmount * (S_now -
   S_snapshot) / 1e18` (Liquity unit) rather than `amount * sumDelta
   / productSnapshot`.

That's **11 read/write sites** plus the `getActiveBid` ABI contract
plus the `inv_total_bid_amount_matches_active_sum` ghost invariant.

### Decision: defer

Per the brief's hard constraint ("If the optimization is invasive
enough to break other LiqQueue tests, prioritize keeping the test
suite green over the optimization — fall back to 'tests only' if
needed"), I chose to ship a focused 3-test pass with a clearly-
documented deferred-optimization marker rather than risk a multi-
test breakage from the math swap. Key reasons:

1. **The gas-grief surface is already closed by CL-1.** Worst-case
   per-partial-draw cost scales with LIVE bid count, which bidders
   self-manage by retracting. Drain (rare) was the unbounded path;
   partial-draw (frequent) is bounded by participation.
2. **The math swap changes the semantics of `Bid.amount`**, which the
   existing `getActiveBid` view returns as live principal — every
   integration that calls `getActiveBid` would observe the new
   meaning. ABI-level change.
3. **Test-only assertion math** in `test_Liquidate_PartialDrawAdvances
   Snapshots` and `test_ClaimLiquidations_PartialAccrual` would need
   to recompute against the new model.
4. **`_drainSlot` still walks** (tail→head, bounded). Optimizing
   `_partialDraw` to O(1) doesn't optimize the drain itself; full
   constant-time would need a parallel rewrite there.

### Marker landed

`contracts/LiqQueue.sol::_partialDraw` NatSpec gains a
`REMEDIATION (CL-5 / Phase O backlog)` block enumerating:
- the per-bid sites that need rewrite,
- the Liquity reference pattern (`_getCompoundedDepositFromSnapshots`),
- why the gas-grief surface is bounded by live bids post-CL-1,
- a tracking pointer back to this audit doc.

A second inline `REMEDIATION (CL-5 / Phase O backlog)` annotation sits
inside the STEP 3 walk so a developer who lands at the loop can find
the rationale without scrolling up.

§5 row added to `specs/verbose/01-credit-core.md` LiqQueue.sol table:
`CL-5 / Phase O backlog | _partialDraw walks O(num_active_bids) |
DEFERRED ... | n/a (deferred)`.

---

## 4. Spec sync

`specs/verbose/01-credit-core.md` §5 LiqQueue.sol table updates:
- Row 1143 (LQ-D-01): bare citation → `test_DrainSlot_PreservesPending` (CL-5).
- Row 1145 (LQ-D-03): bare citation → `test_WaitingBids_PromoteOnLiquidate` (CL-5).
- Row 1148 (LQ-D-08): bare citation → `test_SubmitBid_RejectsBelowMinimum` (CL-5).
- New row: deferred CL-5 / Phase O backlog optimization with pointer to this doc.

Per `grep -n test_DrainSlot_PreservesPending|test_WaitingBids_PromoteOn
Liquidate|test_SubmitBid_RejectsBelowMinimum`, all three citations now
resolve to existing tests.

---

## 5. REMEDIATION markers (new)

| Marker | File:Line |
|---|---|
| `REMEDIATION (CL-5 / Phase O backlog)` | `contracts/LiqQueue.sol` `_partialDraw` NatSpec + STEP 3 inline |

No source changes outside the comment annotations.

---

## 6. Hard-constraint compliance

- Files touched: `contracts/LiqQueue.sol` (comments only),
  `test/LiqQueue.t.sol` (+3 tests), `specs/verbose/01-credit-core.md`
  (4 row updates), `audit/CL5-PARTIALDRAW-AND-TESTS.md` (this file).
  No other contracts or tests.
- Optimization deferred per the "if invasive, fall back to tests only"
  clause; deferral is documented in source + spec + this report.
- All 3 CL-5 citations cleared; new test names landed.
- Test gate ≥ 1514: confirmed 1514 / 0 / 0.

**End of CL-5.**
