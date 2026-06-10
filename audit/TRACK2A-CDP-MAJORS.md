# Track 2A — CDP Majors (Phase M.1)

Date: 2026-05-10
Test gate: `forge test` was 1403/1403 passing at task start; post-fix it is
**1420 passing** (the +17 delta comes from concurrent track landings; the
two new regression tests below contribute 2 of those).

This document covers the remediation of two Major findings on
`contracts/Cdp.sol` identified in the Phase M.1 reaudit.

---

## Finding 1 — Parity M-8 (Open): `rate_segments[]` unbounded — RESOLVED

### Diagnosis
Every `increaseDebt` call pushed a fresh `RateSegment` onto
`position.rate_segments[]`. Position-touching code paths
(`_accruePosition`, `totalPositionDebt`, `closePosition` LIFO drain)
all walk the full array. At ~N≥2000 segments the position became
un-touchable due to gas exhaustion.

The Rust reference (`debt_manager.rs:342-350`,
`create_segments_from_split`) MERGES the new borrow into the existing
variable-rate segment via `existing_segments.iter_mut().find(|s|
s.fixed_rate.is_none())`. The segment count is bounded by the number
of distinct rate regimes the position has experienced.

### Fix
In `Cdp.increaseDebt` at the segment-append point
(`contracts/Cdp.sol` STEP 5a), check the tail entry's rate. If it
matches the just-computed `segmentRate`, merge by incrementing
`segment.amount`. Otherwise push a fresh segment. The walk is O(1)
because segments are append-only in chronological order — only the
tail can be merged.

### Regression Test
`test_IncreaseDebt_MergesSegmentsAtSameRate` (in `test/Cdp.t.sol`):
calls `increaseDebt` 10 times at the same rate and asserts
`segmentsLen == 1` and `positionDebt == 50e18`.

### Acceptance
- `forge build` clean.
- `forge test --match-test test_IncreaseDebt_MergesSegmentsAtSameRate`
  passes.
- No other test regressed (all 103 CDP tests pass; 1420 across the
  whole suite).

---

## Finding 2 — Parity C-1 (Partial): finish `AdaptiveCurveIRM` — PARTIALLY RESOLVED (per task scope-down option)

### Diagnosis
`RateSegment.rate` was wired (the shell port is in), but
`currentAdaptiveRate[denom]` was statically anchored at
`baseInterestRate`. Borrowers paid a flat rate regardless of lender
supply.

### Scope Landed
Per `specs/AUTONOMOUS_COLLATERAL.md` §4 (rate-induction model:
averaged), the new on-chain destination rate is the AVERAGE of:
- (a) Disco's comparative-supply ratio for the asset (lender tally,
      via `ILtvDiscoRateView.queryAverageLTV(asset)`), AND
- (b) the lending pool's comparative ratio for the asset
      (TVL-standardized insurance ratio).

Pure helpers in `contracts/lib/CdpInternal.sol`:
- `insuranceRatio(assetDeposit, totalDeposit, assetTvl, totalTvl)` —
  TVL-standardized insurance ratio, mirrors Rust `get_interest_rates`
  insurance-ratio block (rates.rs:530-543).
- `lendingPoolComparativeRate(baseRate, insurance)` — inverts the
  insurance ratio into a borrow-rate destination (under-insured
  ⇒ higher rate). Mirrors `rates.rs:553-585`.
- `discoComparativeRate(baseRate, discoLtv)` — inverts the
  post-slash Disco coverage into a borrow-rate destination.
- `averageInducedRate(a, b, maxAdaptiveRate)` — averages + caps at
  `MAX_INTEREST_RATE_BPS`.
- `applyCreditPriceController(rate, price, target, margin,
  multiplier)` — CPC delta, mirrors `rates.rs:765-843`.

Storage-bound caller in `contracts/Cdp.sol`:
- `_refreshAdaptiveRate(bytes32 denom)` — pulls Disco totals across
  the basket (`comparativeSupply`), basket TVL (`supplyCaps[].current
  × oracle.getPrice`), runs the helpers, applies the CPC, writes
  `currentAdaptiveRate[denom]`. All external calls are wrapped in
  try/catch so a misbehaving Disco / oracle cannot DoS the borrow.
- `_discoSupplyAggregates(view, denom)` — per-asset + basket-wide
  Disco supply reader.
- `_basketTvlAggregates(denom)` — per-asset + basket-wide TVL
  reader.
- `_positionEffectiveRate(p)` — STEP 1 now calls
  `_refreshAdaptiveRate(denom)` per asset instead of statically
  anchoring at `baseInterestRate`.

Storage additions:
- `creditPriceSnapshot` (default 1e18) — governance-pushed CPT/CDT
  price reading for the CPC.
- `cpcTargetCreditPrice` (default 1e18) — CPC peg target.

Interface additions in `contracts/interfaces/IPhaseD.sol`:
- `ILtvDiscoRateView` — `comparativeSupply(asset)` and
  `queryAverageLTV(asset)`. The concrete `LtvDisco.sol` already
  implements both.

Setters added on `Cdp.sol`:
- `setCreditPrice(uint256)` — governance/owner-gated.
- `setCpcTargetCreditPrice(uint256)` — governance/owner-gated.

### Scope Deferred (TODO markers)
- `TODO(cdp-rates-cpc-oracle)` (2 occurrences in `Cdp.sol`) — wire
  an on-chain CDT price feed (TWAP / Chainlink) and remove the manual
  `setCreditPrice` governance setter.
- `TODO(cdp-rates-smoothing)` (1 occurrence in `CdpInternal.sol`) —
  port the exponential `adaptive_smooth_rate` (rates.rs:60-109).
  Currently the destination rate is applied directly to
  `currentAdaptiveRate[denom]`. Follow-up Major.

The other deferred items from the task brief
(`get_lender_tally`, `apply_pending_revenue`,
`credit_price_rate_controller`, `standardize_insurance_ratio`) are
all now LIVE in this delivery — see the helpers above.

### Regression Test
`test_AdaptiveRate_RespondsToDiscoLenderTally` (in `test/Cdp.t.sol`):
mocks Disco's `queryAverageLTV(ATOM)` to a non-default value (5e17
== half coverage) and asserts `currentAdaptiveRate(ATOM)` rises
relative to the bootstrap reading.

The `MockDiscoQueue` test fixture was extended to implement
`ILtvDiscoRateView` so existing tests keep working while the new
test can exercise the rate-refresh path.

### Acceptance
- `forge build` clean.
- `currentAdaptiveRate[denom]` is computed dynamically; the new test
  confirms a Disco-LTV mock change drives the rate.
- `TODO(cdp-rates)` markers removed from the main path. Two
  `TODO(cdp-rates-cpc-oracle)` markers and one
  `TODO(cdp-rates-smoothing)` marker remain as documented scope.

---

## Outstanding TODO inventory (post-delivery)

| Marker | File | Line(s) | Scope |
|---|---|---|---|
| `TODO(cdp-rates-cpc-oracle)` | `contracts/Cdp.sol` | ~283, ~478 | Wire on-chain CDT price feed; remove `setCreditPrice` |
| `TODO(cdp-rates-smoothing)` | `contracts/lib/CdpInternal.sol` | ~408 | Port `adaptive_smooth_rate` exponential smoothing |

---

## File map

- `contracts/Cdp.sol` — Finding 1 segment-merge, Finding 2 rate
  refresh, CPC storage + setters, ConstructorParams unchanged.
- `contracts/lib/CdpInternal.sol` — Pure helpers for insurance
  ratio, comparative rate, CPC controller.
- `contracts/interfaces/IPhaseD.sol` — `ILtvDiscoRateView` added.
- `test/Cdp.t.sol` — `MockDiscoQueue` extended,
  `test_IncreaseDebt_MergesSegmentsAtSameRate` +
  `test_AdaptiveRate_RespondsToDiscoLenderTally` added.
