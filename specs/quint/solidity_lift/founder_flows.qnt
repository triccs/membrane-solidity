// specs/quint/solidity_lift/founder_flows.qnt
//
// Solidity-port-only founder revenue skim (RevenueDistributor STEP D-2.5).
// No Rust analogue: the Rust "promises" mechanism (the only off-the-top
// carve in the source of truth) was not ported, and the founder skim
// occupies that vacant slot.
//
// Semantics: while `block_time < founder_expiry` (STRICT <, so the skim is
// already off the same second the founder vest curve completes), 1% of the
// GROSS distributed amount routes to the FounderRevenue contract, and the
// remaining 99% flows through the existing 4-way reserve/disco/junior/senior
// split unchanged (senior absorbs the 4-way rounding dust, RDP-20).
//
// Switch (Q189, Q191): the founder can turn the skim off and back on
// (`RevenueDistributor.setFounderSkimOff`, callable only by the founder
// vault). The switch is read when revenue is DISTRIBUTED, not when it
// accrues. While it is off the whole gross amount goes to the 4-way split.
//
// The founder VEST side lives in organs/vesting.qnt (WithdrawFounderUnlocked,
// inv_founder_minted_under_max_basis); this module models the amount-level
// revenue carve + expiry coupling that the Rust-shaped organ spec
// (organs/revenue_distributor.qnt) cannot express.
module founder_flows {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // Mirrors contracts/lib/Constants.sol.
  pure val FOUNDER_REVENUE_RATIO: Decimal = 10000000000000000    // 1e16 = 1%
  pure val FOUNDER_VEST_DURATION_S: int = 126144000              // 4 * 365 days

  // Default 4-way split (post-skim remainder; senior absorbs dust).
  pure val RESERVE_RATIO: Decimal = 40000000000000000            // 4%
  pure val DISCO_RATIO: Decimal   = 160000000000000000           // 16%
  pure val JUNIOR_RATIO: Decimal  = 640000000000000000           // 64%

  type DistributionRecord = {
    gross: Uint128,
    founder_portion: Uint128,
    reserve_portion: Uint128,
    disco_portion: Uint128,
    junior_portion: Uint128,
    senior_portion: Uint128,
    at: Timestamp,
    skim_off: bool,
  }

  var founder_recipient: Option[Addr]   // None => skim disabled
  var founder_expiry: Timestamp         // founderVestStart + FOUNDER_VEST_DURATION_S
  var founder_skim_off: bool            // the founder's own switch (Q189, Q191)
  var total_skimmed: Uint128
  var records: List[DistributionRecord]

  action init(recipient: Option[Addr], expiry: Timestamp): bool = all {
    founder_recipient' = recipient,
    founder_expiry' = expiry,
    founder_skim_off' = false,
    total_skimmed' = 0,
    records' = List(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // Floored ratio cut — mirrors MembraneMath.feeSplit's `fee` leg
  // (Lean: FeeSplit.fee_split_exact gives fee + (n - fee) == n).
  pure def fee_floor(d: Decimal, n: Uint128): Uint128 =
    (n * d) / DECIMAL_FRACTIONAL

  // --- distribute() STEPs D-2.5 + D-3, amount level ---
  action Distribute(gross: Uint128): bool = {
    val active: bool =
      founder_recipient != None and block_time < founder_expiry and not(founder_skim_off)
    val founder_portion: Uint128 =
      if (active) fee_floor(FOUNDER_REVENUE_RATIO, gross) else 0
    val rem: Uint128 = gross - founder_portion
    val reserve_p: Uint128 = fee_floor(RESERVE_RATIO, rem)
    val disco_p: Uint128   = fee_floor(DISCO_RATIO, rem)
    val junior_p: Uint128  = fee_floor(JUNIOR_RATIO, rem)
    val senior_p: Uint128  = rem - reserve_p - disco_p - junior_p   // dust absorber
    all {
      gross > 0,
      total_skimmed' = total_skimmed + founder_portion,
      records' = records.append({
        gross: gross,
        founder_portion: founder_portion,
        reserve_portion: reserve_p,
        disco_portion: disco_p,
        junior_portion: junior_p,
        senior_portion: senior_p,
        at: block_time,
        skim_off: founder_skim_off,
      }),
      founder_recipient' = founder_recipient,
      founder_expiry' = founder_expiry,
      founder_skim_off' = founder_skim_off,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  action AdvanceTime(dt: int): bool = all {
    dt > 0,
    advance_time(dt),
    founder_recipient' = founder_recipient,
    founder_expiry' = founder_expiry,
    founder_skim_off' = founder_skim_off,
    total_skimmed' = total_skimmed,
    records' = records,
  }

  // setFounderSkimOff(off): only the founder vault may call it, so the
  // action exists only when a recipient is set. A toggle: on and off, any
  // number of times.
  action SetFounderSkimOff(off: bool): bool = all {
    founder_recipient != None,
    founder_skim_off' = off,
    founder_recipient' = founder_recipient,
    founder_expiry' = founder_expiry,
    total_skimmed' = total_skimmed,
    records' = records,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Exact conservation of every distribution: skim + 4-way == gross.
  val inv_founder_skim_conserved: bool =
    records.indices().forall(i => {
      val r = records[i]
      r.founder_portion + r.reserve_portion + r.disco_portion +
        r.junior_portion + r.senior_portion == r.gross
    })

  // Auto-expiry: no skim at or after the expiry timestamp.
  val inv_founder_skim_expired: bool =
    records.indices().forall(i => {
      val r = records[i]
      (r.at >= founder_expiry) implies (r.founder_portion == 0)
    })

  // The skim never exceeds the floored 1% of gross.
  val inv_founder_skim_bounded: bool =
    records.indices().forall(i =>
      records[i].founder_portion <=
        fee_floor(FOUNDER_REVENUE_RATIO, records[i].gross))

  // Disabled recipient => nothing ever skimmed.
  val inv_founder_skim_disabled: bool =
    founder_recipient != None or total_skimmed == 0

  // Switched off => that distribution skims nothing.
  val inv_founder_skim_switched_off: bool =
    records.indices().forall(i =>
      records[i].skim_off implies (records[i].founder_portion == 0))

  val safety: bool =
    inv_founder_skim_conserved and
    inv_founder_skim_expired and
    inv_founder_skim_bounded and
    inv_founder_skim_disabled and
    inv_founder_skim_switched_off
}
