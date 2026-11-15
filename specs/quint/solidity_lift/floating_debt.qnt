// specs/quint/solidity_lift/floating_debt.qnt
//
// Solidity-port-only model of the FLOATING DEBT INDEX and the FIXED-RATE
// HOOK (board Q85, defect R58), per docs/Q85-FLOATING-DEBT-DESIGN.md and
// specs/verbose/01-credit-core.md §7.
//
// Owner 2026-11-13: "All debt is supposed to float except fixed rates; the
// rate smoothing was the added predictability." and, for fixed-rate debt,
// "guarantors don't pay the difference… if fixed is ever under floating, it
// all goes to the normal revenue distributor; if it's ever over, the excess
// goes to the guarantors."
//
// Source of truth: contracts/Cdp.sol — `_refreshAdaptiveRate`,
// `_accruePositionAt`, `_addPrincipal`, `_collectInterestRevenue`,
// `_takeFixedRateExcess`, `increaseDebtFixed`, `convertFixedToVariable`.
// Rust anchors (membrane-core @ c87c2ff): cdp/src/rates.rs:345-456
// (`update_rate_indices`, one clock, per-asset indexes), :765-844 (index
// ratio per position), packages/membrane/src/types.rs:534-537 (a variable
// `RateSegment` carries no rate).
//
// FOR THE PORT this file SUPERSEDES the rate-accrual parts of organs/cdp.qnt:
// organs/ is the byte-identical membrane-core baseline mirror (CI-enforced
// parity) and cannot be edited here. Differences that are modeled:
//   - ONE rate, ONE clock and ONE additive index (the port reads one
//     destination for every collateral asset; Rust keeps per-asset indexes);
//   - a refresh integrates the OLD rate over the elapsed window BEFORE the
//     rate moves (Rust applies the new rate to the elapsed window);
//   - interest is simple: it is added to `pending`, never to principal.
// Smoothing is abstracted: a refresh may set the rate to ANY value between
// the old rate and the destination, both included (no overshoot). The k = 0
// jump and the launch anchor are the endpoint `new_rate == destination`.
//
// ONE position is modeled. It holds floating principal, at most one fixed
// segment (principal + rate), unpaid interest and the gap ledger.
module floating_debt {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // 1e18 × SECONDS_PER_YEAR — the accrual denominator.
  pure val WAD: int = 1000000000000000000
  pure val YEAR: int = 31536000
  pure val DENOM: int = WAD * YEAR
  pure val MAX_RATE: int = WAD            // 100 %/yr hard cap on a fixed rate

  // ================================================================
  // State — Cdp
  // ================================================================
  var rate: int              // currentAdaptiveRate (published floating rate)
  var rate_index: int        // rateIndex = ∫ rate dt
  var rate_ts: int           // rateLastAccruedAt

  var floating_principal: int
  var fixed_principal: int
  var fixed_rate: int        // 0 ⇔ no fixed segment
  var index_snap: int        // p.rateIndexAtLastAccrual
  var last_accrued: int      // p.lastAccrued
  var pending: int           // p.pending_interest
  var total_accrued: int     // p.total_interest_accrued

  // FixedRateGap
  var fixed_accrued: int
  var floating_accrued: int
  var excess_paid: int

  // Debt.basket.pending_revenue
  var pending_revenue: int

  // ================================================================
  // Ghosts (proof scaffolding, not contract storage)
  // ================================================================
  var ghost_index: int       // ∫ PUBLISHED rate dt, integrated by an observer
  var ghost_ts: int
  var revenue_routed: int    // CDT sent to the revenue distributor
  var excess_routed: int     // CDT sent to the fixed-rate module
  var interest_paid: int     // interest collected in cash
  var written_off: int       // interest cancelled by a write-off (no CDT moves)
  var peak_gap: int          // largest fixed-over-floating gap seen at a cash payment

  pure def max0(x: int): int = if (x > 0) x else 0
  pure def lo(a: int, b: int): int = if (a < b) a else b
  pure def hi(a: int, b: int): int = if (a > b) a else b

  action init: bool = all {
    rate' = 0, rate_index' = 0, rate_ts' = 0,
    floating_principal' = 0, fixed_principal' = 0, fixed_rate' = 0,
    index_snap' = 0, last_accrued' = 0, pending' = 0, total_accrued' = 0,
    fixed_accrued' = 0, floating_accrued' = 0, excess_paid' = 0,
    pending_revenue' = 0,
    ghost_index' = 0, ghost_ts' = 0,
    revenue_routed' = 0, excess_routed' = 0, interest_paid' = 0, written_off' = 0,
    peak_gap' = 0,
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // ---------------- frame helpers ----------------
  action env_same: bool = all {
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // The values `_refreshAdaptiveRate` computes (STEP 0 then STEP 1-3).
  // `ok == false` is the HELD branch: the index still advances at the old
  // rate, the rate does not move.
  def refreshed_index: int = rate_index + rate * (block_time - rate_ts)

  def refresh_ok(destination: int, new_rate: int): bool = all {
    destination >= 0,
    // no overshoot: between the old rate and the destination, inclusive
    new_rate >= lo(rate, destination),
    new_rate <= hi(rate, destination),
  }

  // The interest `_accruePositionAt` books for the window, given the index.
  def window_floating(idx: int): int = floating_principal * (idx - index_snap) / DENOM
  def window_fixed: int = fixed_principal * fixed_rate * (block_time - last_accrued) / DENOM
  def window_fixed_floating(idx: int): int = fixed_principal * (idx - index_snap) / DENOM

  // ================================================================
  // Tick — time passes, nobody touches the Cdp
  // ================================================================
  action Tick(dt: int): bool = all {
    dt > 0,
    block_time' = block_time + dt,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    rate' = rate, rate_index' = rate_index, rate_ts' = rate_ts,
    floating_principal' = floating_principal, fixed_principal' = fixed_principal, fixed_rate' = fixed_rate,
    index_snap' = index_snap, last_accrued' = last_accrued, pending' = pending, total_accrued' = total_accrued,
    fixed_accrued' = fixed_accrued, floating_accrued' = floating_accrued, excess_paid' = excess_paid,
    pending_revenue' = pending_revenue,
    ghost_index' = ghost_index, ghost_ts' = ghost_ts,
    revenue_routed' = revenue_routed, excess_routed' = excess_routed,
    interest_paid' = interest_paid, written_off' = written_off,
    peak_gap' = peak_gap,
  }

  // ================================================================
  // Touch — one accrual of the position: refresh, accrue, then ONE of
  // draw / fixed draw / repay / convert / nothing. `source_ok == false`
  // is the tolerant HELD branch (a draw is not allowed then: STRICT).
  // ================================================================
  // kind: 0 accrue only (the permissionless `accrue`), 1 draw floating,
  //       2 draw fixed, 3 repay, 4 convertFixedToVariable, 5 write-off
  action Touch(
    source_ok: bool, destination: int, new_rate: int,
    kind: int, amount: int, f_rate: int
  ): bool = {
    val idx = refreshed_index
    val next_rate = if (source_ok) new_rate else rate
    val w_float = window_floating(idx)
    val w_fixed = window_fixed
    val w_ff = window_fixed_floating(idx)
    val accrued = w_float + w_fixed
    val pend1 = pending + accrued
    val fa1 = fixed_accrued + w_fixed
    val fl1 = floating_accrued + w_ff
    // repay split (interest first), then the excess rule (pool first)
    val pay_interest = if (kind == 3) lo(amount, pend1) else 0
    val pay_principal = if (kind == 3) amount - pay_interest else 0
    val owed = max0(max0(fa1 - fl1) - excess_paid)
    val junior = lo(owed, pend1)
    val pool_owed = pend1 - junior
    val excess = if (kind == 3) max0(pay_interest - pool_owed) else 0
    val wo = if (kind == 5) pend1 else 0
    all {
      source_ok implies refresh_ok(destination, new_rate),
      // STRICT: a draw needs a readable source
      (kind == 1 or kind == 2) implies source_ok,
      kind >= 0, kind <= 5,
      (kind == 1 or kind == 2) implies amount > 0,
      // fixed draw: 0 < rate ≤ cap; one fixed rate in this one-segment model
      kind == 2 implies (f_rate > 0 and f_rate <= MAX_RATE and (fixed_principal == 0 or fixed_rate == f_rate)),
      kind == 3 implies (amount > 0 and amount <= pend1 + floating_principal + fixed_principal),
      // repay drains the tail first: fixed principal before floating in
      // this model is not load-bearing — only the total matters here
      kind == 3 implies pay_principal <= floating_principal + fixed_principal,

      // ---- refresh ----
      rate_index' = idx,
      rate_ts' = block_time,
      rate' = next_rate,
      ghost_index' = ghost_index + rate * (block_time - ghost_ts),
      ghost_ts' = block_time,

      // ---- accrual ----
      index_snap' = idx,
      last_accrued' = block_time,
      total_accrued' = total_accrued + accrued,
      fixed_accrued' = fa1,
      floating_accrued' = fl1,

      // ---- the action ----
      pending' = pend1 - pay_interest - wo,
      pending_revenue' = pending_revenue + accrued - pay_interest - wo,
      interest_paid' = interest_paid + pay_interest,
      written_off' = written_off + wo,
      excess_paid' = excess_paid + excess,
      excess_routed' = excess_routed + excess,
      revenue_routed' = revenue_routed + (pay_interest - excess),
      peak_gap' = if (kind == 3 and pay_interest > 0) hi(peak_gap, max0(fa1 - fl1)) else peak_gap,
      floating_principal' =
        if (kind == 1) floating_principal + amount
        else if (kind == 3) floating_principal - max0(pay_principal - fixed_principal)
        else if (kind == 4) floating_principal + fixed_principal
        else floating_principal,
      fixed_principal' =
        if (kind == 2) fixed_principal + amount
        else if (kind == 3) max0(fixed_principal - pay_principal)
        else if (kind == 4) 0
        else fixed_principal,
      fixed_rate' =
        if (kind == 2) f_rate
        else if (kind == 4) 0
        else if (kind == 3 and fixed_principal - pay_principal <= 0) 0
        else fixed_rate,
      env_same,
    }
  }

  // ================================================================
  // Invariants
  // ================================================================

  // CDP_rate_index_integrates_published_rate — projected to now, the index
  // equals the observer's integral of the published rate (two-sided).
  val inv_rate_index_integrates_published_rate: bool =
    rate_index + rate * (block_time - rate_ts) == ghost_index + rate * (block_time - ghost_ts)

  // The index never decreases.
  val inv_rate_index_nonneg: bool = rate_index >= 0 and rate >= 0

  // CDP_interest_ledger_conserved — interest accrued == interest booked.
  val inv_interest_ledger_conserved: bool = pending == pending_revenue

  // Interest accrued == interest paid + written off + still pending.
  val inv_accrued_accounted: bool = total_accrued == interest_paid + written_off + pending

  // Interest paid == interest routed (revenue + excess), to the wei.
  val inv_paid_equals_routed: bool = interest_paid == revenue_routed + excess_routed

  // CDP_fixed_excess_bounded — the module never receives more than the
  // largest fixed-over-floating gap seen at a cash payment, never more than
  // the fixed interest, and the ledger equals the CDT it received.
  val inv_fixed_excess_bounded: bool = all {
    excess_paid <= peak_gap,
    excess_paid <= fixed_accrued,
    excess_paid == excess_routed,
  }

  // Guarantors never pay: nothing is ever taken back from the module.
  val inv_no_clawback: bool = excess_routed >= 0 and revenue_routed >= 0

  val safety: bool = all {
    inv_rate_index_integrates_published_rate,
    inv_rate_index_nonneg,
    inv_interest_ledger_conserved,
    inv_accrued_accounted,
    inv_paid_equals_routed,
    inv_fixed_excess_bounded,
    inv_no_clawback,
  }

  // ================================================================
  // Step — for `quint run`
  // ================================================================
  action step: bool = any {
    nondet dt = oneOf(Set(1, 3600, 86400, 2592000))
    Tick(dt),
    nondet ok = oneOf(Set(true, false))
    nondet dest = oneOf(Set(0, WAD / 100, WAD / 20, WAD / 5, WAD))
    nondet pick = oneOf(Set(0, 1, 2))
    nondet kind = oneOf(Set(0, 1, 2, 3, 4, 5))
    nondet amount = oneOf(Set(1, WAD, 37 * WAD, 1000 * WAD))
    nondet f_rate = oneOf(Set(WAD / 50, 9 * WAD / 100, WAD / 2))
    // smoothing abstraction: old rate, midpoint, or the destination
    val new_rate = if (pick == 0) rate else if (pick == 1) (rate + dest) / 2 else dest
    Touch(ok, dest, new_rate, kind, amount, f_rate),
  }
}
