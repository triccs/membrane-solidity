// PORT-ONLY source-linked queue model. See docs/CS3-CARRY-FULL-CLOSE-MATURITY-PROOF.md.
// Exact integers; finite driver is NOT unbounded or bytecode verification.
// Solidity: CuratorCarryLedger.sol:411-445,836-982 (original SHA in memo).
module carry_full_close_maturity_rewritten_controls {
  type Lot = { ts: int, c: int, w: int }
  type Point = { ts: int, live: int, integral: int }
  type Event = { ts: int, mature: int, pending: int, eligible: int }
  type State = { lots: List[Lot], head: int, tail: int, base: int, baseW: int,
    mature: int, live: int, graceStart: int, graceEnd: int,
    history: List[Point], updates: List[Event], exposures: List[Point], kinds: List[int] }
  pure val D = 4 // Reduced duration; induction argument is for every D > 0.
  pure val MAX_TIME = 12
  pure val MAX_LIVE = 6
  pure val MAX_LOTS = 5
  pure val U64 = 18446744073709551615
  pure val U256 = 115792089237316195423570985008687907853269984665640564039457584007913129639935
  pure val CAP = U256 / U64
  pure val EMPTY: State = { lots: List(), head: 0, tail: 0, base: 0, baseW: 0,
    mature: 0, live: 0, graceStart: 0, graceEnd: 0,
    history: List(), updates: List(), exposures: List(), kinds: List() }
  var s: State
  var before: State
  var clock: int
  var oldResult: State
  var candidateResult: State
  var full: bool
  var removed: int
  var expired: int
  var consumed: int
  var fromMature: int

  pure def minI(a: int, b: int): int = if (a < b) a else b
  pure def atC(x: State, i: int): int = if (i < 0) 0 else x.lots[i].c
  pure def atW(x: State, i: int): int = if (i < 0) 0 else x.lots[i].w
  pure def amount(x: State, i: int): int = x.lots[i].c - atC(x, i - 1)
  pure def pending(x: State): int = if (x.head == x.tail) 0 else atC(x, x.tail - 1) - x.base
  pure def pendingW(x: State): int = if (x.head == x.tail) 0 else atW(x, x.tail - 1) - x.baseW
  pure def sumActive(x: State): int = x.lots.foldl({ i: 0, total: 0 }, (a, _) =>
    { i: a.i + 1, total: a.total + (if (x.head <= a.i and a.i < x.tail) amount(x, a.i) else 0) }).total
  pure def sumActiveW(x: State): int = x.lots.foldl({ i: 0, total: 0 }, (a, lot) =>
    { i: a.i + 1, total: a.total + (if (x.head <= a.i and a.i < x.tail) amount(x, a.i) * lot.ts else 0) }).total
  pure def putLot(xs: List[Lot], index: int, lot: Lot): List[Lot] =
    if (index == xs.length()) xs.append(lot)
    else xs.foldl({ i: 0, result: List() }, (a, existing) =>
      { i: a.i + 1, result: a.result.append(if (a.i == index) lot else existing) }).result
  pure def reset(x: State): State = { ...x, head: 0, tail: 0, base: 0, baseW: 0 }

  // Binary searches, including inactive expired prefix in their index bound.
  pure def firstAfterStep(x: State, cutoff: int, b: { lo: int, hi: int }): { lo: int, hi: int } =
    if (b.lo == b.hi) b else {
      val mid = (b.lo + b.hi) / 2
      if (x.lots[mid].ts <= cutoff) { lo: mid + 1, hi: b.hi }
      else { lo: b.lo, hi: mid }
    }
  pure def firstAfter(x: State, cutoff: int): int = {
    val result = x.lots.foldl({ lo: x.head, hi: x.tail }, (b, _) => firstAfterStep(x, cutoff, b))
    firstAfterStep(x, cutoff, result).lo
  }
  pure def firstAmountStep(x: State, target: int, b: { lo: int, hi: int }): { lo: int, hi: int } =
    if (b.lo == b.hi) b else {
      val mid = (b.lo + b.hi) / 2
      if (x.lots[mid].c < target) { lo: mid + 1, hi: b.hi }
      else { lo: b.lo, hi: mid }
    }
  pure def firstAmount(x: State, target: int): int = {
    val result = x.lots.foldl({ lo: x.head, hi: x.tail }, (b, _) => firstAmountStep(x, target, b))
    firstAmountStep(x, target, result).lo
  }
  pure def expiryHead(x: State, now: int): int =
    if (x.head == x.tail or now < D) x.head else firstAfter(x, now - D)
  pure def expiryAmount(x: State, now: int): int = {
    val h = expiryHead(x, now)
    if (h == x.head) 0 else atC(x, h - 1) - x.base
  }
  pure def expire(x: State, now: int): State = {
    val h = expiryHead(x, now)
    if (h == x.head) x else {
      val updated = { ...x, head: h, base: atC(x, h - 1), baseW: atW(x, h - 1),
        mature: x.mature + expiryAmount(x, now) }
      if (h == x.tail) reset(updated) else updated
    }
  }
  pure def appendLot(x: State, now: int, n: int): State = {
    val merge = if (x.tail == x.head) false else x.lots[x.tail - 1].ts == now
    val c = if (x.tail == x.head) x.base else atC(x, x.tail - 1)
    val w = if (x.tail == x.head) x.baseW else atW(x, x.tail - 1)
    val lot = { ts: now, c: c + n, w: w + n * now }
    { ...x, lots: putLot(x.lots, if (merge) x.tail - 1 else x.tail, lot),
      tail: if (merge) x.tail else x.tail + 1 }
  }
  pure def consume(x: State, n: int): State = {
    val remaining = pending(x) - minI(n, pending(x))
    if (minI(n, pending(x)) == 0) x
    else if (remaining == 0) reset(x)
    else {
      val target = x.base + remaining
      val i = firstAmount(x, target)
      val boundary = x.lots[i]
      val changed = { ts: boundary.ts, c: target,
        w: atW(x, i - 1) + (target - atC(x, i - 1)) * boundary.ts }
      { ...x, tail: i + 1, lots: if (boundary.c == target) x.lots else putLot(x.lots, i, changed) }
    }
  }
  pure def viewAt(x: State, now: int): Event = {
    val h = expiryHead(x, now)
    val q = expiryAmount(x, now)
    val qw = if (h == x.head) 0 else atW(x, h - 1) - x.baseW
    val young = pending(x) - q
    val age = young * now - (pendingW(x) - qw)
    { ts: now, mature: x.mature + q, pending: young,
      eligible: x.mature + q + age / D }
  }
  pure def oldInner(x: State, now: int, nextExposure: int): State = {
    val e = expire(x, now)
    if (nextExposure > x.live) {
      val a = appendLot(e, now, nextExposure - x.live)
      if (x.graceStart == 0) { ...a, graceStart: now, graceEnd: now + D } else a
    } else {
      val used = minI(x.live - nextExposure, pending(e))
      val c = consume(e, x.live - nextExposure)
      { ...c, mature: e.mature - (x.live - nextExposure - used) }
    }
  }
  pure def candidateInner(x: State, now: int, nextExposure: int): State =
    if (nextExposure == 0) reset({ ...x, mature: 0 }) else oldInner(x, now, nextExposure)
  // Outer timestamp/cap/state/history checks are shared UNCHANGED source. This
  // common projection is not independent verification of Solidity outer code.
  pure def checkpoint(x: State, now: int, nextExposure: int, fast: bool): State = {
    if (nextExposure == x.live) x else {
      val inner = if (fast) candidateInner(x, now, nextExposure) else oldInner(x, now, nextExposure)
      val count = x.history.length()
      val cumulative = if (count == 0) 0 else
        x.history[count - 1].integral + x.live * (now - x.history[count - 1].ts)
      val point = { ts: now, live: nextExposure, integral: cumulative }
      val history = if (count == 0) List(point)
        else if (x.history[count - 1].ts == now) x.history.slice(0, count - 1).append(point)
        else x.history.append(point)
      { ...inner, live: nextExposure, history: history,
        updates: x.updates.append(viewAt(inner, now)), exposures: x.exposures.append(point),
        kinds: x.kinds.append(0).append(1) }
    }
  }

  // Stronger than active-only order: the ENTIRE logical prefix [0,tail) is
  // increasing, even before head. This gives tail <= U64+1 and safe midpoints.
  pure def representation(x: State): bool = {
    if (not(0 <= x.head and x.head <= x.tail and x.tail <= x.lots.length())) false
    else if (x.head == x.tail) x.head == 0 and x.base == 0 and x.baseW == 0
    else x.base == atC(x, x.head - 1) and x.baseW == atW(x, x.head - 1)
      and x.lots.foldl({ i: 0, ok: true }, (a, lot) => { i: a.i + 1, ok: a.ok and
        (if (a.i >= x.tail) true else
          amount(x, a.i) > 0
          and lot.w - atW(x, a.i - 1) == amount(x, a.i) * lot.ts
          and lot.ts >= 0
          and (if (a.i == 0) true else x.lots[a.i - 1].ts < lot.ts)) }).ok
  }
  pure def uints(x: State): bool = x.mature >= 0 and x.mature <= U256
    and x.live >= 0 and x.live <= CAP and x.base >= 0 and x.base <= U256
    and x.baseW >= 0 and x.baseW <= U256 and x.graceStart >= 0 and x.graceStart <= U64
    and x.graceEnd >= 0 and x.graceEnd <= U64
    and x.lots.foldl(true, (ok, l) => ok and l.ts >= 0 and l.ts <= U64
      and l.c >= 0 and l.c <= U256 and l.w >= 0 and l.w <= U256)
    and x.history.foldl(true, (ok, p) => ok and p.integral >= 0 and p.integral <= U256)
  pure def historyValid(x: State): bool =
    if (x.history.length() == 0) x.live == 0
    else x.history[x.history.length() - 1].live == x.live
      and x.history.foldl({ i: 0, ok: true }, (a, point) => { i: a.i + 1, ok: a.ok and
        (if (a.i == 0) point.integral == 0 else
          point.ts > x.history[a.i - 1].ts and
          point.integral == x.history[a.i - 1].integral
            + x.history[a.i - 1].live * (point.ts - x.history[a.i - 1].ts)) }).ok

  action init: bool = all { s' = EMPTY, before' = EMPTY, clock' = 0,
    oldResult' = EMPTY, candidateResult' = EMPTY, full' = false,
    removed' = 0, expired' = 0, consumed' = 0, fromMature' = 0 }
  action Record(nextExposure: int): bool = {
    val old = checkpoint(s, clock, nextExposure, false)
    val candidate = checkpoint(s, clock, nextExposure, true)
    val q = expiryAmount(s, clock)
    val isFull = nextExposure == 0 and s.live > 0
    all {
      nextExposure >= 0 and nextExposure <= MAX_LIVE,
      old.tail <= MAX_LOTS and old.lots.length() <= MAX_LOTS,
      uints(candidate), // Do not assume the OLD full-close guard/output bound; test it below.
      s' = old, before' = s, oldResult' = old, candidateResult' = candidate,
      full' = isFull, removed' = if (isFull) s.live else 0,
      expired' = if (isFull) q else 0,
      consumed' = if (isFull) minI(s.live, pending(s) - q) else 0,
      fromMature' = if (isFull) s.live - minI(s.live, pending(s) - q) else 0,
      clock' = clock
    }
  }
  action Tick(delta: int): bool = all {
    delta >= 0 and delta <= 2 and clock + delta <= MAX_TIME,
    clock' = clock + delta, s' = s, before' = before,
    oldResult' = oldResult, candidateResult' = candidateResult, full' = full,
    removed' = removed, expired' = expired, consumed' = consumed, fromMature' = fromMature
  }
  action step: bool = any {
    nondet nextExposure = Set(0, 1, 2, 3, 4, 5, 6).oneOf()
    Record(nextExposure),
    nondet delta = Set(0, 1, 2).oneOf()
    Tick(delta)
  }
  val inv_uint_bounds = uints(s) and uints(oldResult) and uints(candidateResult)
  val inv_representation = representation(s)
  val inv_mass = s.mature + pending(s) == s.live and pending(s) == sumActive(s)
    and pendingW(s) == sumActiveW(s)
  val inv_expiry_prefix = expiryAmount(s, clock) >= 0 and expiryAmount(s, clock) <= pending(s)
    and representation(expire(s, clock))
    and expire(s, clock).mature + pending(expire(s, clock)) == s.live
  val inv_weighted_age = {
    val h = expiryHead(s, clock)
    val qw = if (h == s.head) 0 else atW(s, h - 1) - s.baseW
    val young = pending(s) - expiryAmount(s, clock)
    val age = young * clock - (pendingW(s) - qw)
    age >= 0 and age <= young * D and viewAt(s, clock).eligible <= s.live
  }
  val inv_prefix_arithmetic_bounds = s.base <= s.mature and
    (if (s.head == s.tail) true else
      atC(s, s.tail - 1) <= s.live and s.tail <= atC(s, s.tail - 1)
      and s.lots.foldl({ i: 0, ok: true }, (a, lot) => { i: a.i + 1,
        ok: a.ok and (if (a.i < s.tail) lot.w <= U64 * lot.c else true) }).ok)
  val inv_event_order = s.updates.length() == s.exposures.length()
    and s.kinds.length() == 2 * s.updates.length()
    and s.kinds.foldl({ i: 0, ok: true }, (a, kind) => { i: a.i + 1,
      ok: a.ok and kind == a.i - 2 * (a.i / 2) }).ok
  val inv_history = historyValid(s)
  val inv_prefix_time_bound = s.lots.foldl({ i: 0, ok: true }, (a, lot) => { i: a.i + 1,
      ok: a.ok and (if (a.i < s.tail) lot.ts <= clock else true) }).ok
    and s.tail <= clock + 1 and s.head + s.tail <= 2 * (U64 + 1)
  val inv_equivalence = oldResult == candidateResult
  val inv_full_guard = not(full) or (expired >= 0 and expired <= pending(before)
    and consumed == pending(before) - expired
    and fromMature == before.mature + expired and removed == before.mature + pending(before))
  val inv_full_backing_grace = not(full) or (s.lots == before.lots
    and s.head == 0 and s.tail == 0 and s.base == 0 and s.baseW == 0 and s.mature == 0
    and s.graceStart == before.graceStart and s.graceEnd == before.graceEnd)
  val safety = inv_uint_bounds and inv_representation and inv_mass and inv_expiry_prefix and inv_weighted_age
    and inv_prefix_arithmetic_bounds and inv_event_order and inv_history and inv_prefix_time_bound and inv_equivalence and inv_full_guard and inv_full_backing_grace

  run sameTimestampMergeTest = init.then(Record(2)).then(Record(5))
    .expect(s.tail == 1 and s.lots[0].c == 5 and safety)
  run mixedExpiryPartialBoundaryAndMergeTest = init.then(Record(2))
    .then(Tick(2)).then(Record(5)).then(Tick(2)).then(Record(3))
    .expect(s.head == 1 and s.mature == 2 and pending(s) == 1 and s.lots[1].w == 2 and safety)
    .then(Record(4)).then(Record(5))
    .expect(s.head == 1 and s.tail == 3 and s.lots[2].c == 5 and s.lots[2].w == 10 and safety)
  run mixedExpiryFullCloseTest = init.then(Record(2)).then(Tick(2)).then(Record(5))
    .then(Tick(2)).then(Record(0))
    .expect(expired == 2 and consumed == 3 and fromMature == 2 and safety)
  run fullCloseThenSameTimestampRefillTest = init.then(Tick(1)).then(Record(4))
    .then(Record(0)).expect(inv_full_backing_grace and safety)
    .then(Record(3)).expect(s.tail == 1 and s.graceStart == 1 and s.lots.length() == 1 and safety)
  run laterRefillAndFullyExpiredCloseTest = init.then(Tick(1)).then(Record(4))
    .then(Tick(2)).then(Tick(2)).then(Record(0))
    .expect(expired == 4 and consumed == 0 and fromMature == 4 and safety)
    .then(Tick(1)).then(Record(2)).expect(s.graceStart == 1 and s.lots[0].ts == 6 and safety)
  run exactBoundaryTruncationTest = init.then(Record(2)).then(Tick(1)).then(Record(5))
    .then(Record(2)).expect(s.tail == 1 and s.lots.length() == 2 and safety)
    .then(Record(4)).expect(s.tail == 2 and s.lots.length() == 2 and safety)
  run exactExpiryAndHistoryCoalescenceTest = init.then(Record(3))
    .then(Tick(2)).then(Tick(2)).then(Record(1))
    .expect(s.mature == 1 and pending(s) == 0 and safety)
    .then(Record(0)).expect(s.history.length() == 2 and s.history[1].integral == 12 and safety)
}
