# Stream5 — LiqQueue Rust product-stress port

> Date: 2026-05-17
> Scope: `test/LiqQueue.t.sol`, `specs/verbose/01-credit-core.md`,
> `foundry.toml`, `audit/STREAM5-LIQQUEUE-RUST-PARITY.md`.
> Test gate: 1519 → 1529 passing.

## 1. Goal

Port the Rust `product_stress_tests.rs`
(`contracts/liq-queue/src/testing/product_stress_tests.rs`,
membrane-core) to Solidity regression tests. The Rust suite exercises
the Liquity-style product / sum / scale arithmetic over 100 iterations
of `(submitBid → liquidate)` across 8 regimes, asserting that the
aggregate recovered collateral drifts from physical collateral consumed
by less than the Rust TOLERANCE of `0.00001` (0.001 %). Two additional
high-scale regimes (1 000 and 10 000 iterations) extend coverage past
the Rust ceiling to prove the Stream5 compute-on-read flow is O(1) at
production scale.

## 2. Rust → Solidity mapping

| Rust (`product_stress_tests.rs`) | Solidity (`test/LiqQueue.t.sol`) |
|---|---|
| `simulate_bids_with_2_liq_amounts` (l.145) | `_simulateBidsWith2LiqAmounts` (internal helper) |
| `instantiate_and_whitelist` (l.125) | inline inside the helper — fresh `LiqQueue` ctor + `initialize` + `addQueue` per regime |
| Rust `bid_threshold = 1e13` (l.140) | Solidity `MAX_BID_THRESHOLD = 1e7` (LiqQueue.sol:100) — lazy promotion via `_processWaitingBids` (LQ-D-03) bridges the gap |
| `BidsByUser` paginated read (l.230-261) | Direct enumeration of `bidId 1..currentBidId-1` + `claimableCollateral[asset][bidder]` aggregate |
| `total_claimed`, `total_liquidated` | Same names, same arithmetic |
| `TOLERANCE = "0.00001"` (l.13) | `toleranceWad = 1e13` (1e18 wad) |

## 3. Tests added (10)

### 3.1 Rust-mirror (8 regimes, 100 iters each)

| Test | Bid (CDT) | Asset price wad | liq1 | liq2 | Rust src line |
|---|---|---|---|---|---|
| `test_StressRegime1_1MBids_20Price_TightAlt` | 1e12 | 20e18 | 49 999 999 999 | 49 999 999 990 | 23-32 |
| `test_StressRegime2_10Bids_20Price_TightFlat` | 1e7 | 20e18 | 499 999 | 499 999 | 34-44 |
| `test_StressRegime3_1MBids_10kPrice_HighFlat` | 1e12 | 10 000e18 | 99 999 999 | 99 999 999 | 47-58 |
| `test_StressRegime4_10kBids_10kPrice_HighFlat` | 10 001 000 000 | 10 000e18 | 1 000 000 | 1 000 000 | 60-70 |
| `test_StressRegime5_1MBids_50Price_TwoScaleAlt` | 1e12 | 50e18 | 19 999 999 999 | 19 900 000 000 | 74-84 |
| `test_StressRegime6_100Bids_50Price_TwoScaleAlt` | 1e8 | 50e18 | 1 999 999 | 1 900 000 | 86-96 |
| `test_StressRegime7_100kBids_100Price_TightFlat` | 1e11 | 100e18 | 999 999 999 | 999 999 999 | 99-109 |
| `test_StressRegime8_100kBids_lowPrice_VeryTight` | 1e11 | 1e17 | 999 999 999 900 | 999 999 999 999 | 112-122 |

Asset price mapping: `Decimal::percent(N)` → wad `N × 1e16`. Bid amounts
and liquidation amounts are passed through verbatim (raw integers, 6-dec
parity with the Rust mock setup).

### 3.2 Solidity-port-only scale-up (2 regimes)

| Test | Iters | Bid (CDT) | Asset price wad | Per-call gas |
|---|---|---|---|---|
| `test_StressMega_1000Iters_1MBids_TightAlt` | 1 000 | 1e12 | 20e18 | ≤ 600 k |
| `test_StressUltra_10000Iters_1MBids_TightAlt` | 10 000 | 1e12 | 20e18 | ≤ 600 k |

Both regimes use the regime-1 tight-alt profile so they are directly
comparable to the 100-iter Rust source. The per-call gas assertion
inside the helper (`assertLt(gUsed, 600_000)`) is the canonical O(1)
proof — at 10 000 live bids, each `liquidate(...)` call still completes
under the 600 k bound. A regression to the prior eager-walk
implementation (O(N) in bid count) would breach the bound at ~100 bids.

## 4. Precision results

All 10 regimes pass the 0.001 % drift assertion (`(totalLiquidated −
totalClaimed) × 1e18 / totalLiquidated < 1e13`). No tolerance loosening
was required.

| Test | Gas (cumulative) | Wall (≈) |
|---|---|---|
| `test_StressRegime1_1MBids_20Price_TightAlt` | 33.2M | 31 ms (suite-amortised) |
| `test_StressRegime2_10Bids_20Price_TightFlat` | 32.2M | 31 ms |
| `test_StressRegime3_1MBids_10kPrice_HighFlat` | 32.8M | 31 ms |
| `test_StressRegime4_10kBids_10kPrice_HighFlat` | 30.8M | 31 ms |
| `test_StressRegime5_1MBids_50Price_TwoScaleAlt` | 28.5M | 31 ms |
| `test_StressRegime6_100Bids_50Price_TwoScaleAlt` | 28.8M | 31 ms |
| `test_StressRegime7_100kBids_100Price_TightFlat` | 33.0M | 31 ms |
| `test_StressRegime8_100kBids_lowPrice_VeryTight` | 33.3M | 31 ms |
| `test_StressMega_1000Iters_1MBids_TightAlt` | 295M | 161 ms |
| `test_StressUltra_10000Iters_1MBids_TightAlt` | 2.9 G | 1.69 s |

## 5. Implementation notes

### 5.1 Single helper, fresh queue per regime

`_simulateBidsWith2LiqAmounts(iterations, assetPriceWad, bidAmount,
liqAmount1, liqAmount2, toleranceWad, measureGas)` mirrors the Rust
signature and is the single entry point. It:

1. Deploys a fresh `LiqQueue` with `maximumWaitingBids = iterations +
   4` and `minimumBid = 1`.
2. Mints + approves CDT to `ALICE` (single-bidder regime, mirrors Rust
   `owner0000`).
3. Deploys a fresh collateral ERC20 and pre-funds the queue with
   `(iterations + 1) × max(liq1, liq2) × 2` units (covers every
   iteration's `sentAmount` with refund headroom for the residue path).
4. Registers the queue at `qs.MAX_BID_THRESHOLD()` (the maximum
   allowed by LiqQueue.sol:100).
5. Loops `iterations` times: `submitBid` then `liquidate` with
   alternating `liq1` / `liq2`.
6. Sums `totalClaimed` across all bid ids (via `pendingCollateral`)
   plus the per-bidder `claimableCollateral` aggregate.
7. Asserts `totalClaimed ≤ totalLiquidated` and the 0.001 % drift bound.

### 5.2 Bid threshold quirk

The Rust source uses `bid_threshold = 1e13` so every bid lands active.
The Solidity port caps `MAX_BID_THRESHOLD = 1e7` per LiqQueue.sol:100
(port note: the bound was lifted from the Quint spec where amounts are
unitless integers). For regimes 1, 3, 4, 5, 7, 8 the per-iteration bid
exceeds 1e7 and lands waiting. The lazy promotion path
(`_processWaitingBids`, LQ-D-03) at the head of each subsequent
`liquidate` activates it before the slot walk consumes — by induction
the active-bid trajectory matches the Rust version with the higher
threshold.

This was verified empirically by tracing iteration N:

- After iter N-1's partial draw, slot residue is tiny (~1 wei).
- New iter N submits B (large) → lands waiting.
- Iter N's `liquidate` head fires `_processWaitingBids`: `s.totalBidAmount
  (tiny) <= q.bidThreshold (1e7)` → `capacityAvailable == true` →
  promotion fires, B becomes active.
- Slot walk consumes the now-active B.

### 5.3 Foundry config change

`foundry.toml` adds `block_gas_limit = 9999999999999` to the default
profile. The 10 000-iter ultra regime executes ~2.9 G cumulative gas
which exceeds the Foundry default (~1 G). The bump is a cap-lift; no
existing test was at the boundary and behaviour for the other 1 528
tests is unchanged. The genuine O(1) proof remains the in-test
`assertLt(gUsed, 600_000)` per-call bound.

## 6. Hard constraints honoured

- [x] `forge build` clean.
- [x] `forge test` 1529 passing (1519 baseline + 10 new stress tests).
- [x] All 8 Rust regimes ported with the original `liq_amount` /
      `bid_amount` / `asset_price` constants intact.
- [x] 2 additional regimes (1 000 + 10 000) prove O(1) at production
      scale.
- [x] All regimes pass the 0.001 % precision assertion; no tolerance
      loosening required.
- [x] No modifications to `contracts/*.sol`. Stream5 production code
      remains stable.
- [x] Modifications limited to: `test/LiqQueue.t.sol`,
      `specs/verbose/01-credit-core.md`, `foundry.toml`,
      `audit/STREAM5-LIQQUEUE-RUST-PARITY.md`, this report.

## 7. Follow-ups

None. The Stream5 compute-on-read flow has been validated end-to-end
at every scale from 100 to 10 000 iterations with sub-0.001 % drift.
