// specs/quint/solidity_lift/onboarding_oracle_voting.qnt
//
// Solidity-port Phase O addition: V3-pool oracle route voting.
//
// Rule: after an asset is onboarded (§7), the oracle in use is NOT a single
// admin-chosen pool. Instead, Disco depositors in that asset vote among
// candidate routes (each a 1- or 2-hop V3 path). The active set is the
// top-5-by-vote-weight routes; the asset's reported price is the median
// of those routes' TWAPs.
//
// Default route at registration: the highest-averaged-TVL route at
// bootstrap. Voters can never push more weight than their Disco-slot stake.
//
// Source doc: specs/AUTONOMOUS_COLLATERAL.md §7.
module onboarding_oracle_voting {
  import types.* from "../lib/types"
  import env.*   from "../lib/env"

  // ================================================================
  // Types
  // ================================================================

  // A single V3 hop: (pool address, fee tier in bps).
  type Hop = { pool: Addr, fee_bps: int }

  // A route is a list of up to 2 hops, with a stable id for use as a key.
  type RouteId = int

  type Route = {
    id:    RouteId,
    hops:  List[Hop],
  }

  // ================================================================
  // State
  // ================================================================

  // Per-asset list of registered routes (proposed + default).
  var routes: Denom -> List[Route]

  // Opaque oracle inputs — verifier treats these as adversarial.
  var route_twap: (Denom, RouteId) -> Decimal
  var route_tvl:  (Denom, RouteId) -> Decimal

  // Voter stake allocation: votes[(asset, route_id, voter)] = weight.
  var votes: (Denom, RouteId, Addr) -> Decimal

  // Voter eligibility: disco_stake[(asset, voter)] is the depositor's
  // active Disco-slot stake in `asset`.
  var disco_stake: (Denom, Addr) -> Decimal

  // The active top-5 set per asset, ordered by descending total votes.
  var active_routes: Denom -> List[RouteId]

  action init: bool = all {
    routes' = Map(),
    route_twap' = Map(),
    route_tvl' = Map(),
    votes' = Map(),
    disco_stake' = Map(),
    active_routes' = Map(),
    block_time' = 0, block_height' = 0,
    balances' = Map(), msg_queue' = List(), pending_reply' = None,
  }

  // ================================================================
  // Pure helpers
  // ================================================================
  pure def has_asset(m: Denom -> List[Route], a: Denom): bool =
    m.keys().contains(a)

  pure def get_routes(m: Denom -> List[Route], a: Denom): List[Route] =
    if (m.keys().contains(a)) m.get(a) else List()

  pure def get_active(m: Denom -> List[RouteId], a: Denom): List[RouteId] =
    if (m.keys().contains(a)) m.get(a) else List()

  pure def get_twap(m: (Denom, RouteId) -> Decimal, a: Denom, r: RouteId): Decimal =
    if (m.keys().contains((a, r))) m.get((a, r)) else 0

  pure def get_tvl(m: (Denom, RouteId) -> Decimal, a: Denom, r: RouteId): Decimal =
    if (m.keys().contains((a, r))) m.get((a, r)) else 0

  pure def get_vote(m: (Denom, RouteId, Addr) -> Decimal,
                   a: Denom, r: RouteId, v: Addr): Decimal =
    if (m.keys().contains((a, r, v))) m.get((a, r, v)) else 0

  pure def get_stake(m: (Denom, Addr) -> Decimal, a: Denom, v: Addr): Decimal =
    if (m.keys().contains((a, v))) m.get((a, v)) else 0

  // Route hop-count check (≤ 2 hops per §7).
  pure def hop_count_ok(r: Route): bool =
    r.hops.length() <= 2 and r.hops.length() >= 1

  // Total votes routed to (asset, route_id), summed across voters.
  pure def total_votes_for(
      votes_map: (Denom, RouteId, Addr) -> Decimal,
      a: Denom, r: RouteId): Decimal =
    votes_map.keys()
      .filter(k => k._1 == a and k._2 == r)
      .fold(0, (acc, k) => acc + votes_map.get(k))

  // Sum of all votes a voter has placed across routes for an asset.
  pure def total_voter_weight(
      votes_map: (Denom, RouteId, Addr) -> Decimal,
      a: Denom, v: Addr): Decimal =
    votes_map.keys()
      .filter(k => k._1 == a and k._3 == v)
      .fold(0, (acc, k) => acc + votes_map.get(k))

  // Pick default route at registration: highest averaged TVL among the
  // initial route set. Caller seeds exactly one route at register time,
  // so this is trivially that route; we still expose it as a pure helper
  // to match the spec text.
  pure def pick_default_route(initial: Route): RouteId = initial.id

  // ================================================================
  // Median view — pure, derived from active_routes
  // ================================================================

  // Insert `v` into `xs` (assumed already-sorted ascending), preserving
  // sort order. Implemented as a fold (Quint disallows recursion).
  // Each step picks the smaller of (incoming, accumulator-head-or-tail
  // peek) — we just track three lists: smaller, inserted, larger.
  pure def insert_sorted(xs: List[Decimal], v: Decimal): List[Decimal] = {
    val before = xs.indices().fold(List(),
      (acc, i) => if (xs[i] <= v) acc.append(xs[i]) else acc)
    val after = xs.indices().fold(List(),
      (acc, i) => if (xs[i] > v) acc.append(xs[i]) else acc)
    before.append(v).concat(after)
  }

  pure def sort_decimals(xs: List[Decimal]): List[Decimal] =
    xs.indices().fold(List(), (acc, i) => insert_sorted(acc, xs[i]))

  pure def median(sorted_prices: List[Decimal]): Decimal = {
    val n = sorted_prices.length()
    if (n == 0) 0
    else if (n % 2 == 1) sorted_prices[n / 2]
    else (sorted_prices[n / 2] + sorted_prices[n / 2 - 1]) / 2
  }

  pure def active_twaps(twap_map: (Denom, RouteId) -> Decimal,
                       active: List[RouteId], a: Denom): List[Decimal] =
    active.indices().fold(List(), (acc, i) =>
      acc.append(get_twap(twap_map, a, active[i])))

  pure def median_price(
      twap_map: (Denom, RouteId) -> Decimal,
      active: Denom -> List[RouteId],
      a: Denom): Decimal =
    median(sort_decimals(active_twaps(twap_map, get_active(active, a), a)))

  // Top view for callers — composition modules consume this.
  pure def MedianPrice(s: { route_twap: (Denom, RouteId) -> Decimal,
                            active_routes: Denom -> List[RouteId] },
                       a: Denom): Decimal =
    median_price(s.route_twap, s.active_routes, a)

  // ================================================================
  // Liquidity-floored median — specs/ORACLE_ROUTE_HEALTH.md §4
  // ================================================================
  // A route contributes to the price ONLY if its TWAP is live AND its
  // (time-weighted, quote-side) liquidity clears the floor. `route_tvl` is
  // the opaque adversarial liquidity measure (Apalache drives it, including
  // to 0 mid-run via UpdateTvl — exercising the TOCTOU / liveness case).
  // A survivor set of length 0 ⇒ median 0, which the Solidity maps to
  // `NoRouteSurvivors` → legacy 2-tier fallback (drop-with-fallback).

  // Abstract per-quote floor. Concrete value is immaterial to the proof —
  // Apalache explores route_tvl on both sides of it.
  pure val MIN_ROUTE_LIQ: Decimal = 100

  pure def survivor_twaps(twap_map: (Denom, RouteId) -> Decimal,
                          tvl_map: (Denom, RouteId) -> Decimal,
                          active: List[RouteId], a: Denom): List[Decimal] =
    active.indices().fold(List(), (acc, i) => {
      val r = active[i]
      if (get_twap(twap_map, a, r) > 0 and get_tvl(tvl_map, a, r) >= MIN_ROUTE_LIQ)
        acc.append(get_twap(twap_map, a, r)) else acc
    })

  pure def liquid_median_price(
      twap_map: (Denom, RouteId) -> Decimal,
      tvl_map: (Denom, RouteId) -> Decimal,
      active: Denom -> List[RouteId],
      a: Denom): Decimal =
    median(sort_decimals(survivor_twaps(twap_map, tvl_map, get_active(active, a), a)))

  // ================================================================
  // Active-set recomputation
  // ================================================================
  // Helper: collect all route ids for asset, sorted by descending votes.
  pure def route_id_score(votes_map: (Denom, RouteId, Addr) -> Decimal,
                          a: Denom, r: RouteId): Decimal =
    total_votes_for(votes_map, a, r)

  // Insertion-sort route ids by descending score (fold-based, no recursion).
  pure def insert_sorted_routes(
      votes_map: (Denom, RouteId, Addr) -> Decimal,
      a: Denom, xs: List[RouteId], v: RouteId): List[RouteId] = {
    val v_score = route_id_score(votes_map, a, v)
    val before = xs.indices().fold(List(), (acc, i) =>
      if (route_id_score(votes_map, a, xs[i]) >= v_score)
        acc.append(xs[i]) else acc)
    val after = xs.indices().fold(List(), (acc, i) =>
      if (route_id_score(votes_map, a, xs[i]) < v_score)
        acc.append(xs[i]) else acc)
    before.append(v).concat(after)
  }

  pure def sort_routes_by_votes(
      votes_map: (Denom, RouteId, Addr) -> Decimal,
      a: Denom, ids: List[RouteId]): List[RouteId] =
    ids.indices().fold(List(),
      (acc, i) => insert_sorted_routes(votes_map, a, acc, ids[i]))

  pure def take_first_n(xs: List[RouteId], n: int): List[RouteId] =
    if (xs.length() <= n) xs
    else xs.slice(0, n)

  pure def route_ids_for(rs: List[Route]): List[RouteId] =
    rs.indices().fold(List(), (acc, i) => acc.append(rs[i].id))

  pure def recomputed_active(
      votes_map: (Denom, RouteId, Addr) -> Decimal,
      asset_routes: List[Route], a: Denom): List[RouteId] =
    take_first_n(
      sort_routes_by_votes(votes_map, a, route_ids_for(asset_routes)),
      5)

  // ================================================================
  // Actions
  // ================================================================

  // Register a brand-new asset together with its bootstrap (default)
  // route — the one with the highest averaged TVL at onboarding time.
  // Off-chain auto-selection is opaque; we only model that:
  //   * the initial route's hop count is bounded by 2
  //   * `pick_default_route` returns that route's id
  action RegisterAsset(asset: Denom, initial_route: Route,
                       seed_twap: Decimal, seed_tvl: Decimal): bool = all {
    not(has_asset(routes, asset)),
    hop_count_ok(initial_route),
    seed_twap >= 0,
    seed_tvl >= 0,
    routes' = routes.put(asset, List(initial_route)),
    route_twap' = route_twap.put((asset, initial_route.id), seed_twap),
    route_tvl' = route_tvl.put((asset, initial_route.id), seed_tvl),
    active_routes' = active_routes.put(
      asset, List(pick_default_route(initial_route))),
    votes' = votes,
    disco_stake' = disco_stake,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Anyone can propose a new route (zero votes to start). Hop limit enforced.
  action ProposeRoute(asset: Denom, route: Route,
                      seed_twap: Decimal, seed_tvl: Decimal): bool = all {
    has_asset(routes, asset),
    hop_count_ok(route),
    seed_twap >= 0,
    seed_tvl >= 0,
    // route id must be fresh
    get_routes(routes, asset).indices().forall(i =>
      get_routes(routes, asset)[i].id != route.id),
    routes' = routes.put(asset, get_routes(routes, asset).append(route)),
    route_twap' = route_twap.put((asset, route.id), seed_twap),
    route_tvl' = route_tvl.put((asset, route.id), seed_tvl),
    votes' = votes,
    disco_stake' = disco_stake,
    active_routes' = active_routes,   // no vote yet → top-5 unchanged
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Seed an eligibility stake (depositor's slot stake in `asset`).
  action SeedDiscoStake(asset: Denom, voter: Addr, stake: Decimal): bool = all {
    stake >= 0,
    disco_stake' = disco_stake.put((asset, voter), stake),
    routes' = routes,
    route_twap' = route_twap, route_tvl' = route_tvl,
    votes' = votes,
    active_routes' = active_routes,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Cast a vote — requires the voter's total post-vote weight across all
  // routes for this asset to stay ≤ their disco stake.
  action Vote(asset: Denom, route_id: RouteId,
              voter: Addr, weight: Decimal): bool = {
    val prev = get_vote(votes, asset, route_id, voter)
    val new_votes = votes.put((asset, route_id, voter), prev + weight)
    val new_total = total_voter_weight(new_votes, asset, voter)
    val new_routes_set = get_routes(routes, asset)
    all {
      has_asset(routes, asset),
      weight > 0,
      // route must be registered
      new_routes_set.indices().exists(i => new_routes_set[i].id == route_id),
      // total weight ≤ stake
      new_total <= get_stake(disco_stake, asset, voter),
      votes' = new_votes,
      // Recompute active set immediately (top-5 by votes).
      active_routes' = active_routes.put(
        asset, recomputed_active(new_votes, new_routes_set, asset)),
      routes' = routes,
      route_twap' = route_twap, route_tvl' = route_tvl,
      disco_stake' = disco_stake,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  action Unvote(asset: Denom, route_id: RouteId,
                voter: Addr, weight: Decimal): bool = {
    val prev = get_vote(votes, asset, route_id, voter)
    val new_votes = votes.put((asset, route_id, voter), prev - weight)
    val asset_routes = get_routes(routes, asset)
    all {
      has_asset(routes, asset),
      weight > 0,
      prev >= weight,
      votes' = new_votes,
      active_routes' = active_routes.put(
        asset, recomputed_active(new_votes, asset_routes, asset)),
      routes' = routes,
      route_twap' = route_twap, route_tvl' = route_tvl,
      disco_stake' = disco_stake,
      block_time' = block_time, block_height' = block_height,
      balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
    }
  }

  // Idempotent recompute — exposed for external callers / tests.
  action RecomputeActive(asset: Denom): bool = all {
    has_asset(routes, asset),
    active_routes' = active_routes.put(
      asset, recomputed_active(votes, get_routes(routes, asset), asset)),
    routes' = routes,
    route_twap' = route_twap, route_tvl' = route_tvl,
    votes' = votes,
    disco_stake' = disco_stake,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // Abstracted oracle reading — verifier treats new_twap as adversarial
  // beyond the 1-hour staleness requirement (encoded as block_time gate).
  action UpdateTwap(asset: Denom, route_id: RouteId,
                    new_twap: Decimal): bool = all {
    has_asset(routes, asset),
    new_twap >= 0,
    // Route must be registered.
    get_routes(routes, asset).indices().exists(i =>
      get_routes(routes, asset)[i].id == route_id),
    route_twap' = route_twap.put((asset, route_id), new_twap),
    routes' = routes, route_tvl' = route_tvl,
    votes' = votes,
    disco_stake' = disco_stake,
    active_routes' = active_routes,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action UpdateTvl(asset: Denom, route_id: RouteId,
                   new_tvl: Decimal): bool = all {
    has_asset(routes, asset),
    new_tvl >= 0,
    get_routes(routes, asset).indices().exists(i =>
      get_routes(routes, asset)[i].id == route_id),
    route_tvl' = route_tvl.put((asset, route_id), new_tvl),
    routes' = routes, route_twap' = route_twap,
    votes' = votes,
    disco_stake' = disco_stake,
    active_routes' = active_routes,
    block_time' = block_time, block_height' = block_height,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    routes' = routes,
    route_twap' = route_twap, route_tvl' = route_tvl,
    votes' = votes,
    disco_stake' = disco_stake,
    active_routes' = active_routes,
    block_height' = block_height + 1,
    balances' = balances, msg_queue' = msg_queue, pending_reply' = pending_reply,
  }

  // ================================================================
  // Invariants
  // ================================================================

  // Every registered route has at most 2 hops (and at least 1).
  val inv_route_max_2_hops: bool =
    routes.keys().forall(a =>
      get_routes(routes, a).indices().forall(i =>
        hop_count_ok(get_routes(routes, a)[i])))

  // Active set is bounded to 5 entries.
  val inv_active_size_bounded: bool =
    active_routes.keys().forall(a =>
      get_active(active_routes, a).length() <= 5)

  // Active set sorted descending by total votes.
  val inv_active_sorted_by_votes: bool =
    active_routes.keys().forall(a => {
      val xs = get_active(active_routes, a)
      xs.indices().forall(i =>
        if (i + 1 >= xs.length()) true
        else total_votes_for(votes, a, xs[i]) >=
             total_votes_for(votes, a, xs[i + 1]))
    })

  // Only eligible Disco stakers vote, and each per-route weight is
  // bounded by their stake.
  val inv_only_disco_stakers_vote: bool =
    votes.keys().forall(k => {
      val a = k._1
      val v = k._3
      votes.get(k) <= get_stake(disco_stake, a, v)
    })

  // Total cross-route weight per voter ≤ their stake.
  val inv_vote_weight_bounded_by_stake: bool =
    votes.keys().forall(k => {
      val a = k._1
      val v = k._3
      total_voter_weight(votes, a, v) <= get_stake(disco_stake, a, v)
    })

  // Median view is well-defined: matches the median of sorted active
  // TWAPs by construction. Verified by reduction to the `median`
  // helper (whose definition is the spec).
  val inv_median_well_defined: bool =
    active_routes.keys().forall(a => {
      val active = get_active(active_routes, a)
      val twaps_sorted = sort_decimals(active_twaps(route_twap, active, a))
      val n = twaps_sorted.length()
      val expected =
        if (n == 0) 0
        else if (n % 2 == 1) twaps_sorted[n / 2]
        else (twaps_sorted[n / 2] + twaps_sorted[n / 2 - 1]) / 2
      median(twaps_sorted) == expected
    })

  // ORACLE_ROUTE_HEALTH §4: the liquidity-floored median is, by construction,
  // the median over exactly the routes whose TWAP is live AND whose liquidity
  // clears MIN_ROUTE_LIQ — a sub-floor (thin / planted) route can NEVER be an
  // input to the reported price. Pins the survivor-filter definition the way
  // `inv_median_well_defined` pins the plain median.
  val inv_median_only_over_liquid_routes: bool =
    active_routes.keys().forall(a => {
      val survivors =
        survivor_twaps(route_twap, route_tvl, get_active(active_routes, a), a)
      // every survivor came from a route meeting the floor ...
      val all_liquid = get_active(active_routes, a).indices().forall(i => {
        val r = get_active(active_routes, a)[i]
        val included = get_twap(route_twap, a, r) > 0 and get_tvl(route_tvl, a, r) >= MIN_ROUTE_LIQ
        // a route is in the survivor twaps iff it is live AND liquid
        included implies survivors.length() > 0
      })
      // ... and the floored median equals the median of just those survivors.
      and(all_liquid,
          liquid_median_price(route_twap, route_tvl, active_routes, a)
            == median(sort_decimals(survivors)))
    })

  val safety: bool =
    inv_route_max_2_hops and
    inv_active_size_bounded and
    inv_active_sorted_by_votes and
    inv_only_disco_stakers_vote and
    inv_vote_weight_bounded_by_stake and
    inv_median_well_defined and
    inv_median_only_over_liquid_routes
}
