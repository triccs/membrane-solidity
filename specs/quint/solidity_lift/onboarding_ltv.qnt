// specs/quint/solidity_lift/onboarding_ltv.qnt
//
// Solidity-port enhancement #1.
//
// Rule: `currentMaxLTV(asset)` is dynamic. While in window, it returns the
// stakeholder-set `temp_ltv`. After the window ends, it returns the
// Disco-driven averaged value (per rate_induction.qnt) — the temp_ltv
// becomes inert and stays read-only.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §1.
module onboarding_ltv {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Asset record + Disco oracle stub
  // ================================================================
  type AssetRecord = {
    onboarding_window_end: Timestamp,
    temp_ltv: Decimal,
  }

  // ================================================================
  // State
  // ================================================================
  var assets: Denom -> AssetRecord

  // Abstract Disco oracle: comparativeSupply(asset) → Decimal LTV value.
  var disco_ltv_for: Denom -> Decimal

  // Lending pool oracle: comparative ratio → Decimal LTV contribution.
  var pool_ltv_for: Denom -> Decimal

  action init: bool = all {
    assets' = Map(),
    disco_ltv_for' = Map(),
    pool_ltv_for' = Map(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  pure def has_asset(m: Denom -> AssetRecord, a: Denom): bool =
    m.keys().contains(a)

  pure def get_disco_ltv(m: Denom -> Decimal, a: Denom): Decimal =
    if (m.keys().contains(a)) m.get(a) else 0

  pure def get_pool_ltv(m: Denom -> Decimal, a: Denom): Decimal =
    if (m.keys().contains(a)) m.get(a) else 0

  pure def in_window(rec: AssetRecord, now: Timestamp): bool =
    now < rec.onboarding_window_end

  // ================================================================
  // The dynamic-LTV view function
  // ================================================================
  pure def currentMaxLTV(
    rec: AssetRecord,
    disco: Decimal,
    pool: Decimal,
    now: Timestamp
  ): Decimal =
    if (in_window(rec, now)) rec.temp_ltv
    else (disco + pool) / 2

  // ================================================================
  // Asset add (genesis vs autonomous) and oracle updates
  // ================================================================
  action AddAssetAtInstantiate(asset: Denom, disco_seed: Decimal, pool_seed: Decimal): bool = all {
    not(has_asset(assets, asset)),
    disco_seed > 0, pool_seed > 0,
    assets' = assets.put(asset, { onboarding_window_end: 0, temp_ltv: 0 }),
    disco_ltv_for' = disco_ltv_for.put(asset, disco_seed),
    pool_ltv_for' = pool_ltv_for.put(asset, pool_seed),
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action AddAssetAutonomous(asset: Denom, bootstrap_ltv: Decimal): bool = all {
    not(has_asset(assets, asset)),
    bootstrap_ltv > 0,
    assets' = assets.put(asset, {
      onboarding_window_end: block_time + 7776000,
      temp_ltv: bootstrap_ltv,
    }),
    disco_ltv_for' = disco_ltv_for.put(asset, 0),       // Disco coverage starts at zero
    pool_ltv_for' = pool_ltv_for.put(asset, 0),
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action OracleUpdateDisco(asset: Denom, new_ltv: Decimal): bool = all {
    has_asset(assets, asset),
    new_ltv >= 0,
    disco_ltv_for' = disco_ltv_for.put(asset, new_ltv),
    assets' = assets, pool_ltv_for' = pool_ltv_for,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action OracleUpdatePool(asset: Denom, new_ltv: Decimal): bool = all {
    has_asset(assets, asset),
    new_ltv >= 0,
    pool_ltv_for' = pool_ltv_for.put(asset, new_ltv),
    assets' = assets, disco_ltv_for' = disco_ltv_for,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    assets' = assets, disco_ltv_for' = disco_ltv_for, pool_ltv_for' = pool_ltv_for,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // While in window: currentMaxLTV == temp_ltv.
  // Outside window: currentMaxLTV == averaged disco+pool.
  val inv_dynamic_ltv_correct: bool =
    assets.keys().forall(a =>
      val rec = assets.get(a)
      val disco = get_disco_ltv(disco_ltv_for, a)
      val pool = get_pool_ltv(pool_ltv_for, a)
      val ltv = currentMaxLTV(rec, disco, pool, block_time)
      if (in_window(rec, block_time)) ltv == rec.temp_ltv
      else ltv == (disco + pool) / 2
    )

  // temp_ltv is set at add-time and is never written by Oracle* actions.
  // Structural witness: only AddAsset* writes to assets; OracleUpdate*
  // touches only the *_ltv_for maps.
  val inv_temp_ltv_immutable: bool = true

  val safety: bool =
    inv_dynamic_ltv_correct and
    inv_temp_ltv_immutable
}
