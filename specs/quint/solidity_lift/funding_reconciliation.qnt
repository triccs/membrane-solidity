// Bounded allocation journal model, fresh reconciler state.
// Assumes authentic fixed ledger weights and canonical unique complete prefix.
// Models no custody, current physical capital, debit, payout or integration auth.
module funding_reconciliation {
  pure val MODE = "base"
  pure val OWNERS = Set(1, 2, 3, 4)
  pure val LOTS = Set(1, 2)
  pure val ZERO = OWNERS.mapBy(_ => 0)
  pure val PREFIX = 4
  // Real max page32 is scaled to2; four entries isolate cap from remaining.
  pure val PAGE_CAP = 2
  pure val FUNDING_CAP = 6
  pure val JOB_CAP = 6
  pure def weight(lot: int, owner: int): int =
    if (lot == 1) { if (owner <= 3) 1 else 0 }
    else { if (owner == 1) 2 else if (owner == 2) 3 else 0 }
  pure def denominator(lot: int): int = if (lot == 1) 3 else 5
  pure def target(lot: int, owner: int, funding: int): int = funding * weight(lot, owner) / denominator(lot)
  // Independent bounded floor oracle counts admissible quotient candidates;
  // no division and no read of implementation Job credits/reserve/cursor.
  pure def oracleTarget(lot: int, owner: int, funding: int): int =
    Set(1, 2, 3, 4, 5, 6).filter(q => q * denominator(lot) <= funding * weight(lot, owner)).size()
  pure def allocated(lot: int, funding: int): int = OWNERS.fold(0, (n, owner) => n + oracleTarget(lot, owner, funding))
  pure def residue(lot: int, funding: int): int = funding - allocated(lot, funding)
  type Fact = { lot: int, from: int, to: int, reserve: int }
  type Job = { lot: int, from: int, to: int, reserve: int, cursor: int,
    weightSum: int, creditSum: int, credits: int -> int, done: bool }
  type State = { actual: int -> int, approved: int -> int, reserves: int -> int,
    active: int -> int, jobs: int -> Job, count: int }
  // Independent observer of accepted start/page/seal events. Frozen endpoint
  // facts do not read implementation Job fields; approved targets are computed
  // from fixed weights, not the implementation's staged sums or reserve result.
  type Oracle = { facts: int -> Fact, cursors: int -> int, sealed: Set[int],
    approved: int -> int, open: int -> int, count: int }
  pure val EMPTY: State = { actual: LOTS.mapBy(_ => 0), approved: LOTS.mapBy(_ => 0),
    reserves: LOTS.mapBy(_ => 0), active: LOTS.mapBy(_ => 0), jobs: Map(), count: 0 }
  pure val EMPTY_ORACLE: Oracle = { facts: Map(), cursors: Map(), sealed: Set(),
    approved: LOTS.mapBy(_ => 0), open: LOTS.mapBy(_ => 0), count: 0 }
  var s: State
  var oracle: Oracle
  var before: State
  var operation: str
  var refInert: bool
  action finish(nextState: State, nextOracle: Oracle, op: str, inert: bool): bool = all {
    s' = nextState, oracle' = nextOracle, before' = s, operation' = op, refInert' = inert
  }
  action init = all { s' = EMPTY, oracle' = EMPTY_ORACLE, before' = EMPTY,
    operation' = "init", refInert' = true }
  pure def refStart(x: State, o: Oracle, lot: int): bool = LOTS.contains(lot)
    and o.count < JOB_CAP and o.open.get(lot) == 0 and x.actual.get(lot) > o.approved.get(lot)
  pure def refPage(o: Oracle, id: int, cursor: int, count: int): bool =
    if (not(o.facts.keys().contains(id)) or o.sealed.contains(id)) false
    else cursor == o.cursors.get(id) and count >= 1 and count <= PAGE_CAP
      and count <= PREFIX - o.cursors.get(id)
  pure def refSeal(o: Oracle, id: int): bool = o.facts.keys().contains(id)
    and not(o.sealed.contains(id)) and o.cursors.get(id) == PREFIX
  action Funding(lot: int, amount: int, auth: bool): bool = {
    val allowed = auth and LOTS.contains(lot) and amount > 0 and s.actual.get(lot) + amount <= FUNDING_CAP
    if (not(allowed)) finish(s, oracle, "funding", true)
    else {
      val funded = s.actual.put(lot, s.actual.get(lot) + amount)
      // Isolated control: source funding must not rewrite a job's frozen F1.
      val jobs = if (MODE == "live-endpoint") s.jobs.keys().mapBy(id => {
        val j = s.jobs.get(id)
        if (j.lot == lot and not(j.done)) { ...j, to: funded.get(lot) } else j
      }) else s.jobs
      finish({ ...s, actual: funded, jobs: jobs }, oracle, "funding", false)
    }
  }
  action Start(lot: int): bool = {
    val validRef = refStart(s, oracle, lot)
    // Implementation acceptance reads implementation state only. Reference
    // acceptance independently reads oracle count/open/approved endpoints.
    val validModel = LOTS.contains(lot) and s.count < JOB_CAP
      and (s.active.get(lot) == 0 or MODE == "overwrite-active-job")
      and (s.actual.get(lot) > s.approved.get(lot)
        or (MODE == "accept-no-new-funding" and s.actual.get(lot) == s.approved.get(lot)))
    val nextOracle = if (validRef) {
      val id = oracle.count + 1
      val f = { lot: lot, from: oracle.approved.get(lot), to: s.actual.get(lot),
        reserve: residue(lot, oracle.approved.get(lot)) }
      { ...oracle, count: id, facts: oracle.facts.put(id, f),
        cursors: oracle.cursors.put(id, 0), open: oracle.open.put(lot, id) }
    } else oracle
    if (not(validModel)) finish(s, nextOracle, "start", not(validRef))
    else {
      val id = s.count + 1
      val j = { lot: lot, from: s.approved.get(lot), to: s.actual.get(lot), reserve: s.reserves.get(lot),
        cursor: 0, weightSum: 0, creditSum: 0, credits: ZERO, done: false }
      finish({ ...s, count: id, jobs: s.jobs.put(id, j), active: s.active.put(lot, id) },
        nextOracle, "start", not(validRef))
    }
  }
  action Process(id: int, expected: int, count: int): bool = {
    val validRef = refPage(oracle, id, expected, count)
    val validModel = if (not(s.jobs.keys().contains(id))) false else {
      val j = s.jobs.get(id)
      not(j.done) and (expected == j.cursor or MODE == "stale-page-accepted")
        and count >= 1 and count <= PAGE_CAP and count <= PREFIX - j.cursor
    }
    val nextOracle = if (validRef) { ...oracle, cursors: oracle.cursors.put(id, oracle.cursors.get(id) + count) } else oracle
    if (not(validModel)) finish(s, nextOracle, "process", not(validRef))
    else {
      val j = s.jobs.get(id)
      val stop = j.cursor + count
      val page = OWNERS.filter(owner => owner > j.cursor and owner <= stop)
      val credits = OWNERS.mapBy(owner => if (page.contains(owner)) {
        if (MODE == "increment-floor") (j.to - j.from) * weight(j.lot, owner) / denominator(j.lot)
        else target(j.lot, owner, j.to) - target(j.lot, owner, j.from)
      } else j.credits.get(owner))
      val w = j.weightSum + page.fold(0, (n, owner) => n + weight(j.lot, owner))
      val k = OWNERS.fold(0, (n, owner) => n + credits.get(owner))
      val nextJob = { ...j, cursor: if (MODE == "skip-cursor") stop + 1 else stop,
        credits: credits, weightSum: w, creditSum: k }
      finish({ ...s, jobs: s.jobs.put(id, nextJob) }, nextOracle, "process", not(validRef))
    }
  }
  action Seal(id: int): bool = {
    val validRef = refSeal(oracle, id)
    val validModel = if (not(s.jobs.keys().contains(id))) false else {
      val j = s.jobs.get(id)
      not(j.done) and ((j.cursor == PREFIX and j.weightSum == denominator(j.lot)) or MODE == "premature-seal")
    }
    val nextOracle = if (validRef) {
      val f = oracle.facts.get(id)
      { ...oracle, sealed: oracle.sealed.union(Set(id)), approved: oracle.approved.put(f.lot, f.to), open: oracle.open.put(f.lot, 0) }
    } else oracle
    if (not(validModel)) finish(s, nextOracle, "seal", not(validRef))
    else {
      val j = s.jobs.get(id)
      val r = if (MODE == "erase-residue") 0 else j.reserve + (j.to - j.from) - j.creditSum
      val rs = s.reserves.put(j.lot, r)
      val reserveState = if (MODE == "cross-lot-reserve") rs.put(if (j.lot == 1) 2 else 1, r) else rs
      finish({ ...s, approved: s.approved.put(j.lot, j.to), reserves: reserveState,
        active: s.active.put(j.lot, 0), jobs: s.jobs.put(id, { ...j, done: true }) },
        nextOracle, "seal", not(validRef))
    }
  }
  // Getter result models success/revert and value, not ABI or revert selectors.
  pure def visible(x: State, id: int, owner: int): { ok: bool, amount: int } = {
    val j = x.jobs.get(id)
    val ok = owner <= j.cursor and (j.done or MODE == "early-visibility")
    { ok: ok, amount: if (ok) j.credits.get(owner) else 0 }
  }
  val inv_exact_jobs = s.count == oracle.count and s.jobs.keys() == oracle.facts.keys()
    and s.jobs.keys().forall(id => {
      val j = s.jobs.get(id)
      val f = oracle.facts.get(id)
      val cursor = oracle.cursors.get(id)
      j.lot == f.lot and j.from == f.from and j.to == f.to and j.reserve == f.reserve
        and j.cursor == cursor and j.done == oracle.sealed.contains(id)
        and j.weightSum == OWNERS.filter(owner => owner <= cursor).fold(0, (n, owner) => n + weight(f.lot, owner))
        and OWNERS.forall(owner => j.credits.get(owner) ==
          (if (owner <= cursor) oracleTarget(f.lot, owner, f.to) - oracleTarget(f.lot, owner, f.from) else 0))
        and j.creditSum == OWNERS.fold(0, (n, owner) => n + j.credits.get(owner))
    })
  val inv_reserve_chain = LOTS.forall(lot => s.approved.get(lot) == oracle.approved.get(lot)
    and s.reserves.get(lot) == residue(lot, oracle.approved.get(lot))
    and s.active.get(lot) == oracle.open.get(lot))
  val inv_conservation = LOTS.forall(lot => {
    val sumCredits = s.jobs.keys().filter(id => s.jobs.get(id).done and s.jobs.get(id).lot == lot)
      .fold(0, (n, id) => n + s.jobs.get(id).creditSum)
    val sealedF = s.approved.get(lot)
    sumCredits + s.reserves.get(lot) == sealedF and sealedF <= s.actual.get(lot)
      and s.actual.get(lot) <= FUNDING_CAP and s.reserves.get(lot) >= 0
      and OWNERS.forall(owner => s.jobs.keys().filter(id => s.jobs.get(id).done and s.jobs.get(id).lot == lot)
        .fold(0, (n, id) => n + s.jobs.get(id).credits.get(owner)) == oracleTarget(lot, owner, sealedF))
  })
  val inv_staging_bounds = s.jobs.keys().forall(id => {
    val j = s.jobs.get(id)
    val budget = j.reserve + j.to - j.from
    j.from >= 0 and j.to > j.from and j.to <= s.actual.get(j.lot)
      and j.reserve >= 0 and j.reserve <= j.from and budget <= j.to
      and j.cursor >= 0 and j.cursor <= PREFIX and j.weightSum <= denominator(j.lot)
      and j.creditSum >= 0 and j.creditSum <= budget
  })
  val inv_visibility = s.jobs.keys().forall(id => OWNERS.forall(owner => {
    val v = visible(s, id, owner)
    v.ok == oracle.sealed.contains(id) and (not(v.ok) or
      v.amount == oracleTarget(oracle.facts.get(id).lot, owner, oracle.facts.get(id).to)
        - oracleTarget(oracle.facts.get(id).lot, owner, oracle.facts.get(id).from))
  }))
  val inv_rejected_stutter = not(refInert) or s == before
  val inv_sealed_immutable = before.jobs.keys().filter(id => before.jobs.get(id).done)
    .forall(id => s.jobs.get(id) == before.jobs.get(id))
  val inv_funding_frame = operation != "funding" or (s.approved == before.approved
    and s.reserves == before.reserves and s.active == before.active and s.jobs == before.jobs and s.count == before.count)
  val inv_actual_frame = if (operation == "funding") LOTS.forall(lot => s.actual.get(lot) >= before.actual.get(lot))
    else s.actual == before.actual
  val safety = inv_exact_jobs and inv_reserve_chain and inv_conservation and inv_staging_bounds
    and inv_visibility and inv_rejected_stutter and inv_sealed_immutable and inv_funding_frame and inv_actual_frame
  action step = {
    nondet lot = LOTS.oneOf()
    nondet amount = Set(0, 1, 2, 3).oneOf()
    nondet auth = Set(true, false).oneOf()
    nondet id = Set(0, 1, 2, 3, 4, 5, 6, 7).oneOf()
    nondet cursor = Set(0, 1, 2, 3, 4).oneOf()
    nondet count = Set(0, 1, 2, 3, 4).oneOf()
    any { Funding(lot, amount, auth), Start(lot), Process(id, cursor, count), Seal(id) }
  }
  run residue_release_and_three_jobsTest = init.then(Funding(1, 1, true)).then(Start(1)).expect(safety)
    .then(Process(1, 0, 2)).expect(safety).then(Process(1, 2, 2)).expect(safety)
    .then(Seal(1)).expect(s.reserves.get(1) == 1 and safety)
    .then(Funding(1, 1, true)).then(Start(1)).then(Process(2, 0, 1)).expect(safety)
    .then(Process(2, 1, 2)).expect(safety).then(Process(2, 3, 1)).expect(safety)
    .then(Seal(2)).expect(s.reserves.get(1) == 2 and safety)
    .then(Funding(1, 1, true)).then(Start(1)).then(Process(3, 0, 2)).expect(safety)
    .then(Process(3, 2, 2)).expect(safety).then(Seal(3)).expect(s.reserves.get(1) == 0
      and s.jobs.get(3).creditSum == 3 and safety)
  run stale_and_cap_and_cursorTest = init.then(Funding(1, 3, true)).then(Start(1)).expect(safety)
    .then(Process(1, 0, 3)).expect(s == before and safety)
    .then(Process(1, 0, 0)).expect(s == before and safety)
    .then(Process(1, 0, 2)).expect(safety)
    .then(Process(1, 0, 1)).expect(s == before and safety)
    .then(Process(1, 2, 2)).expect(safety).then(Seal(1)).expect(safety)
    .then(Process(1, 4, 1)).expect(s == before and safety)
    .then(Seal(1)).expect(s == before and safety)
  run premature_seal_and_visibilityTest = init.then(Funding(1, 3, true)).then(Start(1)).expect(safety)
    .then(Process(1, 0, 1)).expect(not(visible(s, 1, 1).ok) and safety)
    .then(Seal(1)).expect(s == before and safety)
    .then(Process(1, 1, 2)).expect(safety).then(Seal(1)).expect(s == before and safety)
    .then(Process(1, 3, 1)).expect(safety).then(Seal(1))
    .expect(visible(s, 1, 4).ok and visible(s, 1, 4).amount == 0 and safety)
  run later_funding_frozen_endpointTest = init.then(Funding(1, 2, true)).then(Start(1)).expect(safety)
    .then(Process(1, 0, 1)).expect(safety).then(Funding(1, 1, true))
    .expect(s.jobs.get(1).to == 2 and safety)
    .then(Process(1, 1, 2)).then(Process(1, 3, 1)).then(Seal(1))
    .expect(s.approved.get(1) == 2 and s.reserves.get(1) == 2 and s.actual.get(1) == 3 and safety)
    .then(Start(1)).then(Process(2, 0, 2)).expect(safety)
    .then(Process(2, 2, 2)).then(Seal(2)).expect(s.approved.get(1) == 3 and s.reserves.get(1) == 0 and safety)
  run interleaved_lot_isolationTest = init.then(Funding(1, 2, true)).then(Funding(2, 4, true))
    .then(Start(1)).then(Start(2)).expect(safety)
    .then(Process(1, 0, 1)).then(Process(2, 0, 2)).expect(safety)
    .then(Funding(1, 1, true)).then(Process(1, 1, 2)).expect(safety)
    .then(Process(1, 3, 1)).then(Seal(1))
    .expect(s.approved.get(2) == 0 and s.reserves.get(1) == 2 and safety)
    .then(Process(2, 2, 2)).then(Seal(2)).expect(s.reserves.get(2) == 1 and safety)
    .then(Start(1)).then(Process(3, 0, 2)).then(Process(3, 2, 2)).then(Seal(3))
    .expect(s.reserves.get(1) == 0 and s.reserves.get(2) == 1 and safety)
  run no_funding_active_conflict_and_rejectionsTest = init.then(Start(1)).expect(s == before and safety)
    .then(Funding(1, 2, false)).expect(s == before and safety)
    .then(Funding(1, 0, true)).expect(s == before and safety)
    .then(Process(0, 0, 1)).expect(s == before and safety).then(Seal(0)).expect(s == before and safety)
    .then(Funding(2, 4, true)).then(Start(2)).expect(safety)
    .then(Start(2)).expect(s == before and safety)
    .then(Process(1, 0, 2)).then(Process(1, 2, 2)).then(Seal(1)).expect(safety)
    .then(Start(2)).expect(s == before and safety)
    .then(Funding(2, 3, true)).expect(s == before and safety)
}
