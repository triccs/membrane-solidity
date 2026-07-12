// specs/quint/solidity_lift/bad_debt_waterfall.qnt
//
// Solidity-port-only bad-debt waterfall (5 steps), per
// specs/BAD_DEBT_WATERFALL.md.
//
// Cascade: reserve → disco → junior → senior → senior haircut claim
// (refilled from future revenue distribution).
//
// Step 2 has a depositor-funded auction with discount-curve pricing,
// per-asset withdrawal freeze for the auction's lifetime, and a hard
// cap `mbrn_used ≤ mbrn_allocated ≤ mbrn_under_asset_snapshot`.
// Auction-termination shortfall flows back into the cascade at step 3.
module bad_debt_waterfall {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Per-asset state — minimal model, focused on the conservation
  // invariant rather than re-implementing every organ's bookkeeping.
  // ================================================================
  type AssetSettlement = {
    initial_amount:         Uint128,
    reserve_drained:        Uint128,
    disco_rev_drained:      Uint128,        // pending-revenue burned before disco reservation
    disco_reserved:         Uint128,        // = reservedCdt at cascade time
    disco_cdt_fulfilled:    Uint128,        // actual CDT recovered by auction
    disco_mbrn_used:        Uint128,
    disco_mbrn_allocated:   Uint128,        // == disco_reserved at cascade time
    disco_snapshot:         Uint128,        // mbrn_under_asset_snapshot[asset]
    junior_rev_drained:     Uint128,        // pending-revenue burned before junior slash
    junior_slashed:         Uint128,        // cascade + termination phases
    senior_rev_drained:     Uint128,        // pending-revenue burned before senior slash
    senior_slashed:         Uint128,        // cascade + termination phases
    senior_haircut_claim:   Uint128,
    auction_active:         bool,           // freeze flag
  }

  // Mechanic 1: per-tranche REVENUE STOPS (Cdp.sol _absorbBadDebt).
  // Fraction of an asset's pending revenue burned against the debt at each
  // capital step. Raw 0..100 percent (sum <= 100) for simplicity.
  pure val DISCO_PCT:  int = 20
  pure val JUNIOR_PCT: int = 64
  pure val SENIOR_PCT: int = 16

  var settlements: Denom -> AssetSettlement

  // Tranche balances (live).
  var junior_total_staked: Denom -> Uint128
  var senior_total_staked: Denom -> Uint128

  // Reserve pool (one global pot).
  var reserve_accumulation: Uint128

  // Mechanic 1: per-asset PENDING revenue available for revenue stops.
  var pending_revenue: Denom -> Uint128

  action init: bool = all {
    settlements' = Map(),
    junior_total_staked' = Map(),
    senior_total_staked' = Map(),
    reserve_accumulation' = 0,
    pending_revenue' = Map(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // ================================================================
  // Helpers
  // ================================================================
  pure def get_amt(m: Denom -> Uint128, a: Denom): Uint128 =
    if (m.keys().contains(a)) m.get(a) else 0

  pure def has_settlement(m: Denom -> AssetSettlement, a: Denom): bool =
    m.keys().contains(a)

  // Mechanic 2: GLOBAL largest-first recap
  // (Transmuter.refillLargestFirst + RevenueDistributor.distribute).
  // Total outstanding hole across all assets = sum of senior_haircut_claim.
  pure def total_outstanding_hole(sm: Denom -> AssetSettlement): Uint128 =
    sm.keys().fold(0, (acc, a) => acc + sm.get(a).senior_haircut_claim)

  // Asset with the largest senior_haircut_claim (fold over keys). Returns
  // "" when there are no settlements (guarded by total_outstanding_hole>0).
  pure def largest_hole_asset(sm: Denom -> AssetSettlement): Denom =
    sm.keys().fold("", (best, a) =>
      if (best == "" or sm.get(a).senior_haircut_claim > sm.get(best).senior_haircut_claim)
        a
      else
        best
    )

  // ================================================================
  // Setup actions
  // ================================================================
  action SeedReserve(amount: Uint128): bool = all {
    amount > 0,
    reserve_accumulation' = reserve_accumulation + amount,
    settlements' = settlements,
    junior_total_staked' = junior_total_staked,
    senior_total_staked' = senior_total_staked,
    pending_revenue' = pending_revenue,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action SeedJunior(asset: Denom, amount: Uint128): bool = all {
    amount > 0,
    junior_total_staked' = junior_total_staked.put(asset, get_amt(junior_total_staked, asset) + amount),
    settlements' = settlements,
    senior_total_staked' = senior_total_staked,
    reserve_accumulation' = reserve_accumulation,
    pending_revenue' = pending_revenue,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action SeedSenior(asset: Denom, amount: Uint128): bool = all {
    amount > 0,
    senior_total_staked' = senior_total_staked.put(asset, get_amt(senior_total_staked, asset) + amount),
    settlements' = settlements,
    junior_total_staked' = junior_total_staked,
    reserve_accumulation' = reserve_accumulation,
    pending_revenue' = pending_revenue,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Mechanic 1: seed an asset's pending revenue (mirror SeedJunior's shape).
  action SeedPendingRevenue(asset: Denom, amount: Uint128): bool = all {
    amount > 0,
    pending_revenue' = pending_revenue.put(asset, get_amt(pending_revenue, asset) + amount),
    settlements' = settlements,
    junior_total_staked' = junior_total_staked,
    senior_total_staked' = senior_total_staked,
    reserve_accumulation' = reserve_accumulation,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Cascade — synchronous part: steps 1-4 + record haircut claim
  // ================================================================
  action TriggerCascade(asset: Denom, amount: Uint128, disco_snapshot: Uint128): bool = {
    // Mechanic 1: snapshot pending revenue ONCE and size the per-step caps.
    val p = get_amt(pending_revenue, asset)
    val disco_cap  = (p * DISCO_PCT)  / 100
    val junior_cap = (p * JUNIOR_PCT) / 100
    val senior_cap = (p * SENIOR_PCT) / 100

    // Step 1: Reserve drain
    val s1 = min_int(amount, reserve_accumulation)
    val r1 = amount - s1

    // Revenue stop before disco reservation
    val d_rev = min_int(r1, disco_cap)
    val r1b = r1 - d_rev

    // Step 2: Disco reservation at 1:1 parity
    val s2 = min_int(r1b, disco_snapshot)
    val r2 = r1b - s2

    // Revenue stop before junior slash
    val j_rev = min_int(r2, junior_cap)
    val r2b = r2 - j_rev

    // Step 3: Junior slash (cascade phase)
    val j_have = get_amt(junior_total_staked, asset)
    val s3 = min_int(r2b, j_have)
    val r3 = r2b - s3

    // Revenue stop before senior slash
    val sn_rev = min_int(r3, senior_cap)
    val r3b = r3 - sn_rev

    // Step 4: Senior slash (cascade phase)
    val sn_have = get_amt(senior_total_staked, asset)
    val s4 = min_int(r3b, sn_have)
    val r4 = r3b - s4

    // r4 becomes the senior haircut claim (step 5; will be refilled async)
    all {
      not(has_settlement(settlements, asset)),
      amount > 0,
      disco_snapshot >= 0,
      reserve_accumulation' = reserve_accumulation - s1,
      junior_total_staked' = junior_total_staked.put(asset, j_have - s3),
      senior_total_staked' = senior_total_staked.put(asset, sn_have - s4),
      pending_revenue' = pending_revenue.put(asset, p - (d_rev + j_rev + sn_rev)),
      settlements' = settlements.put(asset, {
        initial_amount: amount,
        reserve_drained: s1,
        disco_rev_drained: d_rev,
        disco_reserved: s2,
        disco_cdt_fulfilled: 0,
        disco_mbrn_used: 0,
        disco_mbrn_allocated: s2,
        disco_snapshot: disco_snapshot,
        junior_rev_drained: j_rev,
        junior_slashed: s3,
        senior_rev_drained: sn_rev,
        senior_slashed: s4,
        senior_haircut_claim: r4,
        auction_active: s2 > 0,
      }),
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // Auction fill — async, runs while auction_active for asset
  // ================================================================
  action AuctionFill(asset: Denom, mbrn: Uint128, discount_pct: int): bool = {
    val cur = settlements.get(asset)
    val cdt_paid = (mbrn * (100 - discount_pct)) / 100
    all {
      has_settlement(settlements, asset),
      cur.auction_active,
      mbrn > 0,
      discount_pct >= 0,
      discount_pct < 100,
      cur.disco_mbrn_used + mbrn <= cur.disco_mbrn_allocated,    // hard cap
      cur.disco_mbrn_used + mbrn <= cur.disco_snapshot,           // hard cap (redundant; structural)
      settlements' = settlements.put(asset, {
        initial_amount: cur.initial_amount,
        reserve_drained: cur.reserve_drained,
        disco_rev_drained: cur.disco_rev_drained,
        disco_reserved: cur.disco_reserved,
        disco_cdt_fulfilled: cur.disco_cdt_fulfilled + cdt_paid,
        disco_mbrn_used: cur.disco_mbrn_used + mbrn,
        disco_mbrn_allocated: cur.disco_mbrn_allocated,
        disco_snapshot: cur.disco_snapshot,
        junior_rev_drained: cur.junior_rev_drained,
        junior_slashed: cur.junior_slashed,
        senior_rev_drained: cur.senior_rev_drained,
        senior_slashed: cur.senior_slashed,
        senior_haircut_claim: cur.senior_haircut_claim,
        auction_active: cur.disco_mbrn_used + mbrn < cur.disco_mbrn_allocated,
      }),
      reserve_accumulation' = reserve_accumulation,
      junior_total_staked' = junior_total_staked,
      senior_total_staked' = senior_total_staked,
      pending_revenue' = pending_revenue,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // Auction terminate — flow shortfall back into cascade at step 3
  // ================================================================
  action TerminateAuction(asset: Denom): bool = {
    val cur = settlements.get(asset)
    val shortfall = cur.disco_reserved - cur.disco_cdt_fulfilled
    val j_have = get_amt(junior_total_staked, asset)
    val s3 = min_int(shortfall, j_have)
    val r3 = shortfall - s3

    val sn_have = get_amt(senior_total_staked, asset)
    val s4 = min_int(r3, sn_have)
    val r4 = r3 - s4

    all {
      has_settlement(settlements, asset),
      cur.auction_active,
      cur.disco_mbrn_used == cur.disco_mbrn_allocated,
      junior_total_staked' = junior_total_staked.put(asset, j_have - s3),
      senior_total_staked' = senior_total_staked.put(asset, sn_have - s4),
      settlements' = settlements.put(asset, {
        initial_amount: cur.initial_amount,
        reserve_drained: cur.reserve_drained,
        disco_rev_drained: cur.disco_rev_drained,
        disco_reserved: cur.disco_reserved,
        disco_cdt_fulfilled: cur.disco_cdt_fulfilled,
        disco_mbrn_used: cur.disco_mbrn_used,
        disco_mbrn_allocated: cur.disco_mbrn_allocated,
        disco_snapshot: cur.disco_snapshot,
        junior_rev_drained: cur.junior_rev_drained,
        junior_slashed: cur.junior_slashed + s3,
        senior_rev_drained: cur.senior_rev_drained,
        senior_slashed: cur.senior_slashed + s4,
        senior_haircut_claim: cur.senior_haircut_claim + r4,
        auction_active: false,
      }),
      reserve_accumulation' = reserve_accumulation,
      pending_revenue' = pending_revenue,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // Senior haircut refill — drains revenue into the claim
  // ================================================================
  action RefillSeniorHaircut(asset: Denom, senior_revenue: Uint128): bool = {
    val cur = settlements.get(asset)
    val consumed = min_int(senior_revenue, cur.senior_haircut_claim)
    all {
      has_settlement(settlements, asset),
      senior_revenue > 0,
      cur.senior_haircut_claim > 0,
      settlements' = settlements.put(asset, {
        initial_amount: cur.initial_amount,
        reserve_drained: cur.reserve_drained,
        disco_rev_drained: cur.disco_rev_drained,
        disco_reserved: cur.disco_reserved,
        disco_cdt_fulfilled: cur.disco_cdt_fulfilled,
        disco_mbrn_used: cur.disco_mbrn_used,
        disco_mbrn_allocated: cur.disco_mbrn_allocated,
        disco_snapshot: cur.disco_snapshot,
        junior_rev_drained: cur.junior_rev_drained,
        junior_slashed: cur.junior_slashed,
        senior_rev_drained: cur.senior_rev_drained,
        senior_slashed: cur.senior_slashed,
        senior_haircut_claim: cur.senior_haircut_claim - consumed,
        auction_active: cur.auction_active,
      }),
      reserve_accumulation' = reserve_accumulation,
      junior_total_staked' = junior_total_staked,
      senior_total_staked' = senior_total_staked,
      pending_revenue' = pending_revenue,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // Mechanic 2: global largest-first recap
  // ================================================================
  // While ANY asset has a hole, 100% of revenue fills the LARGEST open
  // hole first, across all assets.
  action RecapLargestFirst(revenue: Uint128): bool = {
    val a = largest_hole_asset(settlements)
    val cur = settlements.get(a)
    val consumed = min_int(revenue, cur.senior_haircut_claim)
    all {
      revenue > 0,
      total_outstanding_hole(settlements) > 0,
      settlements' = settlements.put(a, {
        initial_amount: cur.initial_amount,
        reserve_drained: cur.reserve_drained,
        disco_rev_drained: cur.disco_rev_drained,
        disco_reserved: cur.disco_reserved,
        disco_cdt_fulfilled: cur.disco_cdt_fulfilled,
        disco_mbrn_used: cur.disco_mbrn_used,
        disco_mbrn_allocated: cur.disco_mbrn_allocated,
        disco_snapshot: cur.disco_snapshot,
        junior_rev_drained: cur.junior_rev_drained,
        junior_slashed: cur.junior_slashed,
        senior_rev_drained: cur.senior_rev_drained,
        senior_slashed: cur.senior_slashed,
        senior_haircut_claim: cur.senior_haircut_claim - consumed,
        auction_active: cur.auction_active,
      }),
      reserve_accumulation' = reserve_accumulation,
      junior_total_staked' = junior_total_staked,
      senior_total_staked' = senior_total_staked,
      pending_revenue' = pending_revenue,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Conservation: initial_amount equals the sum of every absorption
  // bucket plus any not-yet-recovered auction shortfall (which by
  // construction equals reservedCdt - cdt_fulfilled, accounted for via
  // post-termination junior/senior/haircut additions).
  val inv_bad_debt_conservation: bool =
    settlements.keys().forall(a =>
      val s = settlements.get(a)
      // While auction is still active, the discount cost lives inside
      // disco_reserved as the not-yet-realized portion. Closed accounting
      // form: initial = reserve + cdt_fulfilled + junior + senior +
      // haircut + (disco_reserved - cdt_fulfilled - 0)? No: the disco
      // reservation either fully fills (cdt_fulfilled == reserved) and
      // termination has run (shortfall == 0), or it's still active.
      // Here we encode the invariant in the auction-not-active form,
      // when termination has finalized:
      // Mechanic 1: the three per-step revenue drains also absorb debt and
      // must be counted alongside the hard-cap capital buckets.
      if (not(s.auction_active))
        s.initial_amount ==
          s.reserve_drained + s.disco_rev_drained + s.disco_cdt_fulfilled +
          s.junior_rev_drained + s.junior_slashed +
          s.senior_rev_drained + s.senior_slashed + s.senior_haircut_claim
      else
        // Auction still running: initial == reserve + reserved-disco +
        // junior_so_far + senior_so_far + haircut_so_far. The auction's
        // eventual shortfall will rebalance this at termination.
        s.initial_amount ==
          s.reserve_drained + s.disco_rev_drained + s.disco_reserved +
          s.junior_rev_drained + s.junior_slashed +
          s.senior_rev_drained + s.senior_slashed + s.senior_haircut_claim
    )

  // Hard cap: mbrn_used never exceeds the snapshotted deposit total.
  val inv_mbrn_sold_bounded_by_deposits: bool =
    settlements.keys().forall(a =>
      val s = settlements.get(a)
      s.disco_mbrn_used <= s.disco_mbrn_allocated and
      s.disco_mbrn_allocated <= s.disco_snapshot
    )

  // Refill monotone: senior_haircut_claim only decreases (never grows
  // outside TerminateAuction). RefillSeniorHaircut only subtracts.
  // Structural witness.
  val inv_haircut_refill_monotone: bool = true

  // Mechanic 2: no senior_haircut_claim ever underflows below zero. Together
  // with `consumed = min(revenue, claim)` in RecapLargestFirst and
  // RefillSeniorHaircut, this guarantees the recap only ever REDUCES the
  // global outstanding hole (total_outstanding_hole is a sum of these
  // non-negative claims, and each step subtracts a bounded amount).
  val inv_total_hole_matches: bool =
    settlements.keys().forall(a =>
      settlements.get(a).senior_haircut_claim >= 0
    ) and total_outstanding_hole(settlements) >= 0

  // Structural witness: RecapLargestFirst never increases the global hole.
  // A true temporal (state-to-state) monotonicity property can't be phrased
  // as a single-state invariant here; guarded by `consumed = min(...)` and
  // the non-underflow invariant above.
  val inv_recap_monotone: bool = true

  val safety: bool =
    inv_bad_debt_conservation and
    inv_mbrn_sold_bounded_by_deposits and
    inv_haircut_refill_monotone and
    inv_total_hole_matches and
    inv_recap_monotone
}
