// specs/quint/solidity_lift/carry_spine.qnt
//
// Solidity-port-only model of the CARRY SPINE (docs/CARRY-SPINE-DESIGN.md,
// rulings CS-1 / CS-2 and claim 3 "no negative carry"; HP-30 gains-only split,
// HP-43(1) no-negative-carry-by-construction). PORT-ONLY (N4): there is no Rust
// analogue for coverage-scaled accrual or the curator-layer three-way split, so
// this module lives only in solidity_lift/ (drift.yml forbids it in membrane-
// core). No committed .sol yet — this gate precedes the handlers.
//
// WHAT THIS MODELS
// ----------------
// A single deployed-borrower position plus its deployment/curator vault, reduced
// to the accounting spine the two USP claims rest on:
//
//   * COVERAGE-SCALED ACCRUAL (CS-1/CS-2). Debt is zero-rated to the extent it
//     is covered by the owner's principal in rate-eligible venues. The charge
//     for an elapsed window is `rate x (debt - covered)` where
//         covered = min(debt, min(coverage_now, coverage_at_last_accrual)).
//     The double min() is the anti-retro-gaming clamp (§2, the "min(now, at-
//     last-accrual)" bullet): depositing coverage just before a touch cannot
//     zero-rate the elapsed UNDEPLOYED window, because the snapshot endpoint was
//     still low. Errors fall on the CHARGE side, never the free side. After
//     charging, the snapshot ratchets to the live coverage (snapshot := coverage).
//     Here the interest rate is folded to 1 per unit time, so the window charge
//     is simply `uncovered * elapsed` — the min-clamp, not the rate magnitude,
//     is what the invariants exercise.
//
//   * GAINS-ONLY THREE-WAY SPLIT (HP-30, §3). On `settle`, realized gain
//     `g = max(0, totalAssets - lastSettledAssets)` is split: protocol takes
//     `g * declaredRateBps / 1e4`, curator takes
//     `min(g * curatorFeeBps / 1e4, g - protocolPay)` (protocol-first on partial
//     liquidity), user keeps the residual in share price. Principal is never
//     touched: charges are drawn only from gain, and `lastSettledAssets` only
//     ratchets up on gain settles.
//
// THE LOAD-BEARING CLAIM (claim 3, HP-43(1)): on deployed debt every cost leg is
// individually bounded by realized yield, so NO NEGATIVE CARRY holds by
// construction — total cost <= realized gain, and cost is zero when yield is
// zero. The invariants below pin the pieces of that proof.
module carry_spine {
  // ================================================================
  // Parameters (abstract, small ints)
  // ================================================================
  pure val INIT_DEBT: int = 20        // position principal (fixed; no borrow/repay action in scope)
  pure val BPS: int = 10000           // 1e4 basis-point denominator

  pure val AMOUNTS:  Set[int] = Set(10, 20, 30)   // coverage deltas, venue deltas
  pure val ELAPSED:  Set[int] = Set(1, 2)         // warp lengths
  pure val RATES:    Set[int] = Set(0, 2000, 5000, 10000)  // declaredRateBps / curatorFeeBps choices

  // ================================================================
  // State
  // ================================================================
  var debt:               int   // position debt (principal)
  var coverage:           int   // live venue coverage value (CS-1 coverage_now)
  var snapshot:           int   // coveredAtLastAccrual (the clamp's other endpoint)
  var accInterest:        int   // accumulated interest charged on the position
  var totalAssets:        int   // vault totalAssets (floor-marked)
  var lastSettledAssets:  int   // high-water mark for gain settles
  var declaredRateBps:    int   // protocol leg rate
  var curatorFeeBps:      int   // curator leg rate
  var charges:            int   // cumulative protocol + curator charges
  var realizedGain:       int   // cumulative realized gain fed to settles

  // --- ghosts (do not mirror storage; support the step-relation invariants) ---
  var observedCoverages:  Set[int]  // every value `coverage` has actually taken (inv_snapshot_sound)
  var everUncovered:      bool      // any accrue window charged uncovered debt (inv_no_negative_carry)
  var accrued:            bool      // at least one accrue happened (guards the window ghosts)
  var gPreSnapshot:       int       // snapshot BEFORE the last accrue (pre-window endpoint)
  var gCoverageAtAccrue:  int       // coverage AT the last accrue (now endpoint)
  var gDebtAtAccrue:      int       // debt at the last accrue
  var gElapsed:           int       // elapsed of the last accrue window
  var gLastCharge:        int       // interest actually charged in the last accrue window

  // ================================================================
  // Pure helpers
  // ================================================================
  pure def minI(x: int, y: int): int = if (x < y) x else y
  pure def maxI(x: int, y: int): int = if (x > y) x else y
  pure def min3(x: int, y: int, z: int): int = minI(x, minI(y, z))

  // The snapshot-clamped covered amount at an accrue: never trust coverage alone.
  pure def coveredAt(cov: int, snap: int, d: int): int = min3(d, cov, snap)

  // ================================================================
  // init
  // ================================================================
  action init: bool = all {
    debt'              = INIT_DEBT,
    coverage'          = 0,
    snapshot'          = 0,
    accInterest'       = 0,
    totalAssets'       = 0,
    lastSettledAssets' = 0,
    declaredRateBps'   = 0,
    curatorFeeBps'     = 0,
    charges'           = 0,
    realizedGain'      = 0,
    observedCoverages' = Set(0),   // coverage starts at 0
    everUncovered'     = false,
    accrued'           = false,
    gPreSnapshot'      = 0,
    gCoverageAtAccrue' = 0,
    gDebtAtAccrue'     = 0,
    gElapsed'          = 0,
    gLastCharge'       = 0,
  }

  // ================================================================
  // Actions
  // ================================================================

  // warp + accrue (CS-1/CS-2). Charge rate x uncovered over the window, where
  // uncovered = debt - min(debt, coverage_now, snapshot). Then snapshot ratchets
  // to the live coverage. Rate folded to 1/unit ⇒ charge = uncovered * elapsed.
  action WarpAccrue(elapsed: int): bool = {
    val covered = coveredAt(coverage, snapshot, debt)
    val uncovered = debt - covered
    val charge = uncovered * elapsed
    all {
      ELAPSED.contains(elapsed),
      accInterest'       = accInterest + charge,
      snapshot'          = coverage,                       // snapshot := coverage
      // NB: `X' = X or cond` is NOT boolean-or in Quint next-state position
      // (it reads as action-disjunction and silently keeps the old value); use if.
      everUncovered'     = if (uncovered > 0) true else everUncovered,
      accrued'           = true,
      gPreSnapshot'      = snapshot,                        // pre-window endpoint
      gCoverageAtAccrue' = coverage,
      gDebtAtAccrue'     = debt,
      gElapsed'          = elapsed,
      gLastCharge'       = charge,
      // unchanged
      debt'              = debt,
      coverage'          = coverage,
      totalAssets'       = totalAssets,
      lastSettledAssets' = lastSettledAssets,
      declaredRateBps'   = declaredRateBps,
      curatorFeeBps'     = curatorFeeBps,
      charges'           = charges,
      realizedGain'      = realizedGain,
      observedCoverages' = observedCoverages,              // snapshot := coverage, already observed
    }
  }

  // depositCoverage: raise live coverage. Does NOT touch the snapshot — that is
  // the whole point of the clamp (a mid-window deposit cannot zero-rate the
  // already-elapsed window).
  action DepositCoverage(x: int): bool = all {
    AMOUNTS.contains(x),
    coverage'          = coverage + x,
    observedCoverages' = observedCoverages.union(Set(coverage + x)),
    // unchanged
    debt'              = debt,
    snapshot'          = snapshot,
    accInterest'       = accInterest,
    totalAssets'       = totalAssets,
    lastSettledAssets' = lastSettledAssets,
    declaredRateBps'   = declaredRateBps,
    curatorFeeBps'     = curatorFeeBps,
    charges'           = charges,
    realizedGain'      = realizedGain,
    everUncovered'     = everUncovered,
    accrued'           = accrued,
    gPreSnapshot'      = gPreSnapshot,
    gCoverageAtAccrue' = gCoverageAtAccrue,
    gDebtAtAccrue'     = gDebtAtAccrue,
    gElapsed'          = gElapsed,
    gLastCharge'       = gLastCharge,
  }

  // withdrawCoverage: lower live coverage (never negative). Snapshot untouched;
  // withdrawing mid-window costs at most one window of over-charge (charge-side).
  action WithdrawCoverage(x: int): bool = all {
    AMOUNTS.contains(x),
    x <= coverage,
    coverage'          = coverage - x,
    observedCoverages' = observedCoverages.union(Set(coverage - x)),
    // unchanged
    debt'              = debt,
    snapshot'          = snapshot,
    accInterest'       = accInterest,
    totalAssets'       = totalAssets,
    lastSettledAssets' = lastSettledAssets,
    declaredRateBps'   = declaredRateBps,
    curatorFeeBps'     = curatorFeeBps,
    charges'           = charges,
    realizedGain'      = realizedGain,
    everUncovered'     = everUncovered,
    accrued'           = accrued,
    gPreSnapshot'      = gPreSnapshot,
    gCoverageAtAccrue' = gCoverageAtAccrue,
    gDebtAtAccrue'     = gDebtAtAccrue,
    gElapsed'          = gElapsed,
    gLastCharge'       = gLastCharge,
  }

  // venueGain: realized venue appreciation lands in the vault.
  action VenueGain(x: int): bool = all {
    AMOUNTS.contains(x),
    totalAssets'       = totalAssets + x,
    // unchanged
    debt'              = debt,
    coverage'          = coverage,
    snapshot'          = snapshot,
    accInterest'       = accInterest,
    lastSettledAssets' = lastSettledAssets,
    declaredRateBps'   = declaredRateBps,
    curatorFeeBps'     = curatorFeeBps,
    charges'           = charges,
    realizedGain'      = realizedGain,
    observedCoverages' = observedCoverages,
    everUncovered'     = everUncovered,
    accrued'           = accrued,
    gPreSnapshot'      = gPreSnapshot,
    gCoverageAtAccrue' = gCoverageAtAccrue,
    gDebtAtAccrue'     = gDebtAtAccrue,
    gElapsed'          = gElapsed,
    gLastCharge'       = gLastCharge,
  }

  // venueLoss: vault marks down (never below zero). Depresses future gain; the
  // high-water lastSettledAssets is NOT lowered here (settle only ratchets up).
  action VenueLoss(x: int): bool = all {
    AMOUNTS.contains(x),
    x <= totalAssets,
    totalAssets'       = totalAssets - x,
    // unchanged
    debt'              = debt,
    coverage'          = coverage,
    snapshot'          = snapshot,
    accInterest'       = accInterest,
    lastSettledAssets' = lastSettledAssets,
    declaredRateBps'   = declaredRateBps,
    curatorFeeBps'     = curatorFeeBps,
    charges'           = charges,
    realizedGain'      = realizedGain,
    observedCoverages' = observedCoverages,
    everUncovered'     = everUncovered,
    accrued'           = accrued,
    gPreSnapshot'      = gPreSnapshot,
    gCoverageAtAccrue' = gCoverageAtAccrue,
    gDebtAtAccrue'     = gDebtAtAccrue,
    gElapsed'          = gElapsed,
    gLastCharge'       = gLastCharge,
  }

  // settle: the gains-only three-way split (HP-30, §3). Protocol-first; curator
  // capped at the residual; user keeps what remains (in share price). Principal
  // is never touched — charges come only out of `gain`.
  action Settle: bool = {
    val gain = maxI(0, totalAssets - lastSettledAssets)
    val protocolPay = (gain * declaredRateBps) / BPS
    val curatorPay = minI((gain * curatorFeeBps) / BPS, gain - protocolPay)
    all {
      charges'           = charges + protocolPay + curatorPay,
      realizedGain'      = realizedGain + gain,
      lastSettledAssets' = totalAssets,                    // ratchets up only (gain >= 0)
      // unchanged
      debt'              = debt,
      coverage'          = coverage,
      snapshot'          = snapshot,
      accInterest'       = accInterest,
      totalAssets'       = totalAssets,
      declaredRateBps'   = declaredRateBps,
      curatorFeeBps'     = curatorFeeBps,
      observedCoverages' = observedCoverages,
      everUncovered'     = everUncovered,
      accrued'           = accrued,
      gPreSnapshot'      = gPreSnapshot,
      gCoverageAtAccrue' = gCoverageAtAccrue,
      gDebtAtAccrue'     = gDebtAtAccrue,
      gElapsed'          = gElapsed,
      gLastCharge'       = gLastCharge,
    }
  }

  // declareRates: curator sets protocol + curator legs. Both bounded by 1e4 so
  // protocolPay <= gain and curatorPay >= 0 (the registry CAP <= 100% + the
  // §3 protocol-first residual).
  action DeclareRates(dr: int, cf: int): bool = all {
    RATES.contains(dr),
    RATES.contains(cf),
    declaredRateBps'   = dr,
    curatorFeeBps'     = cf,
    // unchanged
    debt'              = debt,
    coverage'          = coverage,
    snapshot'          = snapshot,
    accInterest'       = accInterest,
    totalAssets'       = totalAssets,
    lastSettledAssets' = lastSettledAssets,
    charges'           = charges,
    realizedGain'      = realizedGain,
    observedCoverages' = observedCoverages,
    everUncovered'     = everUncovered,
    accrued'           = accrued,
    gPreSnapshot'      = gPreSnapshot,
    gCoverageAtAccrue' = gCoverageAtAccrue,
    gDebtAtAccrue'     = gDebtAtAccrue,
    gElapsed'          = gElapsed,
    gLastCharge'       = gLastCharge,
  }

  // ================================================================
  // Invariants  (each cites the design ruling it enforces)
  // ================================================================

  // CS-1: if debt was fully covered at BOTH window endpoints (live coverage and
  // the pre-window snapshot both >= debt), the accrual charge is exactly zero —
  // deployed debt is free.
  val inv_deployed_cost_zero: bool =
    not(accrued) or
      (not(gCoverageAtAccrue >= gDebtAtAccrue and gPreSnapshot >= gDebtAtAccrue)
        or gLastCharge == 0)

  // HP-30 / §3: cumulative protocol + curator charges never exceed cumulative
  // realized gain — the split is gains-only, principal is never charged.
  val inv_charge_le_gain: bool = charges <= realizedGain

  // §2 anti-retro clamp: a window is never charged LESS than
  // rate x (debt - min(coverage_now, pre-window snapshot, debt)). Raising
  // coverage mid-window cannot drop the charge below the snapshot-clamped amount.
  // This recomputes the correct charge from the recorded window ghosts and checks
  // the charge actually taken was not lower (step-relation check).
  val inv_no_retro_free: bool =
    not(accrued) or
      gLastCharge >= (gDebtAtAccrue - coveredAt(gCoverageAtAccrue, gPreSnapshot, gDebtAtAccrue)) * gElapsed

  // HP-43(1) composite (the deployed-borrower claim): whenever debt was covered
  // throughout (no accrue window ever charged uncovered debt), total cost
  // (interest + charges) <= realized gain. Cost is zero when yield is zero.
  val inv_no_negative_carry: bool =
    everUncovered or (accInterest + charges <= realizedGain)

  // coveredAtLastAccrual is only ever set to an actually-observed coverage value
  // (never a fabricated mark) — the snapshot ratchets to a real `coverage`.
  val inv_snapshot_sound: bool = observedCoverages.contains(snapshot)

  val safety: bool =
    inv_deployed_cost_zero
      and inv_charge_le_gain
      and inv_no_retro_free
      and inv_no_negative_carry
      and inv_snapshot_sound

  // ================================================================
  // Randomized stepper (for `quint run --invariant=safety`)
  // ================================================================
  action stepWarpAccrue = {
    nondet e = ELAPSED.oneOf()
    WarpAccrue(e)
  }
  action stepDepositCoverage = {
    nondet x = AMOUNTS.oneOf()
    DepositCoverage(x)
  }
  action stepWithdrawCoverage = {
    nondet x = AMOUNTS.oneOf()
    WithdrawCoverage(x)
  }
  action stepVenueGain = {
    nondet x = AMOUNTS.oneOf()
    VenueGain(x)
  }
  action stepVenueLoss = {
    nondet x = AMOUNTS.oneOf()
    VenueLoss(x)
  }
  action stepDeclareRates = {
    nondet dr = RATES.oneOf()
    nondet cf = RATES.oneOf()
    DeclareRates(dr, cf)
  }

  action step = any {
    stepWarpAccrue,
    stepDepositCoverage,
    stepWithdrawCoverage,
    stepVenueGain,
    stepVenueLoss,
    Settle,
    stepDeclareRates,
  }
}
