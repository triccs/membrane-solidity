// PORT-ONLY T38 / N6 bounded lift of contracts/vaults/BridgeRecoveryLedger.sol.
// Source: docs/CS3-BRIDGE-RECOVERY-LEDGER.md §§Purpose, Boundedness and replay.
// Three lifetime lots; native amounts 0..4 in the random driver. Integer
// arithmetic abstracts uint256 overflow. Hashes are collision-free exact facts.
// MAX_LOTS_PER_CALL stays 32: only the lifetime lot universe is reduced to 3.
// Initialization is assumed complete. `owns` abstracts currentTotalShares > 0;
// ownership snapshots, factory authentication, owner targets and token custody
// are OUTSIDE this funding model. SetOwnership abstracts a valid escrow share
// change. Funding auth means onlyAuthorized, NOT custody/source authentication.
// Invalid/reverting calls are atomic stutters; replay returns inertly before
// validating the CURRENT head/page/remaining amount, exactly as Solidity does.
module bridge_recovery_funding {
  type Allocation = { lot: int, amount: int }
  type Repayment = { domain: int, source: int, amount: int, page: List[Allocation] }
  type Debit = { amount: int, closes: bool }
  type Ledger = {
    count: int, owns: bool,
    debited: int -> int, funded: int -> int,
    sourceLot: int -> int, debitFacts: int -> Debit,
    repayments: int -> Repayment,
    head: int, tail: int, prev: int -> int, next: int -> int,
    due: int, backing: int
  }

  pure val IDS = Set(0, 1, 2, 3)
  pure val SOURCES = Set(0, 1, 2, 3, 4)
  pure val KEYS = Set(0, 1, 2, 3, 4)
  pure val AMOUNTS = Set(0, 1, 2, 3, 4)
  pure val ZEROES = IDS.mapBy(_ => 0)
  pure val EMPTY: Ledger = {
    count: 0, owns: true, debited: ZEROES, funded: ZEROES,
    sourceLot: SOURCES.mapBy(_ => 0), debitFacts: Map(), repayments: Map(),
    head: 0, tail: 0, prev: ZEROES, next: ZEROES, due: 0, backing: 0
  }

  var s: Ledger
  // Transition ghosts make rollback, replay, source isolation and FIFO
  // independently inspectable state predicates, rather than action comments.
  var before: Ledger
  var outcome: str
  var operation: str
  var linkedSource: int
  // Captured from caller inputs OUTSIDE the acceptance/rejection branches.
  // Safety must detect missing guards even if a bad action labels itself applied.
  var attemptedAuth: bool
  var attemptedFreshZero: bool

  pure def remaining(x: Ledger, id: int): int = x.debited.get(id) - x.funded.get(id)
  pure def openIds(x: Ledger): List[int] =
    range(1, x.count + 1).foldl(List(), (acc, id) =>
      if (remaining(x, id) > 0) acc.append(id) else acc)
  pure def total(m: int -> int): int = Set(1, 2, 3).fold(0, (a, id) => a + m.get(id))

  // Literal O(1) neighbor rewiring; no historical-lot scan in these helpers.
  pure def appendLot(x: Ledger, id: int): Ledger = {
    ...x, head: if (x.tail == 0) id else x.head, tail: id,
    next: if (x.tail == 0) x.next else x.next.put(x.tail, id),
    prev: x.prev.put(id, x.tail)
  }
  pure def unlinkLot(x: Ledger, id: int): Ledger = {
    val p = x.prev.get(id)
    val n = x.next.get(id)
    val ps = if (n == 0) x.prev else x.prev.put(n, p)
    val ns = if (p == 0) x.next else x.next.put(p, n)
    {
      ...x, head: if (p == 0) n else x.head,
      tail: if (n == 0) p else x.tail,
      prev: ps.put(id, 0), next: ns.put(id, 0)
    }
  }
  pure def fundLot(x: Ledger, id: int, amount: int): Ledger = {
    val updated = { ...x, funded: x.funded.put(id, x.funded.get(id) + amount) }
    if (amount == remaining(x, id)) unlinkLot(updated, id) else updated
  }
  pure def recordFunding(x: Ledger, key: int, facts: Repayment, amount: int): Ledger = {
    ...x, repayments: x.repayments.put(key, facts),
    due: x.due - amount, backing: x.backing + amount
  }

  action finish(nextState: Ledger, result: str, op: str, source: int): bool = all {
    s' = nextState, before' = s, outcome' = result,
    operation' = op, linkedSource' = source
  }
  action init: bool = all {
    s' = EMPTY, before' = EMPTY, outcome' = "init",
    operation' = "init", linkedSource' = 0,
    attemptedAuth' = true, attemptedFreshZero' = false
  }
  action SetOwnership(auth: bool, owns: bool): bool = all {
    attemptedAuth' = auth, attemptedFreshZero' = false,
    if (auth) finish({ ...s, owns: owns }, "applied", "ownership", 0)
    else finish(s, "invalid", "ownership", 0)
  }

  // recordBridgeDebit: zero consumes source identity, not a lot; closing
  // needs a positive debit and positive ownership. Permanent facts checked first.
  action RecordDebit(auth: bool, source: int, amount: int, closes: bool): bool = {
    val facts = { amount: amount, closes: closes }
    all {
      attemptedAuth' = auth, attemptedFreshZero' = false,
      if (not(auth) or source == 0 or amount < 0)
        finish(s, "invalid", "debit", source)
      else if (s.debitFacts.keys().contains(source))
        finish(s, if (s.debitFacts.get(source) == facts) "replay" else "invalid", "debit", source)
      else if (amount == 0)
        if (closes) finish(s, "invalid", "debit", source)
        else finish({ ...s, debitFacts: s.debitFacts.put(source, facts) }, "applied", "debit", source)
      else if (not(s.owns)) finish(s, "invalid", "debit", source)
      else all {
        // Bound restriction, NOT a Solidity revert: stop creating a fourth lot.
        s.count < 3,
        finish(appendLot({
          ...s, count: s.count + 1, owns: not(closes),
          debited: s.debited.put(s.count + 1, amount),
          sourceLot: s.sourceLot.put(source, s.count + 1),
          debitFacts: s.debitFacts.put(source, facts), due: s.due + amount
        }, s.count + 1), "applied", "debit", source)
      }
    }
  }

  // Process the whole calldata page in a PURE temporary accumulator. A bad
  // later allocation discards every earlier fund/unlink and the repayment key.
  pure def applyPage(x: Ledger, page: List[Allocation]): { ok: bool, ledger: Ledger, amount: int } =
    range(0, page.length()).foldl({ ok: true, ledger: x, amount: 0 }, (acc, i) => {
      val a = page.nth(i)
      val valid = acc.ok and a.amount > 0 and a.lot > 0 and a.lot <= acc.ledger.count
        and a.lot == acc.ledger.head
      if (not(valid)) { ...acc, ok: false }
      else {
        val rem = remaining(acc.ledger, a.lot)
        if (a.amount > rem or (i + 1 < page.length() and a.amount < rem))
          { ...acc, ok: false }
        else { ok: true, ledger: fundLot(acc.ledger, a.lot, a.amount), amount: acc.amount + a.amount }
      }
    })

  action RecordFifo(auth: bool, key: int, page: List[Allocation], maxLots: int): bool = {
    val facts: Repayment = { domain: 1, source: 0, amount: 0, page: page }
    all {
      attemptedAuth' = auth,
      attemptedFreshZero' = (not(s.repayments.keys().contains(key))
        and page.foldl(false, (zero, a) => zero or a.amount == 0)),
      if (not(auth) or key == 0) finish(s, "invalid", "fifo", 0)
      else if (s.repayments.keys().contains(key))
        finish(s, if (s.repayments.get(key) == facts) "replay" else "invalid", "fifo", 0)
      else if (maxLots <= 0 or maxLots > 32 or page.length() == 0 or page.length() > maxLots)
        finish(s, "invalid", "fifo", 0)
      else {
        val proposed = applyPage(s, page)
        if (not(proposed.ok) or proposed.amount > s.due) finish(s, "invalid", "fifo", 0)
        else finish(recordFunding(proposed.ledger, key, facts, proposed.amount), "applied", "fifo", 0)
      }
    }
  }

  action RecordSource(auth: bool, key: int, source: int, amount: int): bool = {
    val facts: Repayment = { domain: 2, source: source, amount: amount, page: List() }
    val id = s.sourceLot.get(source)
    all {
      attemptedAuth' = auth,
      attemptedFreshZero' = (not(s.repayments.keys().contains(key)) and amount == 0),
      if (not(auth) or key == 0) finish(s, "invalid", "source", source)
      else if (s.repayments.keys().contains(key))
        finish(s, if (s.repayments.get(key) == facts) "replay" else "invalid", "source", source)
      else if (amount <= 0 or id == 0 or amount > remaining(s, id) or amount > s.due)
        finish(s, "invalid", "source", source)
      else finish(recordFunding(fundLot(s, id, amount), key, facts, amount), "applied", "source", source)
    }
  }

  // §Purpose: independent sum oracle, not the due/backing update formula.
  val inv_conservation = s.due >= 0 and s.backing >= 0
    and s.backing == total(s.funded)
    and s.due + s.backing == total(s.debited)
    and Set(1, 2, 3).forall(id => s.funded.get(id) >= 0 and remaining(s, id) >= 0)

  // §Purpose: exact membership, oldest-first order, reciprocal neighbor links,
  // and cleared links for completed/nonexistent lots; checks middle removal.
  val inv_queue = {
    val ids = openIds(s)
    s.head == (if (ids.length() == 0) 0 else ids.nth(0))
      and s.tail == (if (ids.length() == 0) 0 else ids.nth(ids.length() - 1))
      and ids.indices().forall(i =>
        s.prev.get(ids.nth(i)) == (if (i == 0) 0 else ids.nth(i - 1))
        and s.next.get(ids.nth(i)) == (if (i + 1 == ids.length()) 0 else ids.nth(i + 1)))
      and IDS.exclude(ids.foldl(Set(), (acc, id) => acc.union(Set(id))))
        .forall(id => s.prev.get(id) == 0 and s.next.get(id) == 0)
  }

  // §Boundedness and replay: source -> lot is injective for positive debits;
  // zero-debit identities persist with no entitlement.
  val inv_source_identity =
    SOURCES.forall(src => if (s.debitFacts.keys().contains(src)) {
      val f = s.debitFacts.get(src)
      val id = s.sourceLot.get(src)
      if (f.amount == 0) id == 0 and not(f.closes)
      else id > 0 and id <= s.count and s.debited.get(id) == f.amount
    } else s.sourceLot.get(src) == 0)
    and Set(1, 2, 3).forall(id => id > s.count or SOURCES.filter(src => s.sourceLot.get(src) == id).size() == 1)

  // §Purpose: source funding changes exactly its linked lot, never any other.
  val inv_source_isolation = operation != "source" or outcome != "applied"
    or Set(1, 2, 3).forall(id => id == before.sourceLot.get(linkedSource)
      or s.funded.get(id) == before.funded.get(id))

  // §Purpose: funding any younger lot requires all older lots fully funded.
  // This oracle uses numeric creation order, independently of stored links.
  val inv_fifo_prefix = operation != "fifo" or outcome != "applied"
    or Set(1, 2, 3).forall(id => s.funded.get(id) == before.funded.get(id)
      or Set(1, 2, 3).forall(older => older >= id or remaining(s, older) == 0))

  // §Boundedness and replay: invalid auth/page/order/overfund/conflict and exact
  // replay preserve ALL contract-modeled storage, including permanent keys.
  val inv_atomic_noop = (outcome != "invalid" and outcome != "replay") or s == before
  // §Boundedness and replay: independently derived attempted-input guards.
  // Neither implication trusts `outcome` to decide whether it applies.
  val inv_attempted_authorization = attemptedAuth or (s == before and outcome == "invalid")
  val inv_fresh_zero_rejected = not(attemptedFreshZero) or (s == before and outcome == "invalid")

  val inv_permanent_facts = before.debitFacts.keys().forall(k =>
      s.debitFacts.keys().contains(k) and s.debitFacts.get(k) == before.debitFacts.get(k))
    and before.repayments.keys().forall(k =>
      s.repayments.keys().contains(k) and s.repayments.get(k) == before.repayments.get(k))
    and s.count >= before.count
    and Set(1, 2, 3).forall(id => id > before.count or s.debited.get(id) == before.debited.get(id))
    and SOURCES.forall(src => before.sourceLot.get(src) == 0
      or s.sourceLot.get(src) == before.sourceLot.get(src))

  val safety = inv_conservation and inv_queue and inv_source_identity
    and inv_source_isolation and inv_fifo_prefix and inv_atomic_noop and inv_permanent_facts
    and inv_attempted_authorization and inv_fresh_zero_rejected

  action step = {
    nondet auth = Set(true, false).oneOf()
    nondet src = SOURCES.oneOf()
    nondet key = KEYS.oneOf()
    nondet amount = AMOUNTS.oneOf()
    nondet closes = Set(true, false).oneOf()
    nondet cap = Set(0, 1, 2, 3, 32, 33).oneOf()
    nondet a = IDS.oneOf()
    nondet b = IDS.oneOf()
    nondet c = IDS.oneOf()
    nondet len = Set(0, 1, 2, 3).oneOf()
    nondet secondAmount = AMOUNTS.oneOf()
    val randomPage = List({ lot: a, amount: amount }, { lot: b, amount: secondAmount },
      { lot: c, amount: amount }).slice(0, len)
    val fullPage = openIds(s).foldl(List(), (acc, id) => acc.append({ lot: id, amount: remaining(s, id) }))
    any {
      RecordDebit(auth, src, amount, closes), SetOwnership(auth, closes),
      RecordSource(auth, key, src, amount), RecordFifo(auth, key, randomPage, cap),
      RecordFifo(auth, key, fullPage.slice(0, if (len < fullPage.length()) len else fullPage.length()), cap)
    }
  }

  action threeLots = init.then(RecordDebit(true, 1, 2, false))
    .then(RecordDebit(true, 2, 2, false)).then(RecordDebit(true, 3, 2, false))

  run middle_source_then_fifo_head_tailTest = threeLots
    .then(RecordSource(true, 1, 2, 2))
    .expect((s.head == 1 and s.tail == 3 and s.next.get(1) == 3 and s.prev.get(3) == 1) and safety)
    .then(RecordFifo(true, 2, List({ lot: 1, amount: 2 }, { lot: 3, amount: 2 }), 2))
    .expect((s.head == 0 and s.tail == 0 and s.due == 0 and s.backing == 6) and safety)

  run later_allocation_rolls_backTest = threeLots
    .then(RecordFifo(true, 1, List({ lot: 1, amount: 2 }, { lot: 2, amount: 3 }), 2))
    .expect((outcome == "invalid" and s == before and not(s.repayments.keys().contains(1))) and safety)
    .then(RecordFifo(true, 1, List({ lot: 1, amount: 2 }), 1))
    .expect((outcome == "applied" and s.head == 2) and safety)

  run replay_after_head_change_and_domain_conflictTest = threeLots
    .then(RecordFifo(true, 1, List({ lot: 1, amount: 2 }), 1))
    // maxLots is NOT in factsHash; exact replay precedes even page validation.
    .then(RecordFifo(true, 1, List({ lot: 1, amount: 2 }), 0))
    .expect((outcome == "replay" and s.head == 2 and s == before) and safety)
    .then(RecordSource(true, 1, 2, 2))
    .expect((outcome == "invalid" and s == before) and safety)
    .then(RecordSource(true, 2, 2, 2))
    .then(RecordSource(true, 2, 2, 2))
    .expect((outcome == "replay" and s.head == 3 and s == before) and safety)

  run zero_debit_and_authenticationTest = init
    .then(RecordDebit(true, 1, 0, false))
    .then(RecordSource(true, 1, 1, 1))
    .expect((outcome == "invalid" and s.count == 0 and s.debitFacts.keys().contains(1)) and safety)
    .then(RecordDebit(true, 1, 1, false))
    .expect((outcome == "invalid" and s == before) and safety)
    .then(RecordDebit(false, 2, 2, false))
    .expect((outcome == "invalid" and s.count == 0) and safety)

  run unauthorized_source_fundingTest = threeLots
    .then(RecordSource(false, 1, 2, 1))
    .expect(not(attemptedAuth) and s == before and outcome == "invalid" and safety)

  run unauthorized_fifo_fundingTest = threeLots
    .then(RecordFifo(false, 1, List({ lot: 1, amount: 1 }), 1))
    .expect(not(attemptedAuth) and s == before and outcome == "invalid" and safety)

  run fresh_zero_source_fundingTest = threeLots
    .then(RecordSource(true, 1, 2, 0))
    .expect(attemptedFreshZero and s == before and outcome == "invalid" and safety)

  run fresh_zero_fifo_fundingTest = threeLots
    .then(RecordFifo(true, 1, List({ lot: 1, amount: 0 }), 1))
    .expect(attemptedFreshZero and s == before and outcome == "invalid" and safety)
}
