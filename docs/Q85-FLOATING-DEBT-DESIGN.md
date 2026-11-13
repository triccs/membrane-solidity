# Q85 — Floating debt index and the fixed-rate hook (design memo)

**Date:** 2026-11-13. **Board:** task Q85, defect R58. **Status:** design-review memo, written before the code
(change-control §5, N2; first commit of the branch). Sections 9, 10 and 11 were filled after the implementation
was measured. Finding F1 and three wording corrections were added then too.
**Base:** membrane-solidity `fix/q58-adaptive-rate-and-liqfee` @ `ec2aac0` (PR #35 head).
**Rust source of truth:** membrane-core `new-age-cdp` @ `c87c2ff`, committed code only.

**Owner rulings this memo implements**

| Ruling | Words on the board | Source |
|---|---|---|
| All debt floats | "All debt is supposed to float except fixed rates; the rate smoothing was the added predictability." | Owner 2026-11-13, register §16 "Rates" |
| R58 is a defect | A loan that keeps its draw-day rate for life is a defect. | Register §16; board R58 (2026-11-12) |
| Lender earnings on fixed debt live in the Cdp | Register G13: built into the Cdp before deploy. Six months of rate risk on lenders is not acceptable. | Owner 2026-11-12 20:19 |
| The Cdp gets the floor-loan hook | Register G12. | Owner 2026-11-12 20:19 |
| Fixed versus floating | "guarantors don't pay the difference… if fixed is ever under floating, it all goes to the normal revenue distributor; if it's ever over, the excess goes to the guarantors." | Owner 2026-11-13 |
| Smoothing bug and launch seed | Register B5. PR #35 semantics are kept unchanged. | Owner 2026-11-09 |
| Size comes last | Contract size limits are handled as the last step. Do not cut for size. | Register §16 |

No recorded ruling made the draw-day rate intentional. The search covered the register, the board (`draw-time rate`,
`draw-day`), `specs/SOLIDITY_PORT_GUIDE.md` and the 2026-08-17 removal commit. Register G13 names "the draw-time rate"
only as the option that the owner rejected.

---

## 1. Facts, read from the code

Every line number is from the commit named in the row. I read each line. None is copied from a summary or a skill.

### 1.1 Solidity today (`ec2aac0`)

| # | Fact | Where |
|---|---|---|
| S1 | A draw computes `segmentRate = _positionEffectiveRate(p)` and stores it in the debt segment. It merges into the tail segment only when the tail holds the same rate. Otherwise it pushes a new segment. More than 64 segments reverts `TooManyRateSegments`. | `contracts/Cdp.sol:1908-1921`, cap `:257` |
| S2 | Accrual charges each segment at its stored `seg.rate` for the elapsed time. Nothing re-rates a segment. | `contracts/Cdp.sol:5146-5159`, called at `:5071-5072` |
| S3 | `_positionEffectiveRate` has one caller: the draw. `_refreshAdaptiveRate` has one caller: `_positionEffectiveRate`. So the stored rate of a collateral asset moves only when some position that holds that asset draws. | `contracts/Cdp.sol:1908`, `:5201-5237`, `:5207-5209` |
| S4 | `_refreshAdaptiveRate(denom)` reads ONE destination for every denom: `IAvoidanceRateSource.avoidanceRate()`, or `ratesConfig.baseInterestRate` when no source is wired. It clamps to `[minAdaptiveRate, maxAdaptiveRate]`, smooths with `CdpInternal.adaptiveSmoothRate`, and stores the result per denom with a per-denom timestamp. | `contracts/Cdp.sol:5265-5311`; state `:605`, `:673`, `:695` |
| S5 | The per-position rate is the collateral-value-weighted mean of the per-denom rates, then `computeBorrowRate` clamps it. With no priced collateral the rate falls back to `baseInterestRate`. | `contracts/Cdp.sol:5214-5235`; `contracts/lib/CdpInternal.sol:402-420` |
| S6 | Because of S4, the per-denom rates share one destination. They differ only by when each denom was last refreshed. The weights in S5 therefore average numbers that carry no per-asset information. | consequence of S3, S4, S5 |
| S7 | Smoothing: `new = cur · exp(±k · |dest − cur| / cur · dt)`, exponent capped at 1, no overshoot, bootstrap jump when `cur == 0`, jump when `k == 0` (PR #35), no movement when `dt == 0`. Default `k = 1 / yr`. | `contracts/lib/CdpInternal.sol:536-630` |
| S8 | Launch anchor (PR #35): the first refresh after the source reports a discovered rate jumps to that rate, once per denom. | `contracts/Cdp.sol:5273-5279`, `:5295-5310` |
| S9 | A wired source that reverts makes the refresh revert. Today that can stop a draw only, because only a draw refreshes. | `contracts/Cdp.sol:5258-5264`, `:5275` |
| S10 | Peg debt and regular debt quote the same rate. They are two principal lists (`rate_segments`, `peg_rate_segments`) with one drain order: regular first, then peg. | `contracts/Cdp.sol:1891-1893`, `:1909`, `:2108-2134` |
| S11 | Accrual order: stress index delta, segment interest, carry coverage (covered debt accrues zero, measured as `min(coverage now, coverage at the last accrual)`), stress surcharge on uncovered principal, `SystemDiscounts`, then the same figure is booked on the position and on `Debt.basket.pending_revenue`. | `contracts/Cdp.sol:5051-5142`; `contracts/Debt.sol:217-222` |
| S12 | Interest is simple. Accrued interest goes to `pending_interest`. It never joins the principal. | `contracts/Cdp.sol:5131-5137`; `contracts/lib/Math.sol:93-100` |
| S13 | Cash interest is collected in `repay` and `closePosition` only, through `_collectInterestRevenue`. Liquidation and bad-debt paths drain `pending_interest` and call `settleRevenue` with no revenue forward. | `contracts/Cdp.sol:2074-2151`, `:2645-2701`, `:3906-3948`; drains `:2512-2522`, `:3251-3261`, `:3800-3810`; write-offs `:2452-2455`, `:4270-4273` |
| S14 | `Debt.basket.pending_revenue` is a ledger of uncollected interest. No economic path reads it. Only the non-negativity invariant reads it. | `contracts/Debt.sol:32`; `contracts/Cdp.sol:4677-4680`, `:4715` |
| S15 | Each stored collateral entry has `rate_index` and `peg_rate_index` fields. They are set to `1e18` at deposit and never read. They mirror the Rust index snapshot that the port did not implement. | `contracts/lib/CdpInternal.sol:38-46`; `contracts/Cdp.sol:1598-1599` |
| S16 | `contracts/lib/CdpFixedRate.sol` does not exist. Commit `2245f9e9b` (2026-08-18 01:45 UTC, "feat(cdp): remove 1/3/6-month fixed-rate borrowing; keep peg-debt", owner-approved 2026-08-17) deleted it. | GitHub commit `2245f9e9b`; `specs/SOLIDITY_PORT_GUIDE.md:274` |
| S17 | The comment at the draw cites Rust `debt_manager.rs:342-350` for the merge rule. That file is not in the committed Rust tree (R3 below). | `contracts/Cdp.sol:1900-1901` |

### 1.2 Rust (`c87c2ff`)

| # | Fact | Where |
|---|---|---|
| R1 | A variable `RateSegment` stores no rate: `{ amount, fixed_rate: Option<FixedRate> }`, and `None` means variable. A `FixedRate` is `{ rate, end { end_time, rollover, duration_months } }`. | `packages/membrane/src/types.rs:534-552` |
| R2 | Variable debt floats through cumulative per-asset indexes. `update_rate_indices` uses ONE clock (`rates.rates_last_accrued`), smooths every basket asset in the same call, then grows each asset's `rate_index` by `rate_index × rate × elapsed / year`. The peg index uses the same rates. | `contracts/cdp/src/rates.rs:345-456` (clock `:366`, `:451`; smoothing `:378-389`; index `:427-431`; peg `:438-448`) |
| R3 | A position stores the index of each collateral asset. On accrual the rate of change is `Σ ratio_i × basket_index_i / position_index_i`, with `ratio_i` the current value share. It is passed to `debt_manager::accrue_segments`. `lib.rs:19` declares `pub mod debt_manager`, but `contracts/cdp/src/debt_manager.rs` is in no commit of the repository (`git log --all -- '*debt_manager*'` is empty). I could not read how a segment applies the rate of change. | `contracts/cdp/src/rates.rs:765-844` (ratio `:824-827`, snapshot `:838`), call `:1175-1182` |
| R4 | The Rust per-asset rates differ because the Rust destination differs per asset (the Disco comparative rate). The port deleted that destination on 2026-07-21 and reads one avoidance rate (`specs/SOLIDITY_PORT_GUIDE.md:274`, HP-35). | `contracts/cdp/src/rates.rs:355-362`, `:457-469` |
| R5 | A fixed segment accrues `amount × fixed rate × elapsed` and, at its end time, rolls over or converts to variable. The fixed rate was a protocol multiple (1.1, 1.3, 1.7) of the variable rate. | `contracts/cdp/src/rates.rs:856-945` |
| R6 | Rust applies the NEW smoothed rate to the whole elapsed window when it grows the index. | `contracts/cdp/src/rates.rs:386` (rate written first), `:427-430` (index grown with it) |
| R7 | Rust freezes the rate at `k = 0`. The port jumps (owner ruling 2026-11-09, PR #35). | `contracts/cdp/src/rates.rs:60-109` |

### 1.3 What a "fixed-rate segment" was, and why it left

Rust and the early port let a borrower lock part of a draw for 1, 3 or 6 months at 1.1, 1.3 or 1.7 times the variable
rate, with a rollover option. The port capped all fixed debt at 20 % of total debt. The owner approved the removal on
2026-08-17 (commit `2245f9e9b`). The recorded reasons: fixed-rate is about 5 % of on-chain borrow demand, it does not
advance the CDT lending strategy, outside fixed-term markets can list CDT, and the removal cut 4,926 bytes from the Cdp.
The commit body says "All debt is now variable-rate". It does not say that variable debt keeps its draw-day rate.

The stored variable rate is older than that removal. The pre-removal accrual loop already charged `seg.rate` for
variable segments (parent commit `fada45fb`, `Cdp.sol:4303-4317`). It came from the 2026-05 remediation that filled a
`RateSegment.rate` hard-coded to zero (failure-archaeology FA-02, gap 2). So R58 is a port simplification of Rust R2,
not a ruled design.

The hook in §5 is not the retired feature. It has no protocol pricing, no term, no rollover and no cap ledger. The
rate comes from the floor-loan module (a market, register G1). The Cdp only stores it and accounts for it.

---

## 2. Decision D1 — one global floating index

**Smallest correct structure: one smoothed rate, one clock, one cumulative index, one snapshot per position.**

```
rateIndex            cumulative ∫ currentAdaptiveRate dt   (annual-rate WAD × seconds)
rateLastAccruedAt    the clock (same storage slot as rateIndex)
currentAdaptiveRate  the smoothed floating rate (WAD per year), one value for every collateral asset
adaptiveRateAnchored the PR #35 launch latch, one value

position.rateIndexAtLastAccrual   snapshot

interest on floating principal P over a window = floor( P × (rateIndex_now − snapshot) / (1e18 × SECONDS_PER_YEAR) )
```

Why global and not per collateral asset:

1. **The code has one destination (S4).** Per-asset rates are a refresh-timing artifact (S6). Rust has per-asset rates
   only because its destinations differ per asset (R4), and Rust still moves them on one clock (R2). One index is what
   the Rust structure reduces to under the port's ruled single destination.
2. **A per-asset index needs collateral prices in every accrual.** The weights are value shares (S5, R3). Repay,
   close and liquidation would then read the oracle to charge interest. That adds a failure mode and gas, and it
   weights numbers that are equal by construction.
3. **One clock is the manipulation bound (§7).** Every touch of any position, and a permissionless poke, moves the
   same clock. A rarely used asset cannot keep a stale clock.
4. **O(1).** No loop over segments, assets or prices. The unit is the one the stress index already uses
   (`contracts/Cdp.sol:5101-5108`).

The option not taken is the Rust shape: a per-asset index and a per-asset snapshot in the unused `rate_index` fields
(S15). It becomes correct again only if the avoidance source is changed to return a rate per asset. That is a new
source interface and an owner decision. The unused fields stay in the struct, untouched.

**Per-position spread.** None is added. The existing per-owner items stay where they are, applied to the accrued
amount: carry coverage, the stress surcharge and the `SystemDiscounts` discount (S11).

### 2.1 The refresh rule

`_refreshAdaptiveRate(strict)` runs at the start of every accrual and returns the index:

1. `rateIndex += currentAdaptiveRate × (now − rateLastAccruedAt)`. The OLD rate is integrated over the window that
   already passed. This step involves no division, so the index has no rounding.
2. Read the destination exactly as today (S4), clamp, smooth with the unchanged `adaptiveSmoothRate` (S7), apply the
   unchanged launch anchor (S8). Store the new rate and the clock.

Step 1 before step 2 is a deliberate difference from Rust R6. A refresh can change what a borrower pays from now on.
It can never re-price time that already passed. That is the predictability the owner named: the published
`currentAdaptiveRate` is the rate that every floating borrower pays until the next refresh.

For a window in which the rate did not move, the index formula gives the same wei as the base formula:
`floor(P × r × t / D)`. Existing exact-interest tests keep their numbers.

### 2.2 A broken rate source must not stop a repayment or a liquidation

Today a reverting source stops draws only (S9). With the index, every accrual refreshes. A hard revert there would
stop repay, close and liquidation. That conflicts with register L9 ("a liquidation must never stall") and with
change-control N13.

- **Draw path: strict.** A source that cannot be read reverts the draw, as today. The fault stays visible.
- **Every other accrual: tolerant.** The rate is held, the index still advances at the held rate, and
  `AdaptiveRateHeld` is emitted. Nothing is charged at a made-up rate.

The read is a low-level `staticcall`, so a code-less source cannot revert in the caller's frame
(`scripts/check-trycatch-codesize.py`). `CuratorRegistry.avoidanceRate()` is a stored read that does not revert
(`contracts/CuratorRegistry.sol:957-959`), so the tolerant branch is defensive.

### 2.3 What happens to the segments

- **Floating debt is one segment per pool, for any rate history.** A draw adds to the pool's floating segment. Rate
  churn cannot grow a position, so `TooManyRateSegments` is unreachable for floating debt.
- `RateSegment.rate` is renamed `fixedRate`. Zero means floating, as Rust `fixed_rate: None` (R1). The rename makes
  every stale reader fail to compile.
- The two lists stay (regular and peg), with the same drain order (S10). Peg debt and regular debt share the index.
- **What the 64-segment machinery is still for:** fixed-rate segments only (§5). A position can hold one segment per
  distinct fixed rate. The cap bounds the list (the floating segment included), so every debt walk stays at most
  64 steps. The list type and the six tail-first drain loops are kept as they
  are. Replacing the lists by two scalars would shrink the Cdp, but it is a size change, and the owner ruled that size
  comes last. It is listed in §11 as a follow-up, not done here.

---

## 3. Design versus code

| Mechanism | Rust (`c87c2ff`) | Solidity base (`ec2aac0`) | This design | Difference to report |
|---|---|---|---|---|
| Rate that existing floating debt pays | Current smoothed rate, through the index (R2, R3) | Draw-day rate for life (S1, S2) | Current smoothed rate, through the index | Fixes R58. Matches Rust in effect |
| Where the rate moves | Every accrual, one clock (R2) | Draws only, per-denom clocks (S3, S4) | Every accrual and a permissionless poke, one clock | Matches Rust |
| Index shape | Per asset, multiplicative, value-weighted per position (R2, R3) | None | One additive index | Decision D1. Equal to the Rust shape under one destination (S4, R4) |
| Rate applied to the elapsed window | New rate (R6) | Not applicable | Old rate | Deliberate (§2.1, §7) |
| Interest compounding | Not readable (R3) | Simple (S12) | Simple, unchanged | None versus base |
| Destination | Per-asset Disco rate (R4) | One avoidance rate (S4) | Unchanged | None versus base. Ruled 2026-07-21 |
| Smoothing | `adaptive_smooth_rate`, freezes at k = 0 (R7) | PR #35: jumps at k = 0, launch anchor (S7, S8) | PR #35 semantics, unchanged math | The latch and the clock become one value, not one per denom |
| Stress surcharge | None (port-only) | Index on uncovered principal (S11) | Unchanged for floating principal. Fixed principal is exempt | Decision D4 |
| Deployed (covered) debt | None (port-only) | Zero interest on the covered share (S11) | Unchanged, applied to floating and fixed alike | None |
| Peg debt | Own index, same rates (R2) | Own list, same rate (S10) | Own list, same index | None |
| Reverting source | Not applicable | Reverts the draw (S9) | Reverts the draw. Held rate elsewhere | Decision D2 (§2.2) |
| Segment count | One variable segment (per the comment S17; unverified, R3) | One per rate regime, cap 64 (S1) | One floating segment. Fixed segments bounded by 64 | Fixes the churn cap |
| Fixed-rate debt | Protocol-priced 1/3/6 months (R5) | Removed 2026-08-17 (S16) | Module-set rate through a gated hook (§5) | New, port-only. Ruled G12, G13 |
| Zero-collateral position | Not applicable | Pays `baseInterestRate` (S5) | Pays the floating rate | Follows from D1 |

---

## 4. Rounding and conservation

**Attacker direction (N10).** A borrower gains if interest rounds down or goes missing. Lenders gain if it rounds up.
The pool loses if booked interest is more than charged interest, because the ledger then promises revenue that no one
owes.

1. **The index is exact.** It adds `rate × seconds`. There is no division.
2. **Interest floors once per window.** `floor(P × ΔI / D)`. Windows are sub-additive:
   `floor(P·a/D) + floor(P·b/D) ≤ floor(P·(a+b)/D)`. More frequent accrual never charges more, and it charges less by
   under one wei per window. This is the property of Lean `InterestAccrual.accrued_additive` with `rate × time`
   replaced by the index delta.
3. **Poke-independence.** For a fixed principal the total over any split of a window differs by at most one wei per
   accrual. A third party cannot change what a borrower owes by choosing when to call `accrue`, beyond that dust and
   beyond the rate effect in §7.
4. **Accrued equals booked.** One variable is added to `pending_interest`, to `total_interest_accrued` and to
   `Debt.pending_revenue` (S11). The design does not touch that.
5. **Booked equals routed or written off.** Each wei that leaves `pending_interest` is matched by `settleRevenue` in
   every drain (S13). With the hook, a cash payment is split into a revenue part and an excess part that sum to the
   payment (§5.3).

Two-sided invariant for the fuzz handler: `Σ pending_interest over positions == Debt.pending_revenue`, and
`Σ CDT sent to revenue + Σ CDT sent as excess + Σ CDT burned as interest == Σ interest settled`.

---

## 5. Fixed-rate debt: the hook

The floor-loan module does not exist. This PR ships the smallest Cdp surface that the module needs on a frozen core,
with a real consumer in the tests. It ships no module logic: no auction, no term, no guarantor book.

### 5.1 The surface

| Item | Signature | Gate |
|---|---|---|
| Wire the module | `setFixedRateModule(address)` | Owner, SET-ONCE, zero-address rejected |
| Draw fixed-rate debt | `increaseDebtFixed(positionId, borrowAsset, amount, fixedRate)` | Caller is the module. The position owner approved the module as operator (the existing `_authorizedFor`). `0 < fixedRate ≤ MAX_INTEREST_RATE_BPS` (100 %) |
| End the fixed term | `convertFixedToVariable(positionId)` | Caller is the module |
| Read the gap | `fixedRateGapOf(positionId) → (fixedPrincipal, fixedAccrued, floatingAccrued, excessPaid)` | View |

- The interface is `contracts/interfaces/IFixedRateDebt.sol`. The Cdp inherits it, so the compiler checks every
  selector, and `scripts/selector-conformance.json` maps it to the Cdp.
- The draw runs the ordinary `_increaseDebt`: same solvency check, borrow cap, circuit breakers, mint to the position
  OWNER. The only difference is the segment: `fixedRate` is stored and the principal sits in a fixed segment.
- Repayment is the ordinary `repay`, which anyone may call for any position. No new repay path.
- `convertFixedToVariable` accrues, then moves every fixed segment of the position into the floating segment.
  Register G18 needs it: "a loan that does not roll converts to a regular loan".
- The module is not called back. Excess is a plain CDT transfer (§5.3). A module that reverts cannot stop a repayment
  or a liquidation.
- Unwired, both mutators revert. The floating path is unaffected.

### 5.2 Accrual on fixed principal

For a window, on fixed principal `P_f` with rate `F`:

```
borrower owes      fixed    = floor(P_f × F × elapsed / D)          → pending_interest, total_interest_accrued, pending_revenue
floating reference floating = floor(P_f × (rateIndex_now − snapshot) / D)    → gap ledger only
```

Both pass through the same coverage share and the same discount, so the gap is not distorted by either. Then
`fixedAccrued += fixed` and `floatingAccrued += floating` on the position's gap ledger.

Fixed principal accrues against the same floating index as all other debt, so what lenders would earn at the floating
rate is known per position by construction. The borrower's liability, and so the debt used for solvency and
liquidation, is the fixed interest only. A change in the floating rate never changes the borrower's bill (FG-9, first
sentence).

`pending_revenue` keeps its meaning: interest that borrowers owe and have not paid (S14). It equals
`Σ pending_interest`.

### 5.3 Cash routing — the owner's rule

Applied when interest is paid in cash (S13), per position, cumulative:

```
entitled  = max(fixedAccrued − floatingAccrued, 0)        // fixed above floating so far
owed      = max(entitled − excessPaid, 0)
excess is the LAST slice of the position's pending interest:
toExcess  = the part of this payment that reaches into the last `owed` wei of pending interest
toRevenue = payment − toExcess                             // normal revenue distributor, unchanged path
```

- **Fixed under floating:** `entitled = 0`. Every wei goes to the normal revenue distributor. Guarantors receive
  nothing and pay nothing.
- **Fixed over floating:** the pool is paid first. The excess goes to the module address for the guarantors, and
  `excessPaid` records it per position.
- **No claw-back.** If floating later rises above fixed, `entitled` can fall below `excessPaid`. Nothing is taken
  back. That is "guarantors don't pay the difference".
- Affiliate fees come out of the revenue part only, as today.
- In a liquidation or a write-off no interest is forwarded to anyone (S13), so no excess is paid either. The excess
  is the most junior interest claim on the position.

**Decision D3 — pool first.** The owner's words fix who gets the difference. They do not fix the order when a payment
covers only part of the interest. This design pays the pool first, because lenders did not opt in and guarantors did.
The other option is pro rata. It is one line, reversible before deploy.

**Decision D5 — cumulative netting.** "Ever under" and "ever over" can be read per instant or over the life of the
loan. The Cdp can keep a poke-independent ledger only for cumulative amounts: an exact `∫ max(F − A, 0) dt` needs a
global index for each value of `F`. So the ledger is cumulative, and the excess is realized when cash is paid. A loan
that pays interest once, at the end, nets over its term. A loan that pays monthly nets per month. Guarantors can
receive at most the per-instant reading and at least the whole-term reading. The module chooses the payment schedule.
The owner should confirm the reading (§12, question 2).

### 5.4 The open consequence — flagged, not decided (Q81)

When floating is above fixed, the borrower pays `F`, the guarantors pay nothing, and the pool receives less than the
floating rate on that debt. Per position the shortfall is on-chain:

```
shortfall = max(floatingAccrued − fixedAccrued, 0)        // from fixedRateGapOf
```

This memo does not decide who carries it. Both answers can be wired with what ships:

| Answer | Wiring | Cdp change needed |
|---|---|---|
| The pool carries it | Nothing. It is the behaviour as built. | None |
| A named party pays it (a premium reserve, the guarantor book, a tail fee) | The module reads the shortfall, sends the CDT to the RevenueDistributor and calls `recordRevenue(asset, amount)`. The owner allowlists the module with `RevenueDistributor.setRevenueSource` at wiring time (`contracts/RevenueDistributor.sol:492-499`). | None |

The second row needs the module to be allowlisted before ownership is renounced.

Size of the exposure, from the Q77 page (a proxy, Aave V3 USDC, not Membrane's rate): the mean floating rate over
the next six months was above the starting rate 68 % of the time, by 11.8 points at the 95th percentile. Smoothed at
`k = 1 / yr` the same figure is 2.8 points.

### 5.5 Decision D4 — fixed principal pays no stress surcharge

The surcharge is a floating charge on uncovered principal. FG-9 says a fixed borrower pays one fixed rate. So the
surcharge is charged on the floating share of uncovered principal only. The surcharge that fixed principal would have
paid is not added to the floating reference. If the owner wants fixed borrowers to pay the surcharge, it is a one-line
change, and FG-9 changes with it.

---

## 6. Paths that read or move debt

| Path | Today | With this design |
|---|---|---|
| `increaseDebt`, `increaseDebtAndCarry` | Accrue, then store a rate | Strict refresh, accrue from the index, add to the floating segment |
| `repay` | Accrue, drain interest then principal tail-first, forward interest | Tolerant refresh, same drain. Interest is split into revenue and excess (§5.3) |
| `closePosition` | As repay | As repay |
| `liquidate`, `accrueAndReadDebt` (engine step 1) | Accrue at stored rates | Tolerant refresh, accrue from the index. A broken source cannot stall it (§2.2) |
| Partial liquidation, venue recall, frozen-collateral settlement | Drain after the accrual above | Unchanged drains. Fixed and floating principal drain tail-first |
| Bad-debt write-off | `settleRevenue(pending_interest)`, zero | Unchanged. Unpaid excess is lost with the interest |
| `accrue(owner, ids)` | Per-position accrual | One refresh for the call, then per-position accrual. With an empty list it is the permissionless poke |
| `withdraw` | Accrues first | Unchanged |
| Points hook `_notifyPoints` | Reads total debt after accrual, before the action (`contracts/Cdp.sol:1887`, `:2046`) | Unchanged call sites. The debt it reads now includes floating-rate interest |
| `positionDebt` views | Stored debt, stale until the next accrual | Unchanged. Call `accrue` first for a current figure |
| Solvency checks | Stored debt after accrual | Unchanged |

Debt that is not touched keeps a stale `pending_interest`, as today. The difference is what the next touch charges:
the integral of the floating rate over the gap, not the draw-day rate times the gap.

---

## 7. Can someone move the smoothed rate for one block to hit borrowers?

**Attacker direction.** A lender or a curator gains from a higher rate on all floating debt. A borrower gains from a
lower one. Before this change a rate move reached new draws only, so the prize is larger now: all outstanding floating
debt.

**The input.** The destination is `CuratorRegistry._lastAvoidanceRate`, the AUM-weighted mean rate of the cheapest
9 % of matured exposure. It steps when a vault sync changes that set (`contracts/CuratorRegistry.sol:1370-1389`). An
actor who controls the whole cheapest 9 % can step it for one block. The Q53 page sketches the downward case: a vault
with 10 % of matured exposure and zero realized yield, after a 7-day maturation.

**What a one-block step can do, with smoothing (`k > 0`).**

- It cannot re-price the past. The index integrates the old rate first (§2.1).
- It moves the rate by the smoothing step for the time since the last refresh `T`:
  `Δr ≈ k × (dest − r) × T` for small steps, capped by `r × (e − 1)` (the exponent cap) and by `maxAdaptiveRate`.
- The moved rate then decays back at speed `k`. The total extra interest is about `Δr / k`:

  ```
  extra interest / principal ≈ (dest_spike − r) × T          // independent of k, for small steps
  ```

  The spike is treated as if it had lasted since the last refresh. At `r = 5 %` and a spike to 100 %:
  `T = 12 s` gives 3.6e-7 of principal (0.004 bp), paid over about a year. `T = 1 hour` gives 1.1 bp.
  `T = 1 day` gives 26 bp. The deploy scripts construct the Cdp with `maxAdaptiveRate = 200 %` (finding F1 in §12),
  so the worst spike is 200 % and these figures double: 0.007 bp, 2.2 bp and 53 bp.
- `T` is the time since ANY accrual on ANY position, or since a poke (`accrue(anyone, [])`). On the base, `T` was per
  collateral asset and moved only on draws. One clock makes `T` short in a live system, and anyone can reset it for
  the cost of one call.

**Without smoothing (`k = 0`).** The rate jumps to the destination at each refresh. A one-block spike holds until the
next refresh by anyone. Cost to borrowers: `(dest_spike − r) × (time to the next refresh)`. The defence is the same
poke. `k = 0` is a valid config value since PR #35, and the constant is an open owner decision (register B6). This
analysis is a cost of choosing `k = 0` or a very large `k`: the smoothing is the manipulation damper, and removing it
moves the whole defence to the poke.

**The launch anchor** jumps once to the first discovered rate (S8). Whoever causes the first publication sets the
starting rate for all debt that exists then. At launch that debt is small. This is unchanged from PR #35.

**Config changes** (`cdp.adjustment_speed`, min, max, base) now affect all floating debt from the next refresh. They
stay behind the 14-day plus 2-day timelock, and a changed min, max or base value is capped at 100 %
(`contracts/Cdp.sol:5401-5423` at `ec2aac0`). The constructor value is not capped (finding F1).

**Fixed debt** is not exposed to any of this on the borrower side. The floating reference of a fixed position moves
with the floating rate, which is the purpose.

Not covered: a sustained manipulation of the avoidance rate. That is the Q53 depth question, and this change does not
alter it.

---

## 8. Capital-loss surface (N2, written before the handlers)

| Row | Surface | Loss mechanism | Mitigation |
|---|---|---|---|
| Q85.FD-1 | `cdp.adjustment_speed`, `cdp.min_adaptive_rate`, `cdp.max_adaptive_rate`, `cdp.base_interest_rate` and the SET-ONCE avoidance source now price ALL floating debt, not only new draws | A hostile value raises what every floating borrower accrues from the next refresh | **TL** (14 d + 2 d, existing), **CAP** (`MAX_INTEREST_RATE_BPS` = 100 % on a config change, existing; 200 % from the deploy constructor, finding F1), SET-ONCE source (existing). No new parameter |
| Q85.FD-2 | `setFixedRateModule(address)` (owner, SET-ONCE) | A hostile module could draw fixed debt or receive excess | It can draw only on a position whose owner approved it as operator. `fixedRate ≤` **CAP** 100 %. It can convert only principal that the module itself created. Excess is the junior slice of interest on fixed positions only. SET-ONCE: it cannot be re-pointed |

---

## 9. Gas per accrual, before and after (measured)

Measured with `test/gas/Q85AccrualGas.t.sol` on the real wiring fixture, `forge test --isolate` (each call is its
own transaction, cold storage). The same file runs on both commits. Every measured call is a steady-state call:
it ran once before, and unpaid interest is non-zero before and after. The repay is an interest-only repay.
"Rate regimes" is the number of distinct rates at which the position drew.

| Call | Base `ec2aac0`, 1 regime | Base, 8 regimes | Base, 32 regimes | This PR, any number of regimes |
|---|---|---|---|---|
| Segments held | 1 | 8 | 32 | **1** |
| `accrue`, one position | 186,043 | 225,992 | 362,960 | **215,282** |
| `increaseDebt` | 304,526 | 376,593 | 624,261 | **295,074** |
| `repay` (interest only) | 262,113 | 325,731 | 544,031 | **293,863** |

With no avoidance source wired: `accrue` 186,043 → 211,091, `increaseDebt` 313,495 → 307,991, `repay`
262,113 → 289,672.

Reading:

- **O(1).** Gas no longer depends on the rate history. On the base each extra regime cost about 5,700 gas per
  accrual and about 10,000 per draw.
- **A position that only ever saw one rate pays more: about +29,000 gas per accrual (+16 %) and +32,000 per repay
  (+12 %).** That is the price of moving the rate on every touch. The refresh reads the rate, the clock and index,
  three `ratesConfig` words and the source address from cold storage, makes one `staticcall` to the source, and
  writes one slot. Before, a repay or an accrual never looked at the rate. A repay also reads one slot of the gap
  ledger (about 2,100 gas).
- **A draw is about 9,000 gas cheaper**, because it no longer prices collateral to weight per-asset rates.
- Break-even on an accrual is at about 6 rate regimes. At the default `k = 1 / yr` the rate moves on every
  refresh, so on the base almost every draw at a new time was a new regime.

Not done (follow-up, §11): packing the rate state would save about 8,000 gas per accrual.

## 10. Cdp runtime bytes, before and after (measured)

From `out/Cdp.sol/Cdp.json` after `forge build contracts/Cdp.sol` (solc 0.8.28, via-IR, 200 runs).

| Commit | Runtime bytes | Change | Initcode bytes |
|---|---|---|---|
| Base `ec2aac0` | 60,961 | | 61,814 |
| (a) floating index | 58,882 | −2,079 | 59,735 |
| (b) fixed-rate hook | 61,121 | +2,239 (net +160 versus the base) | 61,974 |

The Cdp is about 2.5 times the EIP-170 limit of 24,576 bytes on every row. Nothing here is cut for size.
`audit/size-baseline.txt` records 47,962 for the Cdp. That figure predates this branch line (the base is already
60,961), so `scripts/check-sizes.sh` is red for the Cdp on the base too. The baseline file is not changed here.

---

## 11. Tests and detectors (bug-to-hardening N1)

| Artifact | What | Where |
|---|---|---|
| Instance regression | Existing debt accrues at the moved rate, up and down, exact at `k = 0`. Old and new debt pay the same over the same window at the default `k`. Rate churn leaves one segment. The file uses only entrypoints that exist on both commits: red on the base, green on the fix | `test/regression/R58FloatingDebt.t.sol` |
| Class detector | Stateful fuzz on the real Cdp against an independent model (the observer integrates the published rate). Six invariants: the index is the integral of the published rate; every position's interest equals the model to the wei; the interest ledger is conserved; interest paid equals interest routed; the rate is inside its bounds; one floating segment per pool. Two variants (k = 1 / yr and k = 0), 256 runs × 50 calls each, plus a scripted test that proves every handler action lands | `test/invariants/FloatingDebtInvariants.t.sol` |
| Index rules | Late touch charges the published rate; permissionless poke; index integral; constant-rate equivalence (fuzz); two-sided split-window bound (fuzz); source down (hold, and strict on a draw); code-less source; one-block spike bound; peg pool; no back-charge | `test/FloatingDebt.t.sol` |
| Real-registry seam | The accrual-only path reads the REAL `CuratorRegistry` through the low-level call | `test/CdpAvoidanceRateIntegration.t.sol::test_Q85_RealRegistry_ExistingDebtAccruesAtRegistryRate` |
| Hook consumer | A consumer contract is wired as the module of the REAL Cdp and calls it only through `IFixedRateDebt`. Every value assertion is a balance or ledger delta (validation §7.2, §7.3). 14 tests, one a two-sided fuzz of the excess bounds and conservation | `test/FixedRateHook.t.sol` |
| Negative controls | Ten mutants of `Cdp.sol`, each run against the suites and each killed: M1 new rate over the elapsed window; M2 no-debt snapshot not moved; M3 exits do not refresh; M4 excess before the pool; M5 excess ignores floating; M6 surcharge on fixed principal; M7 ungated convert; M8 interest not booked on the ledger; M9 a segment per draw; M10 gap ledger blind to floating. Outputs are in the PR | PR description |
| Model | `quint typecheck` passes; `quint run --invariant=safety` (2,000 samples × 40 steps) finds no violation; two mutants of the model are caught | `specs/quint/solidity_lift/floating_debt.qnt` |
| Invariant ids | Appended after the last id. Never re-ordered: `CDP_rate_index_integrates_published_rate`, `CDP_floating_rate_bounded`, `CDP_floating_segments_single`, `CDP_interest_ledger_conserved`, `CDP_fixed_excess_bounded` | `contracts/invariants/Invariants.sol`, `CdpInvariants.sol` |
| Spec sync | `specs/verbose/01-credit-core.md` (§1.1, §2.A.3, §2.A.3a, §2.A.4, §2.A.7, §3.D, §4.A.1, §5, §7, V-C-12, V-C-16, V-C-40 to V-C-47), `specs/verbose/04-infrastructure.md` §5.0a, `specs/SPEC_MAP.md` (six `CDP.port.*` rows), `specs/SOLIDITY_PORT_GUIDE.md`, `specs/CAPITAL_LOSS_SURFACE.md` §Q85, `specs/FLOOR_LOAN_GUARANTOR.md` (FG-9 note), `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | |

Not covered by a test (read from the code only):

- Fixed principal on a position with carry coverage. Both gap legs take the same coverage share; no test drives
  a covered fixed-rate position.
- A liquidation or a bad-debt write-off of a position with unpaid excess. Those paths use the unchanged drains and
  forward no interest, so no excess is paid; no test drives them with fixed principal.
- Not run: the whole-repo `forge test` and coverage (out of memory on this machine), Halmos, Certora, Lean, a
  `slither-mutate` campaign (ten hand-written mutants were run instead).

Follow-ups, not in this PR:

- Replace the two segment lists by scalars and delete the six drain loops (size pass).
- Delete `CdpInternal.computeBorrowRate`. It is library code that the Cdp no longer calls
  (`CdpInternal.segmentInterest` is still used, for fixed segments).
- Pack the rate state. A refresh reads `currentAdaptiveRate` and three `ratesConfig` words from cold storage.
  Packing them would save about 8,000 gas per accrual. It changes the `ratesConfig()` getter, so it is not done here.
- Lean: restate `accrued_additive` over an index delta.

---

## 12. Conflicts with recorded rulings, and questions for the owner

**Conflicts found. Reported, not resolved.**

1. **FG-9 text and predicate versus the ruling of 2026-11-13.** `specs/FLOOR_LOAN_GUARANTOR.md:42` (from PR #35,
   sourced to the 2026-11-01 direction, register G15) says guarantors "pay A − F when A is above F".
   `FloorGuarantorInvariants.inv_rate_gap_on_guarantors` (`contracts/invariants/FloorGuarantorInvariants.sol:138-145`)
   encodes it, and its test marks "split capped at F, gap dropped" as a violation. The ruling of 2026-11-13 says
   guarantors never pay. The newer ruling governs the Cdp cash rule built here. This PR adds a dated note to FG-9. It
   does not rewrite the predicate, because its final form depends on Q81.
2. **Q77 page §D item 4** ("the module takes the difference from the seller layers") is superseded by the same
   ruling. This design does not implement it.
3. **Register B6** (the smoothing constant) is open. §7 shows what `k = 0` costs once all debt floats.

**Finding reported, not changed.**

- **F1 — the deploy scripts set the rate ceiling to 200 %, above the 100 % hard cap.** `_applyConfigChange` rejects a
  `cdp.max_adaptive_rate` above `MAX_INTEREST_RATE_BPS` (100 %). The constructor does not check it
  (`contracts/Cdp.sol:1029-1032` at `ec2aac0`), and both deploy scripts pass `MAX_ADAPTIVE_RATE = 2e18`
  (`script/DeployFullSystem.s.sol:204`, `:408`; `script/DeployLiquidationCore.s.sol:53`, `:139`). Register B3 says
  "the only cap is the 100 % in the config". The ceiling can be lowered to 100 % by a timelocked change and can
  never be raised back. It matters more now that the ceiling bounds the rate on all debt. It needs an owner
  decision: 100 % or 200 % at deploy.

**Questions for the owner.** Each states what exists today and what would change.

1. **Who carries the shortfall when floating is above fixed (Q81).** Today: no fixed-rate debt exists. As built
   here: the pool receives the fixed rate and the gap is readable per position. A change to "a named party pays" needs
   only module code and one allowlist entry (§5.4).
2. **Per-instant or whole-loan netting (D5).** As built: cumulative per position, realized when interest is paid. The
   module's payment schedule sets the netting period. A strict per-instant rule cannot be kept exactly on-chain per
   loan.
3. **Pool first or pro rata on a partial interest payment (D3).** As built: pool first.
4. **Stress surcharge on fixed principal (D4).** As built: exempt, following FG-9.
5. **One rate for all collateral (D1).** Today the code stores a rate per collateral asset, but every asset reads the
   same destination. As built: one rate. Per-asset borrow rates would need a per-asset avoidance source.
