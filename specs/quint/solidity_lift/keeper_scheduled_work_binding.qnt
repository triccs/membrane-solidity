// LOCAL, bounded source projection: KeeperScheduledWorkBinding.sol and
// test/helpers/KeeperScheduledWorkExecutionHarness.sol (2026-10-29).
// UNVERIFIED: no typecheck, directed-test, simulation or Apalache result claimed.
// Scope-specific reachability depths (transitions AFTER init, shortest paths):
// STARTED >=4: Admit/BeginStart/NativeStart/CompleteStart;
// OBSERVED >=6: STARTED/ExternalSettle/Reconcile;
// EXECUTED >=7: STARTED/BeginFinalize/NativeFinalize/CompleteFinalize.
// Apalache depth >=7 is needed to include all three first-demand phases; >=3
// cannot reach STARTED. Later-demand STARTED needs >=10 after first OBSERVED;
// later-demand EXECUTED needs >=13 on that OBSERVED-first path. EXECUTED-first
// instead needs >=11 for second STARTED and >=14 for second EXECUTED: a depth
// intended to include two executed demands must therefore be >=14 (before any
// replay/stutter). These are scoped reachability lower bounds,
// not proof of exploration/completeness; longer directed traces below need
// their full transition counts. Check reachability as well as bounded safety.
// Scope/requirements: docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md sections
// "Boundary and assumptions", "Identity and fixed bindings", "Lifecycle and
// actual evidence". This model establishes NO monetary or production closure.
//
// TRUSTED ASSUMPTIONS, not invariants: authenticated, consumed demand producer;
// authenticated shares/basis; pinned factory/child/ledger runtime and bindings;
// native ticket facts faithfully exposed by that family. Configuration/ABI/code
// checks are abstracted, not independently verified here. Fact-hash comparison
// is tuple equality, CONDITIONAL on collision resistance of _FACT_DOMAIN hash.
// Root hashing is DIFFERENT: init chooses ANY fixed two-entry finite map,
// INCLUDING collisions. We prove no unconditional root/action-key injectivity.
// Action-key calculation is omitted; native tests inspect its real implementation.
//
// Internal begin/native/complete steps are deliberately separate: entered=true
// is a reachable intermediate state. Only trusted atomic public orchestration
// prevents a caller from persisting this intermediate state. This library does
// not implement that production wrapper. No liveness/no-stranded-flight claim.
// Abort is an explicit EVM whole-call rollback ASSUMPTION, NOT a proof of EVM
// rollback; real malformed-request/partial-claim/post-check tests supply evidence.
// ExternalSettle/Reopen are intertransaction actions, disabled during flight;
// NestedCallAttempt represents callbacks, rejected before mutation by _enter.
// Two IDs {0,1} (zero is valid), <=2 requests, shares 1..2, basis/receipts 0..2.
// No economic formula, cap/reset/discovery policy, reward, payout, minReward,
// production demand authentication, monetary root, forwarding or cutover model.
module keeper_scheduled_work_binding {
  // phase: 0 NONE, 1 COMMITTED, 2 STARTED, 3 EXECUTED, 4 OBSERVED.
  // kind: 0 absent, 1 START_EXECUTED, 2 FINALIZE_EXECUTED, 3 OBSERVED.
  type Evidence = { kind: int, caller: int, root: int, ticket: int,
    epoch: int, shares: int, basis: int, receipt: int }
  type Demand = { exists: bool, root: int, shares: int, basis: int,
    phase: int, ticket: int, epoch: int, start: Evidence, terminal: Evidence }
  // Native ticket state: 0 absent, 1 PENDING, 2 SETTLED. id = list index+1;
  // externalKey is the same nonzero index token in this finite abstraction.
  type Ticket = { state: int, shares: int, basis: int, receipt: int }
  type Flight = { id: int, operation: int, epoch: int, count: int,
    balance: int, supply: int, receipts: int }
  type State = { ds: List[Demand], ts: List[Ticket], entered: bool,
    hasActive: bool, active: int, epoch: int, count: int, childActive: int,
    balance: int, supply: int, flight: Flight }
  pure val IDS = Set(0, 1)
  pure val NO_E: Evidence = { kind: 0, caller: 0, root: 0, ticket: 0,
    epoch: 0, shares: 0, basis: 0, receipt: 0 }
  pure val NO_D: Demand = { exists: false, root: 0, shares: 0, basis: 0,
    phase: 0, ticket: 0, epoch: 0, start: NO_E, terminal: NO_E }
  pure val NO_T: Ticket = { state: 0, shares: 0, basis: 0, receipt: 0 }
  pure val NO_F: Flight = { id: 0, operation: 0, epoch: 0, count: 0,
    balance: 0, supply: 0, receipts: 0 }
  pure val EMPTY: State = { ds: List(NO_D, NO_D), ts: List(NO_T, NO_T),
    entered: false, hasActive: false, active: 0, epoch: 0, count: 0,
    childActive: 0, balance: 4, supply: 4, flight: NO_F }
  var s: State
  var before: State
  var saved: State
  var roots: List[int]
  var originalRoots: List[int]
  pure def putD(xs: List[Demand], id: int, d: Demand): List[Demand] =
    List(if (id == 0) d else xs[0], if (id == 1) d else xs[1])
  pure def putT(xs: List[Ticket], id: int, t: Ticket): List[Ticket] =
    List(if (id == 1) t else xs[0], if (id == 2) t else xs[1])
  pure def closed(d: Demand): bool = d.phase == 3 or d.phase == 4
  // Total accessor prevents disabled candidates from indexing absent ticket 0.
  pure def ticketAt(x: State, ticket: int): Ticket =
    if (ticket > 0 and ticket <= 2) x.ts[ticket - 1] else NO_T
  pure def leave(x: State): State = { ...x, entered: false, flight: NO_F }
  pure def active(x: State, id: int): bool =
    x.ds[id].exists and x.ds[id].phase == 2 and x.hasActive and x.active == id
  pure def terminalChild(x: State, id: int): bool =
    x.childActive == 0 and x.epoch == x.ds[id].epoch
  pure def ticketMatches(x: State, id: int): bool = {
    val d = x.ds[id]
    d.ticket > 0 and d.ticket <= 2 and
      ticketAt(x, d.ticket).shares == d.shares and ticketAt(x, d.ticket).basis == d.basis
  }
  pure def evidence(x: State, id: int, k: int): Evidence = {
    val d = x.ds[id]
    { kind: k, caller: if (k == 3) 0 else 1, root: d.root,
      ticket: d.ticket, epoch: d.epoch, shares: d.shares, basis: d.basis,
      receipt: ticketAt(x, d.ticket).receipt }
  }
  pure def observe(x: State, id: int): State = {
    val d = x.ds[id]
    leave({ ...x, ds: putD(x.ds, id,
      { ...d, phase: 4, terminal: evidence(x, id, 3) }), hasActive: false })
  }
  // Every non-begin transition preserves rollback snapshot; identity map fixed.
  action SetState(afterState: State): bool = all {
    s' = afterState, before' = s, saved' = saved,
    roots' = roots, originalRoots' = originalRoots
  }
  action BeginState(afterState: State): bool = all {
    s' = afterState, before' = s, saved' = s,
    roots' = roots, originalRoots' = originalRoots
  }
  action init: bool = {
    nondet r0 = Set(0, 1).oneOf()
    nondet r1 = Set(0, 1).oneOf()
    all { s' = EMPTY, before' = EMPTY, saved' = EMPTY,
      roots' = List(r0, r1), originalRoots' = List(r0, r1) }
  }
  action Admit(id: int, shares: int, basis: int): bool = all {
    not(s.entered), not(s.ds[id].exists), shares > 0,
    SetState({ ...s, ds: putD(s.ds, id, { ...NO_D, exists: true,
      root: roots[id], shares: shares, basis: basis, phase: 1 }) })
  }
  action ExactRetry(id: int): bool = all {
    not(s.entered), s.ds[id].exists, SetState(s)
  }
  // Shares/basis conflict under the explicitly stated fact-hash assumption.
  action Conflict(id: int, shares: int, basis: int): bool = all {
    not(s.entered), s.ds[id].exists,
    shares != s.ds[id].shares or basis != s.ds[id].basis, SetState(s)
  }
  action BeginStart(id: int): bool = all {
    not(s.entered), s.ds[id].exists, s.ds[id].phase == 1,
    not(s.hasActive), s.childActive == 0,
    BeginState({ ...s, entered: true, flight: { ...NO_F, id: id,
      operation: 1, epoch: s.epoch, count: s.count,
      balance: s.balance, supply: s.supply } })
  }
  // Honest native request; full pins/beneficiary/capability fields abstracted.
  action NativeStart: bool = {
    val d = s.ds[s.flight.id]
    all { s.entered, s.flight.operation == 1, s.count == s.flight.count,
      s.childActive == 0, s.count < 2, s.balance >= d.shares,
      s.supply >= d.shares,
      SetState({ ...s, count: s.count + 1, epoch: s.epoch + 1,
        childActive: s.count + 1, balance: s.balance - d.shares,
        supply: s.supply - d.shares,
        ts: putT(s.ts, s.count + 1, { state: 1, shares: d.shares,
          basis: d.basis, receipt: 0 }) }) }
  }
  action CompleteStart(id: int): bool = {
    val f = s.flight
    val d = s.ds[id]
    val ticket = s.childActive
    val bound = { ...d, phase: 2, ticket: ticket, epoch: s.epoch }
    val intermediate = { ...s, ds: putD(s.ds, id, bound) }
    all { s.entered, f.id == id, f.operation == 1,
      ticket == f.count + 1, s.count == ticket, ticket > 0, ticket <= 2,
      s.epoch == f.epoch + 1, f.balance >= d.shares, f.supply >= d.shares,
      s.balance == f.balance - d.shares, s.supply == f.supply - d.shares,
      ticketMatches(intermediate, id), ticketAt(s, ticket).state == 1,
      ticketAt(s, ticket).receipt == 0,
      SetState(leave({ ...intermediate, hasActive: true, active: id,
        ds: putD(s.ds, id, { ...bound, start: evidence(intermediate, id, 1) }) })) }
  }
  action BeginFinalize(id: int): bool = all {
    not(s.entered), active(s, id), ticketMatches(s, id),
    ticketAt(s, s.ds[id].ticket).state == 1,
    ticketAt(s, s.ds[id].ticket).receipt == 0,
    s.childActive == s.ds[id].ticket, s.epoch == s.ds[id].epoch,
    BeginState({ ...s, entered: true, flight: { ...NO_F, id: id,
      operation: 2, epoch: s.epoch, count: s.count, receipts: 0 } })
  }
  action NativeFinalize(receipt: int): bool = {
    val ticket = s.ds[s.flight.id].ticket
    val t = ticketAt(s, ticket)
    all { s.entered, s.flight.operation == 2,
      s.childActive == ticket, ticketAt(s, ticket).state == 1,
      SetState({ ...s, childActive: 0,
        ts: putT(s.ts, ticket, { ...t, state: 2, receipt: receipt }) }) }
  }
  action CompleteFinalize(id: int): bool = {
    val d = s.ds[id]
    all { s.entered, s.flight.id == id, s.flight.operation == 2,
      active(s, id), ticketMatches(s, id), terminalChild(s, id),
      ticketAt(s, d.ticket).state == 2, s.count == s.flight.count,
      ticketAt(s, d.ticket).receipt >= s.flight.receipts,
      // Returned-ticket/delta checks abstracted as honest native return values.
      SetState(leave({ ...s, hasActive: false, ds: putD(s.ds, id,
        { ...d, phase: 3, terminal: evidence(s, id, 2) }) })) }
  }
  action ExternalSettle(receipt: int): bool = {
    val ticket = s.childActive
    val t = ticketAt(s, ticket)
    all { not(s.entered), ticket > 0, ticket <= 2,
      ticketAt(s, ticket).state == 1,
      SetState({ ...s, childActive: 0,
        ts: putT(s.ts, ticket, { ...t, state: 2, receipt: receipt }) }) }
  }
  // beginFinalize's already-settled branch and explicit reconcile share this.
  action Reconcile(id: int): bool = all {
    not(s.entered), active(s, id), ticketMatches(s, id),
    ticketAt(s, s.ds[id].ticket).state == 2, terminalChild(s, id),
    SetState(observe(s, id))
  }
  action Replay(id: int): bool = all {
    not(s.entered), closed(s.ds[id]), SetState(s)
  }
  action UnboundRequest: bool = all {
    not(s.entered), s.childActive == 0, s.count < 2,
    s.balance >= 1, s.supply >= 1,
    // Real child.requestExit burns the controller's fixed one share here too.
    SetState({ ...s, count: s.count + 1, epoch: s.epoch + 1,
      childActive: s.count + 1, balance: s.balance - 1, supply: s.supply - 1,
      ts: putT(s.ts, s.count + 1, { state: 1, shares: 1, basis: 0, receipt: 0 }) })
  }
  action NestedCallAttempt: bool = all { s.entered, SetState(s) }
  // Abstract require-rejection probes. Do not claim ABI/pin proof from stutter.
  action RejectStart(id: int): bool = all { not(s.entered),
    not(s.ds[id].exists) or s.ds[id].phase != 1 or s.hasActive or s.childActive != 0,
    SetState(s) }
  action RejectReconcile(id: int): bool = all { not(s.entered),
    s.ds[id].phase == 2,
    ticketAt(s, s.ds[id].ticket).state != 2 or not(terminalChild(s, id)), SetState(s) }
  action RejectPins: bool = all { not(s.entered), SetState(s) }
  action Abort: bool = all { s.entered, SetState(saved) }
  // Instrumented outer-post-check fault is projected as discard-before-commit.
  // This omits EVM internals and does NOT prove rollback after _leave.
  action OuterPostCheckAbort: bool = Abort

  action step: bool = {
    nondet id = IDS.oneOf()
    nondet shares = Set(1, 2).oneOf()
    nondet basis = Set(0, 1, 2).oneOf()
    nondet receipt = Set(0, 1, 2).oneOf()
    any { Admit(id, shares, basis), ExactRetry(id), Conflict(id, shares, basis),
      BeginStart(id), NativeStart, CompleteStart(id), BeginFinalize(id),
      NativeFinalize(receipt), CompleteFinalize(id), ExternalSettle(receipt),
      Reconcile(id), Replay(id), UnboundRequest, NestedCallAttempt,
      RejectStart(id), RejectReconcile(id), RejectPins, Abort }
  }
  // Identity/facts: "Identity and fixed bindings" (root injectivity excluded).
  val inv_root_stability = roots == originalRoots and IDS.forall(id =>
    not(s.ds[id].exists) or s.ds[id].root == roots[id])
  val inv_committed_facts_immutable = IDS.forall(id =>
    not(before.ds[id].exists) or (s.ds[id].exists and
      s.ds[id].root == before.ds[id].root and s.ds[id].shares == before.ds[id].shares
      and s.ds[id].basis == before.ds[id].basis))
  // Lifecycle: "Lifecycle and actual evidence". Abort never undoes committed
  // library evidence in this projection: only uncommitted native steps rollback.
  val inv_phase_no_reopen = IDS.forall(id => s.ds[id].phase >= before.ds[id].phase)
  val inv_one_active = IDS.forall(id => (s.ds[id].phase == 2) ==
    (s.hasActive and s.active == id))
  val inv_existence = IDS.forall(id => s.ds[id].exists == (s.ds[id].phase != 0))
  val inv_bound_ticket_epoch_amount_basis = IDS.forall(id => {
    val d = s.ds[id]
    d.phase < 2 or (ticketMatches(s, id) and d.epoch == d.ticket and
      d.start.kind == 1 and d.start.ticket == d.ticket and d.start.epoch == d.epoch
      and d.start.root == d.root and d.start.shares == d.shares
      and d.start.basis == d.basis and d.start.receipt == 0)
  })
  val inv_terminal_evidence = IDS.forall(id => {
    val d = s.ds[id]
    not(closed(d)) or (d.terminal.ticket == d.ticket and d.terminal.epoch == d.epoch
      and d.terminal.root == d.root and d.terminal.shares == d.shares
      and d.terminal.basis == d.basis and ticketAt(s, d.ticket).state == 2
      and d.terminal.receipt == ticketAt(s, d.ticket).receipt
      and ((d.phase == 3 and d.terminal.kind == 2 and d.terminal.caller == 1)
        or (d.phase == 4 and d.terminal.kind == 3 and d.terminal.caller == 0)))
  })
  val inv_older_receipt_preserved = IDS.forall(id =>
    not(closed(before.ds[id])) or s.ds[id] == before.ds[id])
  // Both recorded tickets count, including unbound requests and settled tickets:
  // their retired shares are never restored in this scoped model. Abort restores
  // tickets/balance/supply together under the explicit whole-call rollback assumption.
  val inv_recorded_share_conservation = s.balance >= 0 and s.supply >= 0 and
    s.balance + s.ts[0].shares + s.ts[1].shares == 4 and
    s.supply + s.ts[0].shares + s.ts[1].shares == 4
  val inv_flight = (s.entered and Set(1, 2).contains(s.flight.operation)) or
    (not(s.entered) and s.flight == NO_F)
  val safety = inv_root_stability and inv_committed_facts_immutable and
    inv_phase_no_reopen and inv_one_active and inv_existence and
    inv_bound_ticket_epoch_amount_basis and inv_terminal_evidence and
    inv_older_receipt_preserved and inv_recorded_share_conservation and inv_flight

  // Directed projections aligned with the 17 deterministic +1 fuzz native
  // tests. Tests 1/17 validate real pins: their probes here are assumptions,
  // not substitutes. No run asserts distinct roots because collisions allowed.
  run constructorPinsAndRootTest = init.then(RejectPins).expect(s == EMPTY and safety)
  run admissionRetryConflictTest = init.then(Admit(0, 1, 1)).then(ExactRetry(0))
    .then(Conflict(0, 2, 1)).then(Conflict(0, 1, 2)).expect(s.ds[0].basis == 1 and safety)
  run opaqueZeroIdZeroBasisTest = init.then(Admit(0, 1, 0)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).expect(s.ds[0].basis == 0 and safety)
  run startBindingTest = init.then(Admit(1, 2, 1)).then(BeginStart(1))
    .then(NativeStart).then(CompleteStart(1)).expect(s.ds[1].ticket == 1 and safety)
  run duplicateUnknownCompetingTest = init.then(RejectStart(1)).then(Admit(0, 1, 1))
    .then(Admit(1, 1, 1)).then(BeginStart(0)).then(NativeStart).then(CompleteStart(0))
    .then(RejectStart(0)).then(RejectStart(1)).expect(s.count == 1 and safety)
  run unboundNativeRequestTest = init.then(Admit(0, 1, 1)).then(UnboundRequest)
    .then(RejectStart(0)).expect(s.ds[0].phase == 1 and s.balance == 3 and
      s.supply == 3 and s.ts[0].shares == 1 and safety)
  run prematureRetryThenExecutedTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(BeginFinalize(0)).then(Abort)
    .then(BeginFinalize(0)).then(NativeFinalize(2)).then(CompleteFinalize(0))
    .expect(s.ds[0].terminal.kind == 2 and safety)
  run objectivelyFinalZeroReceiptTest = init.then(Admit(0, 1, 2)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(BeginFinalize(0))
    .then(NativeFinalize(0)).then(CompleteFinalize(0))
    .expect(s.ds[0].terminal.receipt == 0 and s.ds[0].phase == 3 and safety)
  run directFinalizeObservationTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(ExternalSettle(2)).then(Reconcile(0))
    .then(Replay(0)).then(RejectStart(0)).expect(s.ds[0].terminal.caller == 0 and safety)
  run pendingObservationAndReopenTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(RejectReconcile(0))
    .then(ExternalSettle(1)).then(UnboundRequest).then(RejectReconcile(0))
    .expect(s.ds[0].ticket == 1 and s.ds[0].phase == 2 and safety)
  run laterDemandPreservesReceiptTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(ExternalSettle(2)).then(Reconcile(0))
    .then(Admit(1, 1, 0)).then(BeginStart(1)).then(NativeStart).then(CompleteStart(1))
    .then(Replay(0)).expect(s.ds[0].terminal.receipt == 2 and s.ds[1].ticket == 2 and safety)
  run malformedRequestRollbackAssumptionTest = init.then(Admit(0, 1, 1))
    .then(BeginStart(0)).then(NativeStart).then(Abort)
    .expect(s.count == 0 and s.balance == 4 and not(s.entered) and safety)
  run partialClaimRollbackAssumptionTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(BeginFinalize(0))
    .then(NativeFinalize(1)).then(Abort)
    .expect(s.ts[0].state == 1 and s.ts[0].receipt == 0 and safety)
  run instrumentedOuterPostCheckRollbackProjectionTest = init.then(Admit(0, 1, 1))
    .then(BeginStart(0)).then(NativeStart).then(OuterPostCheckAbort)
    .expect(s.count == 0 and s.ds[0].phase == 1 and safety)
  run finalizeTokenCallbackTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NativeStart).then(CompleteStart(0)).then(BeginFinalize(0))
    .then(NestedCallAttempt).then(NativeFinalize(1)).then(CompleteFinalize(0)).expect(safety)
  run startVenueBurnCallbackTest = init.then(Admit(0, 1, 1)).then(BeginStart(0))
    .then(NestedCallAttempt).then(NativeStart).then(CompleteStart(0)).expect(safety)
  run foreignBindingsProbeIsAssumedRejectedTest = init.then(RejectPins).expect(s == EMPTY and safety)
  run lifecyclePropertyFiniteInstanceTest = init.then(Admit(1, 2, 0)).then(BeginStart(1))
    .then(NativeStart).then(CompleteStart(1)).then(ExactRetry(1)).then(BeginFinalize(1))
    .then(NativeFinalize(2)).then(CompleteFinalize(1)).then(Replay(1))
    .expect(s.ds[1].terminal.basis == 0 and s.ds[1].terminal.receipt == 2 and safety)
}
