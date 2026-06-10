// specs/quint/solidity_lift/onboarding_borrow_cap.qnt
//
// Solidity-port enhancement #4.
//
// Rule: while `block_time < onboarding_window_end[asset]`,
//   IncreaseDebt(asset, amount)  requires
//     total_borrowed_against(asset) + amount <= lent_into_tranche(asset)
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §3.
module onboarding_borrow_cap {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  type AssetRecord = {
    onboarding_window_end: Timestamp,
  }

  // ================================================================
  // State
  // ================================================================
  var assets:                   Denom -> AssetRecord
  var total_borrowed_against:   Denom -> Uint128
  var lent_into_tranche:        Denom -> Uint128

  action init: bool = all {
    assets' = Map(),
    total_borrowed_against' = Map(),
    lent_into_tranche' = Map(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  pure def has_asset(m: Denom -> AssetRecord, a: Denom): bool =
    m.keys().contains(a)

  pure def get_amt(m: Denom -> Uint128, a: Denom): Uint128 =
    if (m.keys().contains(a)) m.get(a) else 0

  pure def in_window(rec: AssetRecord, now: Timestamp): bool =
    now < rec.onboarding_window_end

  // ================================================================
  // Add asset + tranche-deposit + IncreaseDebt
  // ================================================================
  action AddAssetAutonomous(asset: Denom): bool = all {
    not(has_asset(assets, asset)),
    assets' = assets.put(asset, {
      onboarding_window_end: block_time + 7776000,
    }),
    total_borrowed_against' = total_borrowed_against.put(asset, 0),
    lent_into_tranche' = lent_into_tranche.put(asset, 0),
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action TrancheDeposit(asset: Denom, amount: Uint128): bool = all {
    has_asset(assets, asset),
    amount > 0,
    lent_into_tranche' = lent_into_tranche.put(
      asset, get_amt(lent_into_tranche, asset) + amount),
    assets' = assets,
    total_borrowed_against' = total_borrowed_against,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action IncreaseDebt(asset: Denom, amount: Uint128): bool = {
    val rec = assets.get(asset)
    val borrowed_now = get_amt(total_borrowed_against, asset)
    val lent_now = get_amt(lent_into_tranche, asset)
    all {
      has_asset(assets, asset),
      amount > 0,
      // The cap — applies only during the window.
      if (in_window(rec, block_time))
        borrowed_now + amount <= lent_now
      else true,
      total_borrowed_against' = total_borrowed_against.put(asset, borrowed_now + amount),
      assets' = assets,
      lent_into_tranche' = lent_into_tranche,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    assets' = assets,
    total_borrowed_against' = total_borrowed_against,
    lent_into_tranche' = lent_into_tranche,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // While in onboarding window, borrows can never exceed tranche-lent.
  val inv_onboarding_borrows_capped: bool =
    assets.keys().forall(a =>
      val rec = assets.get(a)
      if (in_window(rec, block_time))
        get_amt(total_borrowed_against, a) <= get_amt(lent_into_tranche, a)
      else true
    )

  val safety: bool =
    inv_onboarding_borrows_capped
}
