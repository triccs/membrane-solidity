# Fixed-Rate Borrowing

### Term-locked debt at a rate premium — borrow certainty as a product

**Status:** Retired by ruling — owner-approved 2026-08-17, executed on
`feat/remove-fixed-rate`. Unlike the acquisition window, the *code is gone*:
`contracts/lib/CdpFixedRate.sol` and the four `test/Stream3/CdpFixedRate*.t.sol`
suites were deleted, and `Cdp.sol` was reshaped around the surviving
variable + peg paths. The implementation lives in git history, not the tree.
Provenance: `specs/SOLIDITY_PORT_GUIDE.md` (PORT ADJUDICATION — fixed-rate
removal).

---

## 1. The problem it solves

A borrower who is running a carry or a term liability wants to know their
interest cost for a fixed horizon, not ride a variable adaptive rate that can
move against them mid-position. Fixed-rate borrowing sells that certainty: you
lock a rate for 1, 3, or 6 months, and in exchange you pay a premium over the
prevailing variable rate. The protocol earns the premium; the borrower buys
predictability. It is the CDP-side analogue of a fixed-term money-market
instrument.

## 2. How it works

A borrow was partitioned by a `DebtSplit` across four buckets — `variable`,
`oneM`, `threeM`, `sixM` (and a parallel peg-pool set) — supplied to a 5-arg
`increaseDebt(id, asset, amount, pegDebt, split)` overload.

- **The premium was a multiplier on the current weighted adaptive rate**, fixed
  at segment creation:

  | Bucket | Multiplier | Source |
  | --- | --- | --- |
  | 1-month | **1.1×** | Rust `positions.rs:2976-2986` |
  | 3-month | **1.3×** | Rust `positions.rs:2976-2986` |
  | 6-month | **1.7×** | Rust `positions.rs:2976-2986` |

  `rate = multiplier × collateralWeightedRate`, clamped to the max-rate ceiling;
  end-time = `now + months × 30 days` (`CdpFixedRate.recalculateFixedRate`).

- **Each fixed segment carried a `FixedRate { rate, end{ endTime, rollover,
  durationMonths } }`** on the `RateSegment` struct; `endTime == 0` was the
  variable sentinel. Accrual used the locked rate until expiry.

- **At expiry** (`checkAndHandleFixedRateExpiration`, run inside the accrual
  loop): if `rollover == true`, recompute the rate against the fresh weighted
  rate and extend the end-time; if `false`, flip the segment to variable
  (amount preserved) and decrement the bucket counter.

- **The aggregate cap (Solidity divergence).** Rust capped each duration bucket
  independently at 100% of debt. The Solidity port collapsed that to ONE
  basket-wide ceiling — `totalCap = 20%` of total debt, summed across all three
  durations AND both the regular and peg pools — enforced at `increaseDebt` by
  `fixedRateAggregateCapHolds`, reverting `FixedRateCapExceeded`. Bucket
  counters (`Cdp.fixedRateCaps`) were kept in lockstep with per-segment amounts
  by `applyDeltaToCaps`, and a per-position post-op check
  (`_assertFixedRateLedgerAlignment`, revert `FixedRateLedgerMismatch`) guarded
  the ledger.

## 3. Evidence

It was fully built and green before removal:

- Library `contracts/lib/CdpFixedRate.sol` — 561 lines.
- Four suites: `test/Stream3/CdpFixedRate.t.sol`,
  `CdpFixedRateIntegration.t.sol`, `CdpFixedRateProperty.t.sol`,
  `CdpFixedRateSymbolic.t.sol`.
- An anvil end-to-end driver (`test/anvil/CdpFixedRatePegDebt.s.sol`) exercising
  split borrows, accrual, cap breach, and the peg path.
- Cdp.sol H2/H3/H4 regressions asserting the per-position segment cap, early-
  repay cap release, and basket-wide (not per-position) cap enforcement.

The full suite was **3235 → 3155 passing** across the removal (80 tests
retired with the four suites + three fixed-rate Cdp.t.sol regressions; 0
failures). Cdp runtime bytecode fell **50,177 → 45,251 B (−4,926)**.

## 4. Known defect it takes with it — read before reviving

**The rollover path never re-checked the aggregate cap.** The 20% ceiling was
an *entry-only* gate: `fixedRateAggregateCapHolds` ran on `increaseDebt`, but
the rollover branch (old `CdpFixedRate.sol:325-337`, pre-removal) recomputed the
rate and extended the end-time **without** re-testing the cap. Because the cap
is a *fraction of total debt*, the denominator drifts as other positions repay
or get liquidated — so a fixed cohort that was admitted at 20% could, after the
book shrank around it, roll over into a share well above 20% with no gate ever
firing. This is structurally the same bug class as Aave's paid-bounty
`swapBorrowRateMode` cap bypass (a mode switch that re-entered a capped state
without re-checking the cap). Any revival MUST re-run the aggregate-cap
predicate on every rollover, not only at entry.

## 5. Why it is not live

Four reasons, in order of weight:

1. **Demand isn't there.** Fixed-rate borrowing has never exceeded ~5% of
   on-chain borrow demand. Notional — the flagship fixed-rate protocol —
   collapsed from ~$975M to ~$55M TVL; Term Finance sits around ~$14M; on
   Morpho's Midnight fixed-rate markets **66% of loans are ≤1 month**, i.e.
   even the users who opt in barely term out. The feature serves a sliver.
2. **The v2 model makes rate certainty moot.** The deployment-vault design
   targets **zero-interest borrows** funded by vault-skim revenue. When the
   borrow rate is zero, there is no variable-rate risk to hedge and nothing for
   a fixed-rate premium to price — the product it sells has no buyer.
3. **CDT doesn't need to own the venue.** External fixed-term markets
   (Notional, Term, Pendle-style) can list CDT and manufacture fixed exposure
   on top of the variable primitive. Owning the fixed-rate machinery in-protocol
   duplicates that at the cost of Cdp.sol size and audit surface.
4. **EIP-170.** Cdp, LtvDisco, and Transmuter all exceed the 24,576-byte
   runtime limit. Deleting the fixed-rate machinery is a −4,926 B down-payment
   on that launch blocker (see `membrane-launch-campaign`).

## 6. Revival conditions

Bring this back only if:

1. **Demand materializes** — a specific, measured cohort of CDT borrowers wants
   term-locked rates and the variable primitive plus external markets
   demonstrably fail to serve them. (2)'s zero-interest model would have to have
   changed for this to even be coherent.
2. **The rollover cap-bypass (§4) is fixed** — the aggregate-cap predicate runs
   on every rollover, not just entry.
3. **Capacity is bounded by lender-side term structure, not a flat 20%.** The
   original single basket-wide cap was a blunt guess. Anchor it instead in the
   two frameworks that actually govern term liquidity:
   - **SEC Rule 2a-7** (money-market fund liquidity floors): ≥25% daily-liquid
     and ≥50% weekly-liquid assets. Fixed-term borrows are the *illiquid* leg;
     their share is bounded by the daily/weekly-liquid floor the protocol must
     keep to honor variable-rate and redemption withdrawals.
   - **Basel NSFR / Available Stable Funding logic**: term-locked *lender*
     capital raises fixed-rate capacity roughly 1:1. Fixed borrowing should be
     funded by matched-tenor stable funding, not by liquid deposits that can
     leave.
   Concretely, nest the cap: **6-month ≤ 5%**, **3+6-month ≤ 12%**, **total
   fixed ≤ 20%** — sub-caps that fall out of the liquid-floor math rather than a
   single flat ceiling.

If (1) does not hold, do not revive it. The demand data is the thesis;
everything else is engineering.

## 7. Artifacts

| Artifact | Path (at removal SHA — recover from git history) |
| --- | --- |
| Implementation | `contracts/lib/CdpFixedRate.sol` (561 lines) — deleted |
| Struct field | `CdpInternal.RateSegment.fixedRate` — deleted |
| CDP surface | `Cdp.fixedRateCaps`, `fixedRateCapsView()`, the 5-arg `increaseDebt(...,DebtSplit)` overload, `FixedRateCapExceeded` / `FixedRateLedgerMismatch` / `PegDebtMutualExclusion` — deleted |
| Unit / property / symbolic tests | `test/Stream3/CdpFixedRate*.t.sol` (4 suites) — deleted |
| Anvil driver | `test/anvil/CdpFixedRatePegDebt.s.sol` — replaced by `CdpPegDebt.s.sol` (variable + peg only) |
| Removal ruling + rationale | `specs/SOLIDITY_PORT_GUIDE.md` (PORT ADJUDICATION — fixed-rate removal, 2026-08-17) |
| Spec rewrite | `specs/verbose/01-credit-core.md` §7.8 (now "Peg-debt (variable-rate)") |
| Rollover cap-bypass analogue | Aave `swapBorrowRateMode` cap-bypass (paid bounty) |
