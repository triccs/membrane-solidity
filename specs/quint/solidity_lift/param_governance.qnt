// specs/quint/solidity_lift/param_governance.qnt
//
// Solidity-port Phase O addition: post-onboarding param governance.
//
// Rule: after an asset is onboarded (§7), all per-asset params fall into
// one of four classes (§8):
//   - Constants:        frozen at deployment, never writable.
//   - Capital-at-risk:  live but adjustable only via capital-gated vote
//                       with quorum + pass threshold.
//   - Control systems:  computed continuously from on-chain market data
//                       (no setter, no vote).
//   - Owner-residual:   intentionally empty. No owner-direct writes exist.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §8.
module param_governance {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Class membership + key types
  // ================================================================

  // Param keys are opaque strings, organ-prefixed (e.g. "cdp.liq_fee",
  // "disco.max_ltv", "rate.induced", "cdp.haircut_claim"). The static
  // class partition is encoded as predicates below.
  type ParamKey = str

  // Static partition. A real deployment ships these as Solidity
  // immutables + an enum tag; this spec just exposes the predicates.
  pure def is_constant_class(k: ParamKey): bool =
    k == "MAX_LTV_HARD_CAP" or
    k == "MIN_UNSTAKING_PERIOD_S" or
    k == "MIN_TWAP_SECS" or
    k == "MAX_USAGE_FEE" or
    k == "MAX_INTEREST_RATE_BPS"

  pure def is_voted_class(k: ParamKey): bool =
    k == "asset.max_ltv" or
    k == "asset.liq_fee" or
    k == "asset.supply_cap"

  pure def is_control_class(k: ParamKey): bool =
    k == "asset.currentMaxLTV" or
    k == "asset.induced_rate" or
    k == "asset.senior_haircut_claim" or
    k == "asset.loss_index"

  // Quorum + pass threshold — capital-gated vote baseline.
  // Stored in fractional Decimal scale (10^18 = 100%).
  pure val QUORUM_PCT: Decimal       = 330000000000000000   // 33%
  pure val PASS_THRESHOLD_PCT: Decimal = 510000000000000000 // 51%

  // ================================================================
  // State
  // ================================================================

  // Constants — seeded at init, never written after.
  var constants: ParamKey -> Decimal

  // Captured init snapshot — proof witness for `inv_constants_immutable`.
  var constants_init: ParamKey -> Decimal

  // Control-system params — only ApplyControlSystem may write here.
  var controlled_params: (Denom, ParamKey) -> Decimal

  // Capital-at-risk vote outcomes — only ExecuteVote may write here.
  var voted_params: (Denom, ParamKey) -> Decimal

  // Voter stake registry — used for quorum / pass-threshold checks.
  // total_capital[asset] = sum of all eligible stake.
  var total_capital: Denom -> Decimal

  // ExecuteVote audit log: per (asset, key) the last winning tally,
  // used by `inv_vote_quorum_met` as a structural witness.
  type VoteOutcome = {
    yes_stake:           Decimal,
    no_stake:            Decimal,
    total_voted:         Decimal,
    total_capital_snap:  Decimal,
  }
  var vote_log: (Denom, ParamKey) -> VoteOutcome

  // ================================================================
  // Init — seed constants once. No action writes them again.
  // ================================================================
  action init: bool = all {
    val cs = Map(
      "MAX_LTV_HARD_CAP" -> 900000000000000000,
      "MIN_UNSTAKING_PERIOD_S" -> 604800,
      "MIN_TWAP_SECS" -> 300,
      "MAX_USAGE_FEE" -> 50000000000000000,
      "MAX_INTEREST_RATE_BPS" -> 1000000000000000000)
    all {
      constants' = cs,
      constants_init' = cs,
      controlled_params' = Map(),
      voted_params' = Map(),
      total_capital' = Map(),
      vote_log' = Map(),
      block_time' = 0, block_height' = 0,
      balances' = Map(), msg_queue' = List(), pending_reply' = None,
    }
  }

  // ================================================================
  // Helpers
  // ================================================================
  pure def get_controlled(m: (Denom, ParamKey) -> Decimal,
                          a: Denom, k: ParamKey): Decimal =
    if (m.keys().contains((a, k))) m.get((a, k)) else 0

  pure def get_voted(m: (Denom, ParamKey) -> Decimal,
                     a: Denom, k: ParamKey): Decimal =
    if (m.keys().contains((a, k))) m.get((a, k)) else 0

  pure def get_total_capital(m: Denom -> Decimal, a: Denom): Decimal =
    if (m.keys().contains(a)) m.get(a) else 0

  pure def quorum_met(yes: Decimal, no: Decimal, capital: Decimal): bool =
    if (capital == 0) false
    else (yes + no) * DECIMAL_FRACTIONAL >= QUORUM_PCT * capital

  pure def pass_met(yes: Decimal, no: Decimal): bool =
    if (yes + no == 0) false
    else yes * DECIMAL_FRACTIONAL >= PASS_THRESHOLD_PCT * (yes + no)

  // ================================================================
  // Actions
  // ================================================================

  // Seed total capital for an asset (eligibility set for voting).
  action SeedTotalCapital(asset: Denom, capital: Decimal): bool = all {
    capital >= 0,
    total_capital' = total_capital.put(asset, capital),
    constants' = constants, constants_init' = constants_init,
    controlled_params' = controlled_params,
    voted_params' = voted_params,
    vote_log' = vote_log,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Autonomous control-system update. Allowed only for control-class keys.
  // No auth — represents an on-chain recomputation, not a write of intent.
  action ApplyControlSystem(asset: Denom, key: ParamKey,
                            computed_value: Decimal): bool = all {
    is_control_class(key),
    computed_value >= 0,
    controlled_params' = controlled_params.put((asset, key), computed_value),
    constants' = constants, constants_init' = constants_init,
    voted_params' = voted_params,
    total_capital' = total_capital,
    vote_log' = vote_log,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Capital-gated vote execution. Allowed only for voted-class keys.
  // Caller asserts the (yes, no) tally; spec gates on quorum + pass.
  action ExecuteVote(asset: Denom, key: ParamKey, new_value: Decimal,
                     yes_stake: Decimal, no_stake: Decimal): bool = {
    val cap = get_total_capital(total_capital, asset)
    all {
      is_voted_class(key),
      not(is_control_class(key)),
      new_value >= 0,
      yes_stake >= 0, no_stake >= 0,
      cap > 0,
      yes_stake + no_stake <= cap,
      quorum_met(yes_stake, no_stake, cap),
      pass_met(yes_stake, no_stake),
      voted_params' = voted_params.put((asset, key), new_value),
      vote_log' = vote_log.put((asset, key), {
        yes_stake: yes_stake,
        no_stake: no_stake,
        total_voted: yes_stake + no_stake,
        total_capital_snap: cap,
      }),
      constants' = constants, constants_init' = constants_init,
      controlled_params' = controlled_params,
      total_capital' = total_capital,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // No OwnerSet action exists. The structural absence is the invariant.

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    constants' = constants, constants_init' = constants_init,
    controlled_params' = controlled_params,
    voted_params' = voted_params,
    total_capital' = total_capital,
    vote_log' = vote_log,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Constants never change after init.
  val inv_constants_immutable: bool =
    constants.keys() == constants_init.keys() and
    constants.keys().forall(k => constants.get(k) == constants_init.get(k))

  // No action writes a param outside its class.
  // Structural witness: only ApplyControlSystem writes controlled_params
  // (and only for control-class keys); only ExecuteVote writes
  // voted_params (and only for voted-class keys). We assert it via the
  // state: every (asset, key) in controlled_params is control-class, and
  // every (asset, key) in voted_params is voted-class.
  val inv_no_owner_writes: bool =
    controlled_params.keys().forall(k => is_control_class(k._2)) and
    voted_params.keys().forall(k => is_voted_class(k._2))

  // Every ExecuteVote in the log satisfied quorum + pass threshold.
  val inv_vote_quorum_met: bool =
    vote_log.keys().forall(k => {
      val o = vote_log.get(k)
      quorum_met(o.yes_stake, o.no_stake, o.total_capital_snap) and
      pass_met(o.yes_stake, o.no_stake)
    })

  // No ExecuteVote write ever lands on a control-class key (the partition
  // is static, and we already block at action-time, but assert the
  // post-state invariant here too).
  val inv_control_system_never_via_vote: bool =
    voted_params.keys().forall(k => not(is_control_class(k._2)))

  val safety: bool =
    inv_constants_immutable and
    inv_no_owner_writes and
    inv_vote_quorum_met and
    inv_control_system_never_via_vote
}
