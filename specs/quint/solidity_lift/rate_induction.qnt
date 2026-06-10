// specs/quint/solidity_lift/rate_induction.qnt
//
// Solidity-port enhancement #5.
//
// Rule: market-derived rates are computed as the average of
//   (a) Disco's comparative-supply ratio for the asset, and
//   (b) the lending pool's comparative ratio for the asset.
// Hard cap: induced rate cannot exceed MAX_INTEREST_RATE_BPS or
// MAX_COMPARATIVE_RATE per access_control.qnt.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §4.
module rate_induction {
  import types.*          from "../lib/types"
  import env.*            from "../lib/env"
  import access_control.* from "../lib/access_control"

  // ================================================================
  // State — two oracle inputs per asset.
  // ================================================================
  var disco_ratio:         Denom -> Decimal
  var lending_pool_ratio:  Denom -> Decimal
  var assets_registered:   Set[Denom]

  action init: bool = all {
    disco_ratio' = Map(),
    lending_pool_ratio' = Map(),
    assets_registered' = Set(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  pure def get_ratio(m: Denom -> Decimal, a: Denom): Decimal =
    if (m.keys().contains(a)) m.get(a) else 0

  // ================================================================
  // The induced rate
  // ================================================================
  pure def induced_rate(disco: Decimal, pool: Decimal): Decimal =
    (disco + pool) / 2

  // ================================================================
  // Register + update
  // ================================================================
  action RegisterAsset(asset: Denom, d_seed: Decimal, p_seed: Decimal): bool = all {
    not(assets_registered.contains(asset)),
    d_seed >= 0, p_seed >= 0,
    d_seed <= MAX_INTEREST_RATE_BPS,
    p_seed <= MAX_INTEREST_RATE_BPS,
    assets_registered' = assets_registered.union(Set(asset)),
    disco_ratio' = disco_ratio.put(asset, d_seed),
    lending_pool_ratio' = lending_pool_ratio.put(asset, p_seed),
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action UpdateDiscoRatio(asset: Denom, new_ratio: Decimal): bool = all {
    assets_registered.contains(asset),
    new_ratio >= 0,
    new_ratio <= MAX_INTEREST_RATE_BPS,
    disco_ratio' = disco_ratio.put(asset, new_ratio),
    assets_registered' = assets_registered,
    lending_pool_ratio' = lending_pool_ratio,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action UpdatePoolRatio(asset: Denom, new_ratio: Decimal): bool = all {
    assets_registered.contains(asset),
    new_ratio >= 0,
    new_ratio <= MAX_INTEREST_RATE_BPS,
    lending_pool_ratio' = lending_pool_ratio.put(asset, new_ratio),
    assets_registered' = assets_registered,
    disco_ratio' = disco_ratio,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Both inputs stay within hard caps; the average therefore stays within.
  val inv_inputs_within_cap: bool =
    assets_registered.forall(a =>
      get_ratio(disco_ratio, a) <= MAX_INTEREST_RATE_BPS and
      get_ratio(lending_pool_ratio, a) <= MAX_INTEREST_RATE_BPS
    )

  // Induced rate ≤ max of the two inputs ≤ hard cap.
  val inv_induced_within_cap: bool =
    assets_registered.forall(a =>
      val r = induced_rate(get_ratio(disco_ratio, a),
                           get_ratio(lending_pool_ratio, a))
      r <= MAX_INTEREST_RATE_BPS
    )

  // Average is between the inputs (sanity, not security).
  val inv_average_between_inputs: bool =
    assets_registered.forall(a =>
      val d = get_ratio(disco_ratio, a)
      val p = get_ratio(lending_pool_ratio, a)
      val r = induced_rate(d, p)
      r >= (if (d < p) d else p) and r <= (if (d > p) d else p)
    )

  val safety: bool =
    inv_inputs_within_cap and
    inv_induced_within_cap and
    inv_average_between_inputs
}
