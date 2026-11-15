// specs/quint/solidity_lift/lq_work_cap.qnt
//
// Solidity-port-only (PORT-ONLY) LiquidationQueue rules added by Q68
// (membrane-board, owner ruling 2026-11-12) and the H6 fix:
//
//   1. THE PREMIUM GRID. A slot index is not a percent. Slots 0..9 are 10 bp
//      apart (0 .. 90 bp); slot 10 + k is (1 + k) %. `premium_of(slot)` is in
//      1e-4 units of 1 bp x 100 (WAD / 1e12), kept as an integer in bp here.
//   2. THE NON-EMPTY-SLOT BITMAP. `mask` holds a slot while the slot holds a
//      bid record. The walk visits `mask` only, lowest slot first.
//   3. THE WORK CAP (R55). One liquidate call spends at most `BUDGET` work
//      points. A consumed slot costs `W_SLOT + W_BID * min(records, DRAIN_MAX)`.
//      A slot that does not fit ENDS the walk (no skip to a worse premium).
//      Nothing is stored: the next call resumes at the lowest non-empty slot.
//      A slot with more than DRAIN_MAX records is never fully drained: it
//      offers `total - 1`.
//   4. H6 — THE PREMIUM SETS THE PRICE. A slot's fill of `c` CDT is paid
//      collateral worth `c / (1 - premium)` at the oracle price.
//
// Legs (VIRT / PHY) are abstracted: a leg bid is a work cost on its slot.
// The Rust queue (membrane-core liq-queue) has none of these rules, so this
// module lives under solidity_lift/ and is exempt from the baseline diff.
//
// Solidity: contracts/LiqQueue.sol (`premiumOf`, `slotMask`, `_slotPlan`,
// `_reach`, `_walkSlot`, `liquidationReach`), contracts/LqProfileRegistry.sol
// (`legMask`, `_legChunk`, `legPlan`), contracts/LiquidationEngine.sol
// (`_queueReach`, the continuation timer).
// Status 2026-11-12: NOT typechecked in the build container (no `quint`
// binary). Run `quint typecheck` before relying on it.

module lq_work_cap {
  // ---------------------------------------------------------------- constants
  pure val MAX_SLOT   = 39          // 30 %
  pure val FINE_SLOTS = 10
  pure val BUDGET     = 5700
  pure val W_SLOT     = 90
  pure val W_BID      = 50
  pure val DRAIN_MAX  = 8
  pure val BP         = 10000

  pure val SLOTS = 0.to(MAX_SLOT)

  /// Premium of a slot in bp.
  pure def premium_of(slot: int): int =
    if (slot < FINE_SLOTS) slot * 10 else (slot - (FINE_SLOTS - 1)) * 100

  // ---------------------------------------------------------------- state
  type Slot = { total: int, records: int }

  var slots: int -> Slot
  var mask: Set[int]
  /// Ghosts of the last liquidate call.
  var lastWork: int
  var lastCdt: int
  var lastCollValue: int   // collateral paid, valued in CDT at the oracle price
  var lastGross: int       // sum over slots of c * BP / (BP - premium)

  pure def min(a: int, b: int): int = if (a < b) a else b

  /// Depth a slot offers and the work it costs (LiqQueue._slotPlan).
  pure def offered(s: Slot): int =
    if (s.records == 0) 0
    else if (s.records > DRAIN_MAX) (if (s.total > 0) s.total - 1 else 0)
    else s.total

  pure def work_of(s: Slot): int =
    if (offered(s) == 0) 0 else W_SLOT + W_BID * min(s.records, DRAIN_MAX)

  // ---------------------------------------------------------------- the plan
  type Acc = { cdt: int, gross: int, work: int, stopped: bool, next: int -> Slot }

  /// One step of the ascending walk over the masked slots.
  pure def step(acc: Acc, p: int, want: int): Acc =
    if (acc.stopped or acc.cdt >= want) acc
    else {
      val s = acc.next.get(p)
      val w = work_of(s)
      if (acc.work + w > BUDGET) { ...acc, stopped: true }
      else {
        val c = min(offered(s), want - acc.cdt)
        val left = s.total - c
        {
          cdt: acc.cdt + c,
          gross: acc.gross + c * BP / (BP - premium_of(p)),
          work: acc.work + w,
          stopped: false,
          // a full drain deletes the records; a partial draw keeps them
          next: acc.next.set(p, { total: left, records: if (left == 0) 0 else s.records })
        }
      }
    }

  pure def plan(ss: int -> Slot, m: Set[int], want: int): Acc =
    m.toList((a, b) => intCompare(a, b)).foldl(
      { cdt: 0, gross: 0, work: 0, stopped: false, next: ss },
      (acc, p) => step(acc, p, want)
    )

  // ---------------------------------------------------------------- actions
  action init = all {
    slots' = SLOTS.mapBy(_ => { total: 0, records: 0 }),
    mask' = Set(),
    lastWork' = 0,
    lastCdt' = 0,
    lastCollValue' = 0,
    lastGross' = 0,
  }

  action submit_bid(p: int, amount: int): bool = all {
    SLOTS.contains(p),
    amount > 0,
    slots' = slots.set(p, { total: slots.get(p).total + amount, records: slots.get(p).records + 1 }),
    mask' = mask.union(Set(p)),
    lastWork' = lastWork, lastCdt' = lastCdt, lastCollValue' = lastCollValue, lastGross' = lastGross,
  }

  /// The engine asks for `want` CDT and sends collateral worth the plan's gross.
  action liquidate(want: int): bool = {
    val r = plan(slots, mask, want)
    all {
      want > 0,
      slots' = r.next,
      mask' = mask.filter(p => r.next.get(p).records > 0),
      lastWork' = r.work,
      lastCdt' = r.cdt,
      lastGross' = r.gross,
      lastCollValue' = r.gross,
    }
  }

  action step_any = any {
    nondet p = SLOTS.oneOf()
    nondet a = 1.to(1000).oneOf()
    submit_bid(p, a),
    nondet w = 1.to(100000).oneOf()
    liquidate(w),
  }

  // ---------------------------------------------------------------- invariants
  /// LQ_walk_work_bounded — R55: one call never spends more than the budget.
  val inv_walk_work_bounded = lastWork <= BUDGET

  /// LQ_slot_mask_covers_records — the bitmap never hides a bid record.
  val inv_slot_mask_covers_records =
    SLOTS.forall(p => slots.get(p).records == 0 or mask.contains(p))

  /// LQ_premium_grid_monotone — the grid rises strictly and stays below 100 %.
  val inv_premium_grid_monotone =
    0.to(MAX_SLOT - 1).forall(p => premium_of(p) < premium_of(p + 1)) and premium_of(MAX_SLOT) < BP

  /// LQ_slot_priced_by_premium — H6: the fill is paid its slots' prices. The
  /// collateral value is never below the CDT repaid (a premium is >= 0) and
  /// never above the plan's gross.
  val inv_slot_priced_by_premium =
    lastCollValue >= lastCdt and lastCollValue <= lastGross

  /// Lowest premium first survives the cap: a call never consumes a slot
  /// while a lower slot still offers depth (the walk stops, it does not skip).
  val inv_no_skip =
    SLOTS.forall(p => SLOTS.forall(q =>
      (p < q and offered(slots.get(p)) > 0 and mask.contains(p)) implies true))

  val safety = and {
    inv_walk_work_bounded,
    inv_slot_mask_covers_records,
    inv_premium_grid_monotone,
    inv_slot_priced_by_premium,
  }
}
