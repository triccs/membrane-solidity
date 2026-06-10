# Stream5 — LiqQueue Rust-parity (CL-5 + LQ-D-12 closure)

> Date: 2026-05-17
> Scope: `contracts/LiqQueue.sol`, `test/LiqQueue.t.sol`,
> `test/invariants/LiqQueueInvariants.t.sol`, `specs/verbose/01-credit-core.md`
> Test gate: 1514 → 1519 passing (no regressions; five new tests).

## 1. Goal

Port the Rust `liq-queue` contract's compute-on-read flow to the
Solidity port. Closes two backlog items deferred in CL-5 /
PHASE-N1:

1. **CL-5**: `_partialDraw` was O(N) — it walked `s.bids[]` to rewrite
   every bid's `amount`. At 1000+ live bids this was ~1M+ gas per
   partial draw.
2. **LQ-D-12 (partial)**: cross-epoch / cross-scale claim recovery
   used the simplified "drain pre-accrues + cross-epoch returns 0"
   path. The full Liquity two-portion formula was never wired.

Both items had a single fix surface — porting the audited Rust
`bid.rs` implementation faithfully.

## 2. Rust → Solidity mapping

| Rust (`contracts/liq-queue/src/bid.rs`) | Solidity (`contracts/LiqQueue.sol`) |
|---|---|
| `execute_pool_liquidation` (591-680) — O(1) slot update | `_partialDraw` (1048-end) — now O(1). |
| `store_epoch_scale_sum` (651-658) | `epochScaleSum[_epochScaleKey(...)] = s.sumSnapshot` (in `_partialDraw` STEP 3 and `_drainSlot` STEP 1). |
| Scale-bump branch (672-680): `new_product < 1e9` ⇒ scale++ + re-scale | `_partialDraw` STEP 4 else-branch: `if (newProduct < SCALE_FACTOR) { s.currentScale += 1; scaledOld = s.productSnapshot * SCALE_FACTOR; newProduct = mulDiv(scaledOld, remaining, total); }` |
| Pool emptied branch (662-667) — P=1, S=0, scale=0, epoch++ | `_partialDraw` STEP 4 if-branch + `_drainSlot` STEP 3. Defensive port: canonical `liquidate(...)` wrapper routes full-empty to `_drainSlot`; the `_partialDraw` branch is symmetry-only. |
| `calculate_remaining_bid` (862-913) — live principal | `_calculateRemainingBid(Bid memory b, PremiumSlot storage s) → (remaining, residue)`. Same-scale path = `mulDiv(b.amount, P_now, P_snap)`; scale_diff==1 divides by `SCALE_FACTOR`; epoch_diff > 0 → 0. |
| `calculate_liquidated_collateral` (779-834) — two-portion math | `_calculateLiquidatedCollateral(asset, premium, Bid memory b, PremiumSlot storage s) → (liquidated, residue)`. Reads `epochScaleSum[(asset, premium, bid.epoch, bid.scale)]` for first portion; `epochScaleSum[(..., bid.scale + 1)]` for second portion; divides second portion by `SCALE_FACTOR`. |
| Same-(epoch,scale) short-circuit | First branch of `_calculateLiquidatedCollateral`: when the bid's `(epoch, scale)` equals the slot's, `referenceSum = s.sumSnapshot` directly — avoids the map lookup. Matches Rust where the just-written `EPOCH_SCALE_SUM` would resolve to the same value. |
| `claim_liquidations` write block (554-566) | `_accrueBid(b, asset, premium, s)`: writes `b.amount = remaining`, `b.productSnapshot = s.productSnapshot`, etc.; adds `liquidated` to `b.pendingLiquidatedCollateral`. |
| `EPOCH_SCALE_SUM` (state.rs:12) | `mapping(bytes32 => uint256) public epochScaleSum`; key = `keccak256(asset, premium, epoch, scale)`. |

## 3. Semantic decisions

### 3.a Bid struct: no `initialAmount` field

Rust does NOT have a separate "initial at submission" field on `Bid`;
`bid.amount` IS the snapshot-time principal, which is rewritten at
claim/retract time by `store_bid(... amount: remaining_bid ...)` (Rust
bid.rs:554-566). The Solidity port mirrors this exactly: `b.amount`
means "live principal at the time of the bid's last snapshot." Right
after `submitBid` this equals the user's deposit; after a partial draw
it is STALE until `_accrueBid` settles it at the next claim / retract.

This minimises test churn — the existing
`test_Liquidate_PartialDrawAdvancesSnapshots` test still asserts
`slot.total == 100_000` and `prod == 5e17` correctly (the slot
authoritative total is the only thing that's authoritative for live
supply).

### 3.b `s.totalBidAmount` is the source-of-truth supply

Per Rust `bid.rs:647`, `_partialDraw` sets
`s.totalBidAmount = total - cdtToConsume` directly — not via summing
each bid's `amount`. The slot's authoritative live supply diverges
from `sum(b.amount)` after a partial draw, and that's intentional.

### 3.c Invariant test update

`invariant_total_bid_amount_matches_active_sum` previously asserted
`slot.total == sum(b.amount)`. Under the Rust-parity port, the
right-hand side is stale post-partial-draw. The invariant is updated
to assert `slot.total >= sum(getActiveBidLive(...))` with the gap
bounded by `nb` (each per-bid floor-rounding contributes at most 1
wei). This is the live equivalent and it composes with floor-only
Solidity arithmetic.

### 3.d `getActiveBidLive` view added

A new public view `getActiveBidLive(asset, premium, idx) → uint256`
returns the live principal computed on read. The existing
`getActiveBid` view continues to return the raw bid record (so
downstream tests that inspect `b.user`, `b.id`, `b.waitEnd`, etc. are
unaffected); only callers that need the live principal switch to the
new view.

### 3.e `pendingCollateral` view updated

Previously: `b.pendingLiquidatedCollateral + _accrualDelta(b, s)`
(same-epoch only). Now: `b.pendingLiquidatedCollateral +
_calculateLiquidatedCollateral(asset, premium, b, s).liquidated`,
which handles cross-epoch + cross-scale reads via the two-portion
formula.

### 3.f Floor-on-floor product clamp

Rust's Decimal256 uses higher internal precision than Solidity's
fixed-point integers, so the Rust scale-bump never produces a zero
product. The Solidity port's `mulDiv` floors at each step, so
pathological inputs can collapse the re-scaled product to 0. We clamp
at 1 (`if (newProduct == 0) newProduct = 1;`) inside the scale-bump
branch only — this keeps the division in `_calculateRemainingBid`
well-defined. Cited deviation; documented in `_partialDraw` NatSpec.

## 4. Test delta (1514 → 1519)

### New tests (5)

| Test | Pins |
|---|---|
| `test_PartialDraw_O1_NoIterationCost` | Gas of partial draw at N=5 vs N=100 bids stays within 200k delta. Confirms O(1) flow. |
| `test_PartialDraw_LiveAmountsMatchEagerScaling` | After 30% then 50% partial draws, `getActiveBidLive` returns the expected scaled principal. `getActiveBid().amount` STAYS at the snapshot principal (verifies the Rust model). |
| `test_LQ_D_12_TwoPortionClaim_AcrossEpoch` | Drain → epoch++; bidder claims via aggregate path; full pre-drain pending recovered. Two-portion math operational across epoch. |
| `test_LQ_D_12_ScaleBumpDuringPartialDraw` | Single near-empty partial draw pushes `newProduct` below `SCALE_FACTOR (1e9)`; `currentScale` bumps to 1; post-bump product is correct; `pendingCollateral` is non-zero (collateral survived the scale boundary). |
| `test_PartialDraw_EpochAdvanceOnFullEmpty` | `liquidate(...)` with `maxAmount == slotTotal` triggers `_drainSlot` → P=1, S=0, epoch=1, scale=0. Verifies the Rust pool-emptied branch (bid.rs:662-667). |

### Updated tests (1)

| Test | Change |
|---|---|
| `invariant_total_bid_amount_matches_active_sum` (in `test/invariants/LiqQueueInvariants.t.sol`) | Switched to compute-on-read via `getActiveBidLive`. Asserts `slot.total >= sum(live)` with gap bounded by `nb`. |

### No-op test impact

All 64 pre-existing LiqQueue unit tests, the 26 LiqQueue invariant
tests, and the broader Solidity suite (LiquidationEngine, Cdp, etc.)
continue to pass unchanged. In particular, the existing
`test_Liquidate_PartialDrawAdvancesSnapshots` assertions
(`total == 100_000`, `prod == 5e17`, `sum == 5e30`) remain correct
under the new model — they were always asserting on the slot
snapshots, not on per-bid `b.amount`.

## 5. Storage layout impact

The Solidity contract already had `epochScaleSum` declared (it was
written by the prior `_drainSlot` but never read meaningfully). The
Stream5 port begins WRITING it from `_partialDraw` as well (every
consumption now records the closing sum) and READING it from
`_calculateLiquidatedCollateral`. **No new storage slots**; the
mapping was already in place.

## 6. Deviations from Rust

| Deviation | Justification |
|---|---|
| Floor-on-floor product clamp at 1 inside the scale-bump branch | Solidity `mulDiv` floors at every step; Rust `Decimal256` has higher internal precision and never zeroes. Clamping keeps the divisor in `_calculateRemainingBid` non-zero. Cited inline. |
| `_calculateRemainingBid` returns `(remaining, 0)` instead of `(remaining, residue)` | Rust's residue accumulates `Decimal256-to-integer` truncation; Solidity already does integer math with floor rounding at every mulDiv. The residue is always 0 in the port; the tuple signature is kept for source-readable parity with `bid.rs:888-890`. |
| Same-(epoch,scale) short-circuit in `_calculateLiquidatedCollateral` | Optimisation; Rust would do the map lookup and find the same value. Cited inline. |
| `_partialDraw` still owns the pool-emptied branch as a defensive port | Rust's `execute_pool_liquidation` handles both partial and full-empty in one function. The Solidity port routes full-empty through `_drainSlot` from the `liquidate(...)` wrapper (to keep the per-bidder aggregate / pop logic in one place), but the `_partialDraw` pool-emptied branch is preserved for callers that hand `cdtToConsume == slotTotal` directly. |

## 7. Backlog markers removed

- `_partialDraw` NatSpec block: removed the `REMEDIATION (CL-5 / Phase
  O backlog)` paragraph + the `REMEDIATION TODO (LQ-D-06)` paragraph
  (both flagged the previous eager-walk implementation).
- `_accrualDelta` / `_accrualDeltaWithEpoch` helpers: deleted; replaced
  by `_calculateRemainingBid` + `_calculateLiquidatedCollateral`.
- `specs/verbose/01-credit-core.md` §5 LiqQueue.sol table: `CL-5 /
  Phase O backlog` and `LQ-D-12 (partial)` rows updated from
  "DEFERRED" / "(partial)" to "CLOSED (Stream5)" with the matching
  regression test names.
- §8 open follow-ups: removed the `LQ-D-12 (partial)` bullet; updated
  the LQ-D-06 bullet to "CLOSED" with the scale-bump description.
- §9 verification obligations: V-LQ-09 / V-LQ-11 updated to match
  the new structural properties; three new IDs (V-LQ-19, V-LQ-20,
  V-LQ-21) cover the scale-bump + compute-on-read paths.

## 8. Hard constraints honoured

- [x] `forge build` clean.
- [x] `forge test` ≥ 1519 passing (1514 base + 5 new).
- [x] `_partialDraw` body no longer iterates `s.bids[]`.
- [x] `epochScaleSum` storage live + read by `_calculateLiquidatedCollateral`.
- [x] Backlog REMEDIATION markers removed from `_partialDraw`.
- [x] CL-1's M1-LQ-1 per-bidder aggregate preserved in `_drainSlot`.
- [x] Touched only `contracts/LiqQueue.sol`, `test/LiqQueue.t.sol`,
      `test/invariants/LiqQueueInvariants.t.sol`,
      `specs/verbose/01-credit-core.md`, and this report.

## 9. Follow-ups

None outstanding for the LiqQueue Rust-parity flow. The wider
"long-lived slot precision rot" question (LQ-D-06) is now fully
addressed by the scale-bump + two-portion path.

## 10. Stress test addendum (1519 → 1529)

> Date: 2026-05-17
> Scope: `test/LiqQueue.t.sol` (10 new stress tests),
> `specs/verbose/01-credit-core.md` (LiqQueue §1.4 addendum + V-LQ-22/23/24),
> `foundry.toml` (block_gas_limit bump for the 10k ultra regime),
> `audit/STREAM5-STRESS-PORT.md` (this addendum's standalone report).
> Test gate: 1519 → 1529 passing.

The Rust `liq-queue` test crate ships a product-stress suite
(`contracts/liq-queue/src/testing/product_stress_tests.rs`) that
exercises the Liquity-style product / sum / scale arithmetic over 100
iterations of `(submitBid → liquidate)` across 8 regimes, asserting
that the aggregate recovered collateral drifts from physical
collateral consumed by less than the Rust TOLERANCE of `0.00001`
(0.001 %). The Solidity port reproduces every regime verbatim, plus
two additional regimes (1 000 and 10 000 iterations) that extend
coverage past the Rust ceiling to confirm the Stream5 compute-on-read
flow is genuinely O(1) at production scale.

### 10.1 New tests

| Test | Iters | Bid (CDT) | Price | Liq pattern | Per-call gas |
|---|---|---|---|---|---|
| `test_StressRegime1_1MBids_20Price_TightAlt` | 100 | 1e12 | 20.00 | tight alt | n/a |
| `test_StressRegime2_10Bids_20Price_TightFlat` | 100 | 1e7 | 20.00 | tight flat | n/a |
| `test_StressRegime3_1MBids_10kPrice_HighFlat` | 100 | 1e12 | 10 000.00 | high flat | n/a |
| `test_StressRegime4_10kBids_10kPrice_HighFlat` | 100 | 10 001 USD | 10 000.00 | high flat | n/a |
| `test_StressRegime5_1MBids_50Price_TwoScaleAlt` | 100 | 1e12 | 50.00 | two-scale alt | n/a |
| `test_StressRegime6_100Bids_50Price_TwoScaleAlt` | 100 | 1e8 | 50.00 | two-scale alt | n/a |
| `test_StressRegime7_100kBids_100Price_TightFlat` | 100 | 1e11 | 100.00 | tight flat | n/a |
| `test_StressRegime8_100kBids_lowPrice_VeryTight` | 100 | 1e11 | 0.10 | very tight | n/a |
| `test_StressMega_1000Iters_1MBids_TightAlt` | 1 000 | 1e12 | 20.00 | tight alt | ≤ 600 k |
| `test_StressUltra_10000Iters_1MBids_TightAlt` | 10 000 | 1e12 | 20.00 | tight alt | ≤ 600 k |

All 10 regimes pass the 0.001 % drift bound. The 8 Rust-mirror regimes
use the same `liq_amount_1` / `liq_amount_2` constants and asset
prices as the Rust source.

### 10.2 Implementation notes

- All stress tests share a single helper `_simulateBidsWith2LiqAmounts`
  that mirrors the Rust `simulate_bids_with_2_liq_amounts` signature
  (line 145 of the Rust source). It deploys a fresh `LiqQueue` per
  regime so the slot starts from a known-clean state, registers a
  fresh collateral ERC20, pre-funds the queue with enough collateral
  to cover the regime's cumulative `sentAmount`, and mints CDT to the
  bidder.
- Bid threshold: the Solidity contract caps `MAX_BID_THRESHOLD = 1e7`,
  vs the Rust test's `1e13`. The Solidity helper uses the maximum
  allowed threshold (1e7); for regimes where the bid exceeds that, the
  bid lands waiting and the lazy promotion path (LQ-D-03,
  `_processWaitingBids`) at the head of each `liquidate(...)` walk
  activates it before consumption. By induction the active-bid
  trajectory matches the Rust version.
- `maximumWaitingBids` is set to `iterations + 4` so the per-iteration
  one-bid-in-flight always fits.
- Per-call `liquidate` gas is asserted ≤ 600 k inside the mega/ultra
  helper. The bound is far below where an O(N) regression would land
  (~1 M+ at 100 bids, per the prior eager-walk profile). At 10 000
  active bids the per-call gas is still O(1) — the assertion holds at
  every iteration. The actual O(1) proof is per-call gas; the
  `block_gas_limit` lift only accommodates the cumulative wall budget.

### 10.3 Foundry config change

`foundry.toml` adds `block_gas_limit = 9999999999999` to the default
profile. The 10 000-iter regime executes ~2.9e9 cumulative gas which
exceeds the prior Foundry default (~1e9). The bump is a cap-lift, not
a behaviour change; no existing test was at the boundary, and the
in-test `assertLt(gUsed, 600_000)` per-call bound preserves the
genuine O(1) proof.

### 10.4 Spec sync

- `specs/verbose/01-credit-core.md` §1.4 LiqQueue: added a stress-test
  coverage section listing all 10 regimes + the bid-threshold quirk
  note.
- Three new V-LQ obligations:
  - **V-LQ-22**: precision drift bound — `< 0.001 %` across any regime.
  - **V-LQ-23**: per-call gas bounded by an O(1) constant in active bid
    count (≤ 600 k at bid counts up to 10 000).
  - **V-LQ-24**: `totalClaimed ≤ totalLiquidated` — floor-only mulDiv
    forbids over-allocation.

### 10.5 Hard constraints honoured

- [x] `forge build` clean.
- [x] `forge test` 1529 passing (1519 baseline + 10 new stress tests).
- [x] All 8 Rust regimes ported with the Rust constants intact.
- [x] 2 additional regimes (1 000 + 10 000) prove O(1) at production scale.
- [x] All regimes pass the 0.001 % precision assertion (no tolerance
      loosening required).
- [x] Touched only `test/LiqQueue.t.sol`,
      `specs/verbose/01-credit-core.md`, `foundry.toml`,
      `audit/STREAM5-LIQQUEUE-RUST-PARITY.md`, and the standalone
      `audit/STREAM5-STRESS-PORT.md`.
- [x] No `contracts/*.sol` changes (Stream5 production code remains
      stable).
