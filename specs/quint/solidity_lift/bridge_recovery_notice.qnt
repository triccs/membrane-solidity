// PORT-ONLY T41 DRAFT: BridgeRecoveryLedger.{requestRecoveryNotice,recoveryNotice}.
// Owner decision T41 (2026-10-15, AGENT_BOARD.md:18239-18246).
// Draft artifact: /private/tmp/t41-notice-draft/t41-notice.patch (2026-10-31).
// Two pre-existing lots, two historical owners, one successor with zero cap.
// historicalCap is ASSUMED output of the existing historical journal, not a
// proof of ownership snapshots, share arithmetic, factory binding or auth.
// Funding is an abstract accepted journal update, NOT a second FIFO model.
// No custody, payout, live floor, reservation, claim debit or L6 proof.
// Seconds are exact; time is bounded to [0, 32 days + 1 second]. No uint64
// overflow claim. U256/native arithmetic and physical assets are out of scope.
module bridge_recovery_notice {
  type Clock = { requested: int, ready: int, expiry: int, cap: int }
  type State = {
    time: int, clocks: int -> Clock, funded: int -> int,
    facts: int -> { lot: int, amount: int }
  }
  pure val DAY = 86400
  pure val HORIZON = 32 * DAY + 1
  pure val LOTS = Set(0, 1, 2, 3)
  pure val OWNERS = Set(1, 2, 3)
  pure val KEYS = LOTS.fold(Set(), (ks, l) => ks.union(OWNERS.map(o => l * 10 + o)))
  pure val ZERO: Clock = { requested: 0, ready: 0, expiry: 0, cap: 0 }
  pure val EMPTY: State = {
    time: 0, clocks: KEYS.mapBy(_ => ZERO), funded: LOTS.mapBy(_ => 0), facts: Map()
  }
  pure def key(lot: int, owner: int): int = lot * 10 + owner
  // Includes invalid lot 0/3, successor and positive-shares-rounded-to-zero
  // owners abstracted as zero cap. No current-owner gate is intended.
  pure def historicalCap(lot: int, owner: int): int =
    if (lot == 1 and owner == 1) 3
    else if (lot == 1 and owner == 2) 1
    else if (lot == 2 and owner == 1) 1
    else if (lot == 2 and owner == 2) 3 else 0
  pure def status(x: State, k: int): str = {
    val c = x.clocks.get(k)
    if (c.cap == 0) "None"
    else if (x.time < c.ready) "CoolingDown"
    else if (x.time < c.expiry) "Open" else "Expired"
  }

  var s: State
  var before: State
  var operation: str
  var outcome: str
  var attemptedLot: int
  var attemptedOwner: int
  var attemptedAuth: bool

  action finish(nextState: State, op: str, result: str, lot: int, owner: int, auth: bool): bool = all {
    s' = nextState, before' = s, operation' = op, outcome' = result,
    attemptedLot' = lot, attemptedOwner' = owner, attemptedAuth' = auth
  }
  action init: bool = all {
    s' = EMPTY, before' = EMPTY, operation' = "init", outcome' = "init",
    attemptedLot' = 0, attemptedOwner' = 1, attemptedAuth' = false
  }
  // owner is msg.sender, not a caller-controlled on-behalf-of parameter.
  action Request(lot: int, owner: int): bool = {
    val k = key(lot, owner)
    val c = s.clocks.get(k)
    val cap = historicalCap(lot, owner)
    if (cap <= 0 or (c.cap > 0 and s.time < c.expiry))
      finish(s, "request", "invalid", lot, owner, true)
    else finish({ ...s, clocks: s.clocks.put(k, {
      requested: s.time, ready: s.time + 14 * DAY,
      expiry: s.time + 16 * DAY, cap: cap
    }) }, "request", "applied", lot, owner, true)
  }
  // Abstract one preauthenticated source-lot funding result. Existing T38/T39
  // retain ownership of FIFO/custody proof; this action only probes independence.
  action Funding(auth: bool, lot: int, amount: int, id: int): bool = {
    val facts = { lot: lot, amount: amount }
    if (not(auth) or id == 0) finish(s, "funding", "invalid", lot, 1, auth)
    else if (s.facts.keys().contains(id))
      finish(s, "funding", if (s.facts.get(id) == facts) "replay" else "invalid", lot, 1, auth)
    else if (lot < 1 or lot > 2 or amount <= 0 or s.funded.get(lot) + amount > 4)
      finish(s, "funding", "invalid", lot, 1, auth)
    else finish({ ...s, funded: s.funded.put(lot, s.funded.get(lot) + amount),
      facts: s.facts.put(id, facts) }, "funding", "applied", lot, 1, auth)
  }
  action Advance(time: int): bool = all {
    time >= s.time, time <= HORIZON,
    finish({ ...s, time: time }, "time", "applied", 0, 1, true)
  }

  // T41 owner rule: audit the attempted input, not an action's own success label.
  val inv_historical_authority = operation != "request" or
    (historicalCap(attemptedLot, attemptedOwner) > 0 or (s == before and outcome == "invalid"))
  // T41 owner rule: time must reach the OLD expiry before any existing clock
  // can change, regardless of operation/outcome labels.
  val inv_no_active_reset = KEYS.forall(k => {
    val c = before.clocks.get(k)
    c.cap == 0 or before.time >= c.expiry or s.clocks.get(k) == c
  })
  // T41 owner rule: changed clocks independently satisfy the full new delay;
  // only the requesting (lot,msg.sender) key may change. Funding cannot touch it.
  val inv_changed_clock = KEYS.forall(k => {
    val old = before.clocks.get(k)
    val c = s.clocks.get(k)
    c == old or (operation == "request" and k == key(attemptedLot, attemptedOwner)
      and historicalCap(attemptedLot, attemptedOwner) > 0
      and c.cap == historicalCap(attemptedLot, attemptedOwner)
      and c.requested == before.time and c.ready - before.time == 14 * DAY
      and c.expiry - c.ready == 2 * DAY and s.time == before.time)
  })
  // T41 owner rule: no notice can touch existing funding or permanent identities.
  val inv_journal_preserved = operation != "request" or
    (s.funded == before.funded and s.facts == before.facts)
  val inv_funding_clock_preserved = operation != "funding" or s.clocks == before.clocks
  val inv_atomic_noop = (outcome != "invalid" and outcome != "replay") or s == before
  val inv_funding_authority = operation != "funding" or attemptedAuth or s == before
  // Independent acceptance/completeness oracle: rejecting an allowed request
  // is a violation too. Exact writes include every clock and leave other keys inert.
  val inv_request_result = operation != "request" or {
    val k = key(attemptedLot, attemptedOwner)
    val old = before.clocks.get(k)
    val cap = historicalCap(attemptedLot, attemptedOwner)
    val allowed = cap > 0 and (old.cap == 0 or before.time >= old.expiry)
    if (allowed) outcome == "applied" and s.clocks.get(k) == {
      requested: before.time, ready: before.time + 14 * DAY,
      expiry: before.time + 16 * DAY, cap: cap
    } and KEYS.forall(other => other == k or s.clocks.get(other) == before.clocks.get(other))
    else outcome == "invalid" and s == before
  }
  // Time has no journal effects; every other operation keeps block time fixed.
  val inv_time_frame = if (operation == "time")
    s.time >= before.time and s.time <= HORIZON and s.clocks == before.clocks
      and s.funded == before.funded and s.facts == before.facts
    else s.time == before.time
  // Absolute age oracle; does not call status's boundary comparisons.
  val inv_window_age = KEYS.forall(k => {
    val c = s.clocks.get(k)
    val age = s.time - c.requested
    c.cap == 0 or (
      (status(s, k) == "CoolingDown") == (age < 14 * DAY)
      and (status(s, k) == "Open") == (age >= 14 * DAY and age < 16 * DAY)
      and (status(s, k) == "Expired") == (age >= 16 * DAY))
  })
  val safety = inv_historical_authority and inv_no_active_reset and inv_changed_clock
    and inv_journal_preserved and inv_funding_clock_preserved and inv_atomic_noop
    and inv_funding_authority and inv_window_age and inv_request_result and inv_time_frame

  action step = {
    nondet lot = LOTS.oneOf()
    nondet owner = OWNERS.oneOf()
    nondet auth = Set(true, false).oneOf()
    nondet amount = Set(0, 1, 2, 4, 5).oneOf()
    nondet id = Set(0, 1, 2, 3).oneOf()
    nondet delta = Set(0, 1, DAY, 14 * DAY - 1, 14 * DAY, 16 * DAY).oneOf()
    val time = if (s.time + delta > HORIZON) HORIZON else s.time + delta
    any { Request(lot, owner), Funding(auth, lot, amount, id), Advance(time) }
  }

  run unfunded_half_open_and_renewalTest = init.then(Request(1, 1))
    .expect(s.funded.get(1) == 0 and status(s, 11) == "CoolingDown" and safety)
    .then(Advance(14 * DAY - 1)).expect(status(s, 11) == "CoolingDown" and safety)
    .then(Request(1, 1)).expect(outcome == "invalid" and s == before and safety)
    .then(Advance(14 * DAY)).expect(status(s, 11) == "Open" and safety)
    .then(Request(1, 1)).expect(outcome == "invalid" and s == before and safety)
    .then(Advance(16 * DAY - 1)).expect(status(s, 11) == "Open" and safety)
    .then(Advance(16 * DAY)).expect(status(s, 11) == "Expired" and safety)
    .then(Request(1, 1)).expect(s.clocks.get(11).ready == 30 * DAY
      and s.clocks.get(11).expiry == 32 * DAY and status(s, 11) == "CoolingDown" and safety)
    .then(Advance(30 * DAY)).expect(status(s, 11) == "Open" and safety)
    .then(Advance(32 * DAY)).expect(status(s, 11) == "Expired" and safety)

  run authorization_and_isolationTest = init.then(Request(1, 3))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Request(0, 1)).expect(outcome == "invalid" and s == before and safety)
    .then(Request(3, 1)).expect(outcome == "invalid" and s == before and safety)
    .then(Request(1, 1)).then(Advance(DAY)).then(Request(1, 2)).then(Request(2, 1))
    .expect(s.clocks.get(11).ready == 14 * DAY and s.clocks.get(12).ready == 15 * DAY
      and s.clocks.get(21).ready == 15 * DAY and s.clocks.get(22) == ZERO and safety)
    .then(Advance(2 * DAY)).then(Request(2, 2))
    .expect(s.clocks.get(22).ready == 16 * DAY and s.clocks.get(22).cap == 3
      and s.clocks.get(11).ready == 14 * DAY and s.clocks.get(12).ready == 15 * DAY
      and s.clocks.get(21).ready == 15 * DAY and safety)

  run funding_and_replay_preserve_clockTest = init.then(Request(1, 1))
    .then(Advance(DAY)).then(Funding(true, 1, 1, 1))
    .expect(s.clocks == before.clocks and s.clocks.get(11).ready == 14 * DAY and safety)
    .then(Funding(true, 1, 1, 1)).expect(outcome == "replay" and s == before and safety)
    .then(Funding(true, 2, 1, 1)).expect(outcome == "invalid" and s == before and safety)
    .then(Funding(false, 1, 1, 2)).expect(outcome == "invalid" and s == before and safety)
    .then(Advance(16 * DAY)).then(Request(1, 1))
    .expect(s.funded == before.funded and s.facts == before.facts and safety)

  run funding_at_notice_boundariesTest = init.then(Request(1, 1))
    .then(Advance(14 * DAY)).then(Funding(true, 1, 1, 1))
    .expect(status(s, 11) == "Open" and s.clocks.get(11).ready == 14 * DAY
      and s.clocks == before.clocks and safety)
    .then(Advance(16 * DAY - 1)).then(Funding(true, 1, 1, 2))
    .expect(status(s, 11) == "Open" and s.clocks.get(11).expiry == 16 * DAY
      and s.clocks == before.clocks and safety)
    .then(Advance(16 * DAY)).then(Funding(true, 1, 1, 3))
    .expect(status(s, 11) == "Expired" and s.clocks.get(11).ready == 14 * DAY
      and s.clocks == before.clocks and safety)
    .then(Request(1, 1))
    .expect(status(s, 11) == "CoolingDown" and s.clocks.get(11).ready == 30 * DAY
      and s.clocks.get(11).expiry == 32 * DAY and s.funded == before.funded
      and s.facts == before.facts and safety)
}
