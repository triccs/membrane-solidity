// PORT-ONLY T39 candidate composition: CuratorBondEscrow._contributeBridgeClaimRepayment
// + BridgeRecoveryLedger.recordBridgeRecoveryFunding, not a deployed cutover.
// Source: docs/CS3-BRIDGE-RECOVERY-LEDGER.md §§Purpose, Deliberately absent policy.
// Reuses the T38 ledger's pure FIFO, queue, and funding functions. The initial
// two lots abstract successful BO1 debits and a closed historical share epoch;
// owner checkpoint math, debit transfer, live share pricing, token behavior,
// uint256 overflow, hash collisions, live withdrawals, payout, R46, and
// fragmentation policy are outside this component. Observed token deltas are
// inputs, checked exactly.
// Every rejected external call is an EVM-atomic stutter, including token effects.
module bridge_claim_custody {
  import bridge_recovery_funding as BRL from "./bridge_recovery_funding"

  type Escrow = {
    ledger: BRL::Ledger,
    deficit: int, custody: int,
    bonded: int, active: int, shares: int, physical: int
  }
  type State = { escrows: int -> Escrow, wallets: int -> int, processed: Set[int] }
  pure val ESCROWS = Set(1, 2)
  pure val CALLERS = Set(1, 2)
  pure val IDS = Set(0, 1, 2)
  pure val AMOUNTS = Set(0, 1, 2, 3, 4, 5)
  pure def repaymentKey(escrow: int, caller: int, id: int): int = escrow * 100 + caller * 10 + id

  // Both historical lots were already created by successful full-depletion
  // debit calls. BRL owns the actual funding and queue-update semantics.
  pure def seededLedger: BRL::Ledger = {
    val a = BRL::appendLot({
      ...BRL::EMPTY, count: 1, owns: false,
      debited: BRL::EMPTY.debited.put(1, 2),
      sourceLot: BRL::EMPTY.sourceLot.put(1, 1),
      debitFacts: BRL::EMPTY.debitFacts.put(1, { amount: 2, closes: false }),
      due: 2
    }, 1)
    BRL::appendLot({
      ...a, count: 2, debited: a.debited.put(2, 2),
      sourceLot: a.sourceLot.put(2, 2),
      debitFacts: a.debitFacts.put(2, { amount: 2, closes: true }),
      due: 4
    }, 2)
  }
  pure val EMPTY_ESCROW: Escrow = {
    ledger: seededLedger, deficit: 4, custody: 0,
    bonded: 1, active: 0, shares: 0, physical: 1
  }
  pure val EMPTY: State = {
    escrows: ESCROWS.mapBy(_ => EMPTY_ESCROW),
    wallets: CALLERS.mapBy(_ => 20), processed: Set()
  }

  var s: State
  var before: State
  var outcome: str
  var operation: str
  var attemptedKey: int
  var attemptedAmount: int
  var funded: int
  var refunded: int

  action finish(nextState: State, result: str, op: str, key: int,
                amount: int, paid: int, returned: int): bool = all {
    s' = nextState, before' = s, outcome' = result, operation' = op,
    attemptedKey' = key, attemptedAmount' = amount,
    funded' = paid, refunded' = returned
  }
  action init: bool = all {
    s' = EMPTY, before' = EMPTY, outcome' = "init", operation' = "init",
    attemptedKey' = 0, attemptedAmount' = 0, funded' = 0, refunded' = 0
  }
  // Legacy/direct ledger funding can leave the counters incoherent. This is
  // an adversarial prestate for the guard test, not a reachable model step.
  action initIncoherent: bool = {
    val bad = { ...EMPTY_ESCROW, deficit: 3 }
    val state = { ...EMPTY, escrows: EMPTY.escrows.put(1, bad) }
    all {
      s' = state, before' = state, outcome' = "init", operation' = "init",
      attemptedKey' = 0, attemptedAmount' = 0, funded' = 0, refunded' = 0
    }
  }

  // Existing BRIDGE_REFILL gifts active-curator shares and active backing.
  // `minted` abstracts the existing share-price calculation after it succeeds.
  action Refill(escrow: int, caller: int, amount: int, minted: int,
                routeDataEmpty: bool, activeCurator: bool): bool = {
    val e = s.escrows.get(escrow)
    val valid = ESCROWS.contains(escrow) and CALLERS.contains(caller)
      and routeDataEmpty and activeCurator and amount > 0 and minted > 0
      and s.wallets.get(caller) >= amount and e.physical >= e.bonded + e.active + e.custody
    val nextEscrow = {
      ...e, ledger: { ...e.ledger, owns: true },
      active: e.active + amount, shares: e.shares + minted,
      physical: e.physical + amount
    }
    all {
      if (valid) finish({
        ...s, escrows: s.escrows.put(escrow, nextEscrow),
        wallets: s.wallets.put(caller, s.wallets.get(caller) - amount)
      }, "applied", "refill", 0, amount, 0, 0)
      else finish(s, "invalid", "refill", 0, amount, 0, 0)
    }
  }

  // Observations are the four ERC20 balance deltas at pull/refund and the two
  // final balances. All are checked against requested gross and capped funded.
  // A bad later FIFO allocation discards the pull, the first lot update, and
  // the caller-scoped permanent identity together.
  action Claim(escrow: int, caller: int, id: int, amount: int,
               page: List[BRL::Allocation], maxLots: int,
               pullDebit: int, pullReceipt: int,
               refundDebit: int, refundReceipt: int,
               finalPhysical: int, finalWallet: int): bool = {
    val e = s.escrows.get(escrow)
    val key = repaymentKey(escrow, caller, id)
    val pay = if (amount < e.deficit) amount else e.deficit
    val excess = amount - pay
    val proposal = BRL::applyPage(e.ledger, page)
    val coherent = e.deficit == e.ledger.due and e.custody == e.ledger.backing
    val pageValid = if (pay == 0) page.length() == 0 and maxLots == 0
      else maxLots > 0 and maxLots <= 32 and page.length() > 0
        and page.length() <= maxLots and proposal.ok and proposal.amount == pay
    val exact = pullDebit == amount and pullReceipt == amount
      and refundDebit == excess and refundReceipt == excess
      and finalPhysical == e.physical + pay
      and finalWallet == s.wallets.get(caller) - pay
    val valid = ESCROWS.contains(escrow) and CALLERS.contains(caller)
      and id != 0 and amount > 0 and s.wallets.get(caller) >= amount
      and not(s.processed.contains(key)) and coherent
      and (pay == 0 or not(e.ledger.repayments.keys().contains(key)))
      and e.physical >= e.bonded + e.active + e.custody
      and pageValid and exact
    val facts: BRL::Repayment = { domain: 1, source: 0, amount: 0, page: page }
    val ledgerNext = if (pay == 0) e.ledger
      else BRL::recordFunding(proposal.ledger, key, facts, pay)
    val nextEscrow = {
      ...e, ledger: ledgerNext, deficit: e.deficit - pay,
      custody: e.custody + pay, physical: e.physical + pay
    }
    val postCoherent = nextEscrow.deficit == ledgerNext.due
      and nextEscrow.custody == ledgerNext.backing
      and nextEscrow.physical >= nextEscrow.bonded + nextEscrow.active + nextEscrow.custody
    all {
      if (valid and postCoherent) finish({
        ...s, escrows: s.escrows.put(escrow, nextEscrow),
        wallets: s.wallets.put(caller, s.wallets.get(caller) - pay),
        processed: s.processed.union(Set(key))
      }, "applied", "claim", key, amount, pay, excess)
      else finish(s, "invalid", "claim", key, amount, 0, 0)
    }
  }

  val inv_coherence = ESCROWS.forall(id => {
    val e = s.escrows.get(id)
    e.deficit == e.ledger.due and e.custody == e.ledger.backing
      and e.physical >= e.bonded + e.active + e.custody
      and e.ledger.backing == BRL::total(e.ledger.funded)
      and e.ledger.due + e.ledger.backing == BRL::total(e.ledger.debited)
  })
  val inv_atomic = outcome != "invalid" or s == before
  val inv_permanent_ids = before.processed.subseteq(s.processed)
  val inv_claim_separation = operation != "claim" or outcome != "applied" or {
    val id = attemptedKey / 100
    val e = s.escrows.get(id)
    val old = before.escrows.get(id)
    val caller = (attemptedKey / 10) % 10
    e.active == old.active and e.shares == old.shares and e.bonded == old.bonded
      and e.deficit == old.deficit - funded and e.custody == old.custody + funded
      and e.ledger.due == old.ledger.due - funded
      and e.ledger.backing == old.ledger.backing + funded
      and e.physical == old.physical + funded
      and s.wallets.get(caller) == before.wallets.get(caller) - funded
      and funded == (if (attemptedAmount < old.deficit) attemptedAmount else old.deficit)
      and refunded == attemptedAmount - funded
      and s.processed.contains(attemptedKey)
      and (funded != 0 or e.ledger == old.ledger)
  }
  val inv_refill_separation = operation != "refill" or outcome != "applied"
    or ESCROWS.forall(id => {
      val e = s.escrows.get(id)
      val old = before.escrows.get(id)
      e.deficit == old.deficit and e.custody == old.custody
        and e.ledger.due == old.ledger.due and e.ledger.backing == old.ledger.backing
    })
  val safety = inv_coherence and inv_atomic and inv_permanent_ids
    and inv_claim_separation and inv_refill_separation

  // Small deterministic pages keep random execution bounded. The existing T38
  // module separately exercises arbitrary three-lot queue/page interleavings.
  action step = {
    nondet escrow = ESCROWS.oneOf()
    nondet caller = CALLERS.oneOf()
    nondet id = IDS.oneOf()
    nondet amount = AMOUNTS.oneOf()
    nondet cap = Set(0, 1, 2, 32, 33).oneOf()
    nondet a = Set(0, 1, 2).oneOf()
    nondet b = Set(0, 1, 2).oneOf()
    nondet x = AMOUNTS.oneOf()
    nondet y = AMOUNTS.oneOf()
    nondet len = Set(0, 1, 2).oneOf()
    val randomPage = List({ lot: a, amount: x }, { lot: b, amount: y }).slice(0, len)
    val e = s.escrows.get(escrow)
    val fullPage = BRL::openIds(e.ledger).foldl(List(), (acc, lot) =>
      acc.append({ lot: lot, amount: BRL::remaining(e.ledger, lot) }))
    nondet complete = Set(true, false).oneOf()
    val page = if (complete) fullPage else randomPage
    val pay = if (amount < e.deficit) amount else e.deficit
    val excess = amount - pay
    nondet exact = Set(true, false).oneOf()
    any {
      Refill(escrow, caller, amount, amount, true, true),
      Claim(escrow, caller, id, amount, page, cap,
        amount, if (exact) amount else amount - 1,
        excess, excess, e.physical + pay, s.wallets.get(caller) - pay)
    }
  }

  run full_refund_consumes_caller_scoped_idTest = init
    .then(Claim(1, 1, 1, 4, List({ lot: 1, amount: 2 }, { lot: 2, amount: 2 }), 2,
      4, 4, 0, 0, 5, 16))
    .expect(outcome == "applied" and s.escrows.get(1).deficit == 0 and safety)
    .then(Claim(1, 2, 1, 2, List(), 0, 2, 2, 2, 2, 5, 20))
    .expect(outcome == "applied" and funded == 0 and refunded == 2 and safety)
    .then(Claim(1, 2, 1, 1, List(), 0, 1, 1, 1, 1, 5, 20))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(2, 2, 1, 1, List({ lot: 1, amount: 1 }), 1,
      1, 1, 0, 0, 2, 19))
    .expect(outcome == "applied" and s.escrows.get(1).custody == 4
      and s.escrows.get(2).custody == 1 and safety)

  run successor_refill_does_not_capture_historyTest = init
    .then(Refill(1, 1, 3, 3, true, true))
    .expect(s.escrows.get(1).active == 3 and s.escrows.get(1).deficit == 4 and safety)
    .then(Claim(1, 2, 2, 5, List({ lot: 1, amount: 2 }, { lot: 2, amount: 2 }), 2,
      5, 5, 1, 1, 8, 16))
    .expect(outcome == "applied" and funded == 4 and refunded == 1
      and s.escrows.get(1).active == 3 and s.escrows.get(1).shares == 3
      and s.escrows.get(1).custody == 4 and safety)

  run later_bad_page_and_inexact_boundaries_rollbackTest = init
    .then(Claim(1, 1, 1, 4, List({ lot: 1, amount: 2 }, { lot: 2, amount: 3 }), 2,
      4, 4, 0, 0, 5, 16))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(1, 1, 1, 2, List({ lot: 1, amount: 2 }), 1,
      2, 1, 0, 0, 3, 18))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(1, 1, 1, 5, List({ lot: 1, amount: 2 }, { lot: 2, amount: 2 }), 2,
      5, 5, 1, 0, 5, 16))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(1, 1, 1, 2, List({ lot: 1, amount: 2 }), 1,
      2, 2, 0, 0, 3, 18))
    .expect(outcome == "applied" and s.escrows.get(1).ledger.head == 2 and safety)

  run page_and_coherence_guardsTest = init
    .then(Claim(1, 1, 1, 2, List({ lot: 2, amount: 2 }), 1,
      2, 2, 0, 0, 3, 18))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(1, 1, 1, 2, List({ lot: 1, amount: 2 }), 0,
      2, 2, 0, 0, 3, 18))
    .expect(outcome == "invalid" and s == before and safety)
    .then(Claim(1, 1, 1, 2, List({ lot: 1, amount: 2 }), 1,
      2, 2, 0, 0, 4, 18))
    .expect(outcome == "invalid" and s == before and safety)

  run mismatched_legacy_counters_fail_atomicallyTest = initIncoherent
    .then(Claim(1, 1, 1, 2, List({ lot: 1, amount: 2 }), 1,
      2, 2, 0, 0, 3, 18))
    .expect(outcome == "invalid" and s == before and not(s.processed.contains(111)))
}
