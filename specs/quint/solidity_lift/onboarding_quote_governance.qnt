// specs/quint/solidity_lift/onboarding_quote_governance.qnt
//
// Solidity-port §14 (specs/ORACLE_ROUTE_HEALTH.md): quote-asset switch
// governance. A route whose TERMINAL quote is not yet allowed cannot price the
// asset; reaching the top-5 opens ONE 2-week window per asset in which Disco
// stakers vote add / switch / veto (add & switch non-exclusive, each capped by
// the voter's Disco-slot stake). Resolution precedence (§14.4):
//   veto >= 10%*base -> REJECT ; switch >= 33%*base -> SWITCH ;
//   add  >= 33%*base -> ADD    ; else NOT_ADOPTED.
// ADD/SWITCH require the new quote to be exogenously priceable (§14.5);
// the quorum base is a snapshot of total stake at window open.
//
// Mirrors LtvDisco.{_maybeOpenQuoteWindow,voteQuoteSwitch,resolveQuoteWindow,
// _adoptQuote} and the active-set trigger in _recomputeActiveSet.
module onboarding_quote_governance {
  type Addr = str
  type Denom = str

  pure val BPS: int = 10000
  pure val VETO_BPS: int = 1000   // 10%
  pure val PASS_BPS: int = 3300   // 33%
  pure val WINDOW_SECS: int = 1209600 // 14 days

  type QuoteVote = { add: int, sw: int, veto: int }
  type QuoteWindow = {
    quote: Addr,
    is_open: bool,
    deadline: int,
    nonce: int,
    quorum_base: int,
    add_total: int,
    switch_total: int,
    veto_total: int,
  }

  pure val ZERO_VOTE: QuoteVote = { add: 0, sw: 0, veto: 0 }
  pure val NO_WINDOW: QuoteWindow =
    { quote: "", is_open: false, deadline: 0, nonce: 0, quorum_base: 0,
      add_total: 0, switch_total: 0, veto_total: 0 }

  // ================================================================
  // State
  // ================================================================
  var block_time: int
  var allowed_quotes: Denom -> Set[Addr] // per-asset allowed pricing quotes
  var active_quotes: Denom -> Set[Addr]  // quotes of currently-active routes
  var qwindow: Denom -> QuoteWindow      // one window per asset
  var qvote: (Denom, int, Addr) -> QuoteVote // keyed by (asset, window nonce, voter)
  var qstake: (Denom, Addr) -> int       // voter Disco-slot stake
  var priceable: Addr -> bool            // quote has an exogenous USD source

  // ================================================================
  // Pure helpers
  // ================================================================
  pure def get_window(m: Denom -> QuoteWindow, a: Denom): QuoteWindow =
    if (m.keys().contains(a)) m.get(a) else NO_WINDOW
  pure def get_allowed(m: Denom -> Set[Addr], a: Denom): Set[Addr] =
    if (m.keys().contains(a)) m.get(a) else Set()
  pure def get_active(m: Denom -> Set[Addr], a: Denom): Set[Addr] =
    if (m.keys().contains(a)) m.get(a) else Set()
  pure def get_stake(m: (Denom, Addr) -> int, a: Denom, v: Addr): int =
    if (m.keys().contains((a, v))) m.get((a, v)) else 0
  pure def get_vote(m: (Denom, int, Addr) -> QuoteVote, a: Denom, n: int, v: Addr): QuoteVote =
    if (m.keys().contains((a, n, v))) m.get((a, n, v)) else ZERO_VOTE
  pure def is_priceable(m: Addr -> bool, q: Addr): bool =
    if (m.keys().contains(q)) m.get(q) else false

  pure def total_stake(m: (Denom, Addr) -> int, a: Denom): int =
    m.keys().filter(k => k._1 == a).fold(0, (acc, k) => acc + m.get(k))

  // Resolution outcome — precedence veto > switch > add (§14.4).
  pure def resolve_outcome(w: QuoteWindow): str =
    if (w.veto_total * BPS >= VETO_BPS * w.quorum_base) "VETO"
    else if (w.switch_total * BPS >= PASS_BPS * w.quorum_base) "SWITCH"
    else if (w.add_total * BPS >= PASS_BPS * w.quorum_base) "ADD"
    else "NOT_ADOPTED"

  // Per-window-nonce tally sums (for the totals-match invariant).
  pure def sum_add(m: (Denom, int, Addr) -> QuoteVote, a: Denom, n: int): int =
    m.keys().filter(k => k._1 == a and k._2 == n).fold(0, (acc, k) => acc + m.get(k).add)
  pure def sum_switch(m: (Denom, int, Addr) -> QuoteVote, a: Denom, n: int): int =
    m.keys().filter(k => k._1 == a and k._2 == n).fold(0, (acc, k) => acc + m.get(k).sw)
  pure def sum_veto(m: (Denom, int, Addr) -> QuoteVote, a: Denom, n: int): int =
    m.keys().filter(k => k._1 == a and k._2 == n).fold(0, (acc, k) => acc + m.get(k).veto)

  // ================================================================
  // Actions
  // ================================================================
  action init = all {
    block_time' = 0,
    allowed_quotes' = Map(),
    active_quotes' = Map(),
    qwindow' = Map(),
    qvote' = Map(),
    qstake' = Map(),
    priceable' = Map(),
  }

  // A quote token gains an exogenous USD source (grant-only — never revoked,
  // so an allowed quote stays priceable).
  action SetPriceable(q: Addr): bool = all {
    priceable' = priceable.put(q, true),
    block_time' = block_time, allowed_quotes' = allowed_quotes,
    active_quotes' = active_quotes, qwindow' = qwindow, qvote' = qvote, qstake' = qstake,
  }

  // Set a voter's stake — only while the asset has no open window (stake is
  // fixed for the duration of a vote, matching the snapshot quorum).
  action SetStake(a: Denom, v: Addr, s: int): bool = all {
    s >= 0,
    not(get_window(qwindow, a).is_open),
    qstake' = qstake.put((a, v), s),
    block_time' = block_time, allowed_quotes' = allowed_quotes,
    active_quotes' = active_quotes, qwindow' = qwindow, qvote' = qvote, priceable' = priceable,
  }

  // Bootstrap / governance seed of an allowed quote — must be priceable (§14.5).
  action SeedAllowed(a: Denom, q: Addr): bool = all {
    is_priceable(priceable, q),
    allowed_quotes' = allowed_quotes.put(a, get_allowed(allowed_quotes, a).union(Set(q))),
    block_time' = block_time, active_quotes' = active_quotes,
    qwindow' = qwindow, qvote' = qvote, qstake' = qstake, priceable' = priceable,
  }

  // A route becomes active ONLY if its terminal quote is allowed (the trigger
  // gate: a non-allowed quote opens a window instead — never activates).
  action ActivateRoute(a: Denom, q: Addr): bool = all {
    get_allowed(allowed_quotes, a).contains(q),
    active_quotes' = active_quotes.put(a, get_active(active_quotes, a).union(Set(q))),
    block_time' = block_time, allowed_quotes' = allowed_quotes,
    qwindow' = qwindow, qvote' = qvote, qstake' = qstake, priceable' = priceable,
  }

  // Open a window for a NOT-yet-allowed quote (mirrors the top-5 trigger).
  action OpenWindow(a: Denom, q: Addr): bool = all {
    not(get_window(qwindow, a).is_open),
    not(get_allowed(allowed_quotes, a).contains(q)),
    qwindow' = qwindow.put(a, {
      quote: q, is_open: true, deadline: block_time + WINDOW_SECS,
      nonce: get_window(qwindow, a).nonce + 1, quorum_base: total_stake(qstake, a),
      add_total: 0, switch_total: 0, veto_total: 0,
    }),
    block_time' = block_time, allowed_quotes' = allowed_quotes,
    active_quotes' = active_quotes, qvote' = qvote, qstake' = qstake, priceable' = priceable,
  }

  // Cast/replace (add, switch, veto) — each capped by stake; tallies adjusted.
  action Vote(a: Denom, v: Addr, add: int, sw: int, veto: int): bool = {
    val w = get_window(qwindow, a)
    val old = get_vote(qvote, a, w.nonce, v)
    val st = get_stake(qstake, a, v)
    all {
      w.is_open,
      block_time <= w.deadline,
      add >= 0, sw >= 0, veto >= 0,
      add <= st, sw <= st, veto <= st,
      qvote' = qvote.put((a, w.nonce, v), { add: add, sw: sw, veto: veto }),
      qwindow' = qwindow.put(a,
        w.with("add_total", w.add_total - old.add + add)
         .with("switch_total", w.switch_total - old.sw + sw)
         .with("veto_total", w.veto_total - old.veto + veto)),
      block_time' = block_time, allowed_quotes' = allowed_quotes,
      active_quotes' = active_quotes, qstake' = qstake, priceable' = priceable,
    }
  }

  // Resolve — callable once veto crosses (early) OR after the deadline.
  action Resolve(a: Denom): bool = {
    val w = get_window(qwindow, a)
    val vetoed = w.veto_total * BPS >= VETO_BPS * w.quorum_base
    val outc = resolve_outcome(w)
    val canPrice = is_priceable(priceable, w.quote)
    val newAllowed =
      if (outc == "SWITCH" and canPrice) Set(w.quote)
      else if (outc == "ADD" and canPrice) get_allowed(allowed_quotes, a).union(Set(w.quote))
      else get_allowed(allowed_quotes, a)
    all {
      w.is_open,
      vetoed or block_time > w.deadline,
      allowed_quotes' = allowed_quotes.put(a, newAllowed),
      // Adoption re-filters the active set against the NEW allowed quotes
      // (mirrors resolveQuoteWindow re-running _recomputeActiveSet) — a SWITCH
      // must prune routes priced in the now-disallowed old quote.
      active_quotes' = active_quotes.put(a, get_active(active_quotes, a).intersect(newAllowed)),
      qwindow' = qwindow.put(a, w.with("is_open", false)),
      block_time' = block_time,
      qvote' = qvote, qstake' = qstake, priceable' = priceable,
    }
  }

  action AdvanceTime(by: int): bool = all {
    by > 0,
    block_time' = block_time + by,
    allowed_quotes' = allowed_quotes, active_quotes' = active_quotes,
    qwindow' = qwindow, qvote' = qvote, qstake' = qstake, priceable' = priceable,
  }

  // ================================================================
  // Invariants (specs/ORACLE_ROUTE_HEALTH.md §14.8)
  // ================================================================

  // §14.2 — a route whose terminal quote is NOT allowed is never active.
  val inv_pending_quote_not_active: bool =
    active_quotes.keys().forall(a =>
      get_active(active_quotes, a).subseteq(get_allowed(allowed_quotes, a)))

  // §14.3 — each per-option weight on the open window is ≤ the voter's stake.
  val inv_quote_vote_bounded_by_stake: bool =
    qwindow.keys().forall(a => {
      val w = qwindow.get(a)
      not(w.is_open) or
      qvote.keys().filter(k => k._1 == a and k._2 == w.nonce).forall(k => {
        val vv = qvote.get(k)
        val st = get_stake(qstake, a, k._3)
        vv.add <= st and vv.sw <= st and vv.veto <= st
      })
    })

  // §14.4 — the window tallies equal the sum of current-window per-voter votes
  // (the tally-arithmetic correctness the re-vote path depends on).
  val inv_totals_match_votes: bool =
    qwindow.keys().forall(a => {
      val w = qwindow.get(a)
      not(w.is_open) or (
        w.add_total == sum_add(qvote, a, w.nonce) and
        w.switch_total == sum_switch(qvote, a, w.nonce) and
        w.veto_total == sum_veto(qvote, a, w.nonce)
      )
    })

  // §14.5 — every allowed quote is exogenously priceable (precondition for the
  // USD-normalized multi-quote median).
  val inv_allowed_quotes_priceable: bool =
    allowed_quotes.keys().forall(a =>
      get_allowed(allowed_quotes, a).forall(q => is_priceable(priceable, q)))

  val safety: bool =
    inv_pending_quote_not_active and
    inv_quote_vote_bounded_by_stake and
    inv_totals_match_votes and
    inv_allowed_quotes_priceable

  // ================================================================
  // Randomized stepper (for `quint run --invariant=safety`)
  // ================================================================
  pure val ASSETS: Set[Denom] = Set("ATOM", "OSMO")
  pure val QUOTES: Set[Addr] = Set("USDC", "CDT", "USDT")
  pure val VOTERS: Set[Addr] = Set("alice", "bob")
  pure val WEIGHTS: Set[int] = Set(0, 10, 33, 60, 100)

  action stepPrice = { nondet q = QUOTES.oneOf() SetPriceable(q) }
  action stepStake = {
    nondet a = ASSETS.oneOf()
    nondet v = VOTERS.oneOf()
    nondet s = WEIGHTS.oneOf()
    SetStake(a, v, s)
  }
  action stepSeed = {
    nondet a = ASSETS.oneOf()
    nondet q = QUOTES.oneOf()
    SeedAllowed(a, q)
  }
  action stepActivate = {
    nondet a = ASSETS.oneOf()
    nondet q = QUOTES.oneOf()
    ActivateRoute(a, q)
  }
  action stepOpen = {
    nondet a = ASSETS.oneOf()
    nondet q = QUOTES.oneOf()
    OpenWindow(a, q)
  }
  action stepVote = {
    nondet a = ASSETS.oneOf()
    nondet v = VOTERS.oneOf()
    nondet add = WEIGHTS.oneOf()
    nondet sw = WEIGHTS.oneOf()
    nondet veto = WEIGHTS.oneOf()
    Vote(a, v, add, sw, veto)
  }
  action stepResolve = { nondet a = ASSETS.oneOf() Resolve(a) }
  action stepTime = AdvanceTime(WINDOW_SECS + 1)

  action step = any {
    stepPrice, stepStake, stepSeed, stepActivate, stepOpen, stepVote, stepResolve, stepTime
  }
}
