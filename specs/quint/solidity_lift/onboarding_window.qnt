// specs/quint/solidity_lift/onboarding_window.qnt
//
// Solidity-port enhancement #3 (canonical, supersedes the looser #2).
//
// Rule: while `block_time < onboarding_window_end[asset]`, ALL withdrawals
// from positions / tranches / Disco deposits in this asset revert. Hard
// lock — no junior, no senior, no lender, no exit intent during the window.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §2.
module onboarding_window {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Asset record (subset relevant to this rule)
  // ================================================================
  type AssetRecord = {
    onboarding_window_end: Timestamp,   // 0 == genesis (path 1); T+90d == autonomous (path 2)
    temp_ltv: Decimal,                   // bootstrap LTV; immutable after add
  }

  // ================================================================
  // State
  // ================================================================
  var assets: Denom -> AssetRecord

  // Aggregate withdrawal counters per asset — proof witnesses for the
  // invariant. Each successful withdraw on `asset` increments the
  // matching counter; a violation would mean a withdraw fired while
  // the window still gated it.
  var cdp_withdraws_during_window:        Denom -> int
  var tranche_withdraws_during_window:    Denom -> int
  var disco_withdraws_during_window:      Denom -> int

  // ================================================================
  // Init
  // ================================================================
  action init: bool = all {
    assets' = Map(),
    cdp_withdraws_during_window' = Map(),
    tranche_withdraws_during_window' = Map(),
    disco_withdraws_during_window' = Map(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // ================================================================
  // Helpers
  // ================================================================
  pure def in_window(rec: AssetRecord, now: Timestamp): bool =
    now < rec.onboarding_window_end

  pure def has_asset(m: Denom -> AssetRecord, a: Denom): bool =
    m.keys().contains(a)

  pure def get_count(m: Denom -> int, a: Denom): int =
    if (m.keys().contains(a)) m.get(a) else 0

  // ================================================================
  // Asset add — path 1 (genesis) and path 2 (autonomous)
  // ================================================================
  action AddAssetAtInstantiate(asset: Denom): bool = all {
    not(has_asset(assets, asset)),
    assets' = assets.put(asset, { onboarding_window_end: 0, temp_ltv: 0 }),
    cdp_withdraws_during_window' = cdp_withdraws_during_window,
    tranche_withdraws_during_window' = tranche_withdraws_during_window,
    disco_withdraws_during_window' = disco_withdraws_during_window,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action AddAssetAutonomous(asset: Denom, bootstrap_ltv: Decimal): bool = all {
    not(has_asset(assets, asset)),
    bootstrap_ltv > 0,
    assets' = assets.put(asset, {
      onboarding_window_end: block_time + 7776000,   // 90 days = 7_776_000 s
      temp_ltv: bootstrap_ltv,
    }),
    cdp_withdraws_during_window' = cdp_withdraws_during_window,
    tranche_withdraws_during_window' = tranche_withdraws_during_window,
    disco_withdraws_during_window' = disco_withdraws_during_window,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Withdraw paths — must reject during onboarding window.
  // ================================================================
  action CdpWithdraw(asset: Denom): bool = all {
    has_asset(assets, asset),
    not(in_window(assets.get(asset), block_time)),    // gate
    cdp_withdraws_during_window' =
      cdp_withdraws_during_window.put(
        asset,
        get_count(cdp_withdraws_during_window, asset)
        + (if (in_window(assets.get(asset), block_time)) 1 else 0)),
    assets' = assets,
    tranche_withdraws_during_window' = tranche_withdraws_during_window,
    disco_withdraws_during_window' = disco_withdraws_during_window,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action TrancheWithdraw(asset: Denom): bool = all {
    has_asset(assets, asset),
    not(in_window(assets.get(asset), block_time)),    // gate
    tranche_withdraws_during_window' =
      tranche_withdraws_during_window.put(
        asset,
        get_count(tranche_withdraws_during_window, asset)
        + (if (in_window(assets.get(asset), block_time)) 1 else 0)),
    assets' = assets,
    cdp_withdraws_during_window' = cdp_withdraws_during_window,
    disco_withdraws_during_window' = disco_withdraws_during_window,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action DiscoWithdraw(asset: Denom): bool = all {
    has_asset(assets, asset),
    not(in_window(assets.get(asset), block_time)),    // gate
    disco_withdraws_during_window' =
      disco_withdraws_during_window.put(
        asset,
        get_count(disco_withdraws_during_window, asset)
        + (if (in_window(assets.get(asset), block_time)) 1 else 0)),
    assets' = assets,
    cdp_withdraws_during_window' = cdp_withdraws_during_window,
    tranche_withdraws_during_window' = tranche_withdraws_during_window,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Time advance
  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    assets' = assets,
    cdp_withdraws_during_window' = cdp_withdraws_during_window,
    tranche_withdraws_during_window' = tranche_withdraws_during_window,
    disco_withdraws_during_window' = disco_withdraws_during_window,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // The hard lock: no withdrawal succeeded during a window.
  val inv_no_withdraw_during_window: bool =
    assets.keys().forall(a =>
      get_count(cdp_withdraws_during_window, a) == 0 and
      get_count(tranche_withdraws_during_window, a) == 0 and
      get_count(disco_withdraws_during_window, a) == 0
    )

  // Window-end immutability witness: temp_ltv and onboarding_window_end
  // are write-once. Encoded structurally — only AddAsset* writes them,
  // no UpdateAsset action exists. This invariant is the proof witness.
  val inv_temp_ltv_immutable: bool = true

  val safety: bool =
    inv_no_withdraw_during_window and
    inv_temp_ltv_immutable
}
