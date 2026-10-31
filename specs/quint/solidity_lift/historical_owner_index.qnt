// R46 bounded index model, fresh initialization only. No Solidity equivalence claim.
// Mirrors BridgeRecoveryLedger ownership append and debit prefix writes only.
// Checkpoint lookup is an abstract immutable full share snapshot, NOT binary search.
module historical_owner_index {
  pure val MODE = "base"
  pure val OWNERS = Set(1, 2, 3)
  pure val Z = OWNERS.mapBy(_ => 0)
  type Change = { owner: int, shares: int, total: int }
  type Debit = { amount: int, close: bool }
  type Lot = { prefix: int, weights: int -> int, denominator: int, epoch: int, checkpoint: int }
  type State = { epoch: int, checkpoint: int, current: int -> int, total: int,
    index: List[int], changes: int -> Change, debits: int -> Debit,
    lots: List[Lot], funding: int }
  pure val EMPTY: State = { epoch: 0, checkpoint: 0, current: Z, total: 0,
    index: List(), changes: Map(), debits: Map(), lots: List(), funding: 0 }
  var s: State
  var before: State
  // Independent event oracle contains every accepted positive share event,
  // including repeated owners; its derived set is never sourced from index.
  var positiveEvents: List[int]
  var frozenCounts: List[int]
  var op: str
  var inert: bool
  pure def sum(m: int -> int): int = OWNERS.fold(0, (n, o) => n + m.get(o))
  pure def acceptedChange(x: State, auth: bool, id: int, o: int, n: int, t: int): bool =
    auth and id > 0 and OWNERS.contains(o) and not(x.changes.keys().contains(id))
      and n >= 0 and n <= 3 and t >= 0 and t <= 9
      and n != x.current.get(o) and t == x.total + n - x.current.get(o)
      and (t != 0 or x.epoch < 2)
  action finish(nextState: State, ev: List[int], counts: List[int], operation: str, unchanged: bool): bool = all {
    s' = nextState, before' = s, positiveEvents' = ev, frozenCounts' = counts,
    op' = operation, inert' = unchanged
  }
  action init = all { s' = EMPTY, before' = EMPTY, positiveEvents' = List(),
    frozenCounts' = List(), op' = "init", inert' = true }
  action ChangeShares(auth: bool, id: int, owner: int, n: int, t: int): bool = {
    val allowed = acceptedChange(s, auth, id, owner, n, t)
    if (not(allowed)) {
      val bad = if (MODE == "rejected-write") { ...s, index: s.index.append(owner) } else s
      finish(bad, positiveEvents, frozenCounts, "change", true)
    } else {
      val closing = t == 0
      val shouldAppend = n > 0 and not(s.index.foldl(Set(), (xs, x) => xs.union(Set(x))).contains(owner))
      val ix = if (MODE == "missing-append") s.index
        else if (n > 0 and (shouldAppend or MODE == "duplicate-append")) s.index.append(owner)
        else s.index
      // Detector control: permuting existing entries preserves set and uniqueness.
      val orderedIx = if (MODE == "reorder-existing" and s.index.length() >= 2)
        ix.replaceAt(0, ix.nth(1)).replaceAt(1, ix.nth(0)) else ix
      val closedIx = if (closing and MODE == "epoch-clear") List() else orderedIx
      val nextState = { ...s, epoch: if (closing) s.epoch + 1 else s.epoch,
        checkpoint: s.checkpoint + 1, current: if (closing) Z else s.current.put(owner, n),
        total: t, index: closedIx, changes: s.changes.put(id, {owner: owner, shares: n, total: t}) }
      val nextLots = if (MODE == "live-prefix") nextState.lots.foldl(List(), (ls, l) => ls.append({ ...l, prefix: closedIx.length() })) else nextState.lots
      finish({ ...nextState, lots: nextLots }, if (n > 0) positiveEvents.append(owner) else positiveEvents,
        frozenCounts, "change", false)
    }
  }
  action DebitLoss(auth: bool, id: int, amount: int, close: bool): bool = {
    val allowed = auth and id > 0 and not(s.debits.keys().contains(id))
      and amount >= 0 and amount <= 2 and (amount > 0 or not(close))
      and (amount == 0 or (s.total > 0 and s.lots.length() < 3))
      and (not(close) or s.epoch < 2)
    if (not(allowed)) finish(s, positiveEvents, frozenCounts, "debit", true)
    else {
      val lot = { prefix: s.index.length(), weights: s.current, denominator: s.total,
        epoch: s.epoch, checkpoint: s.checkpoint }
      val nextState = { ...s, epoch: if (close) s.epoch + 1 else s.epoch,
        current: if (close) Z else s.current, total: if (close) 0 else s.total,
        index: if (close and MODE == "epoch-clear") List() else s.index,
        debits: s.debits.put(id, { amount: amount, close: close }),
        lots: if (amount > 0) s.lots.append(lot) else s.lots }
      finish(nextState, positiveEvents,
        if (amount > 0) frozenCounts.append(positiveEvents.foldl(Set(), (xs, x) => xs.union(Set(x))).size()) else frozenCounts,
        "debit", amount == 0)
    }
  }
  // Funding is intentionally a tiny unrelated counter, not recovery economics.
  action Funding = finish({ ...s, funding: (s.funding + 1) % 4 }, positiveEvents, frozenCounts, "funding", true)
  val inv_index_exact = s.index.foldl(Set(), (xs, x) => xs.union(Set(x))) == positiveEvents.foldl(Set(), (xs, x) => xs.union(Set(x)))
    and s.index.length() == s.index.foldl(Set(), (xs, x) => xs.union(Set(x))).size()
  val inv_current_sum = sum(s.current) == s.total
  val inv_prefixes = s.lots.length() == frozenCounts.length() and s.lots.indices().forall(i => {
    val l = s.lots.nth(i)
    val prefix = s.index.slice(0, l.prefix).foldl(Set(), (xs, x) => xs.union(Set(x)))
    l.prefix == frozenCounts.nth(i) and l.prefix <= s.index.length()
      and OWNERS.forall(o => l.weights.get(o) == 0 or prefix.contains(o))
      and prefix.fold(0, (n, o) => n + l.weights.get(o)) == l.denominator
      and l.denominator > 0
  })
  val inv_old_lots_frozen = before.lots.indices().forall(i => s.lots.nth(i) == before.lots.nth(i))
  val inv_inert_index = not(inert) or (s.index == before.index and
    before.lots.indices().forall(i => s.lots.nth(i).prefix == before.lots.nth(i).prefix))
  // Independent transition property: old global entries retain their positions,
  // including before any loss lot exists. Set equality alone cannot establish it.
  val inv_index_append_only = s.index.length() >= before.index.length()
    and s.index.slice(0, before.index.length()) == before.index
  val safety_without_order = inv_index_exact and inv_current_sum and inv_prefixes and inv_old_lots_frozen and inv_inert_index
  val safety = safety_without_order and inv_index_append_only
  action step = {
    nondet owner = OWNERS.oneOf()
    nondet id = Set(0, 1, 2, 3, 4, 5, 6).oneOf()
    nondet n = Set(0, 1, 2, 3).oneOf()
    nondet auth = Set(true, false).oneOf()
    nondet close = Set(true, false).oneOf()
    nondet amount = Set(0, 1, 2).oneOf()
    nondet validDelta = Set(true, false).oneOf()
    val t = if (validDelta) s.total + n - s.current.get(owner) else s.total
    any { ChangeShares(auth, id, owner, n, t), DebitLoss(auth, id, amount, close), Funding }
  }
  run first_positive_and_repeatTest = init.then(ChangeShares(true, 1, 1, 1, 1)).expect(safety)
    .then(ChangeShares(true, 2, 1, 3, 3)).expect(s.index == List(1) and safety)
    .then(ChangeShares(true, 3, 1, 0, 0)).expect(s.epoch == 1 and s.index == List(1) and safety)
    .then(ChangeShares(true, 4, 1, 2, 2)).expect(s.index == List(1) and safety)
  run frozen_prefix_later_ownerTest = init.then(ChangeShares(true, 1, 1, 2, 2)).expect(safety)
    .then(DebitLoss(true, 1, 1, false)).expect(s.lots.nth(0).prefix == 1 and safety)
    .then(ChangeShares(true, 2, 2, 1, 3)).expect(s.lots.nth(0).prefix == 1 and safety)
    .then(DebitLoss(true, 2, 1, false)).expect(s.lots.nth(1).prefix == 2 and safety)
    .then(ChangeShares(true, 3, 1, 1, 2)).expect(s.lots.nth(0).weights.get(1) == 2 and safety)
  run close_preserves_old_weightsTest = init.then(ChangeShares(true, 1, 1, 3, 3)).expect(safety)
    .then(DebitLoss(true, 1, 2, true)).expect(s.epoch == 1 and s.total == 0 and safety)
    .then(ChangeShares(true, 2, 2, 2, 2)).expect(s.lots.nth(0).weights.get(1) == 3 and safety)
    .then(DebitLoss(true, 2, 1, true)).expect(safety)
    .then(ChangeShares(true, 3, 3, 1, 1)).expect(s.index == List(1, 2, 3) and safety)
  run rejected_replay_noopTest = init.then(ChangeShares(false, 1, 3, 1, 1)).expect(s == before and safety)
    .then(ChangeShares(true, 1, 1, 1, 1)).expect(safety)
    .then(ChangeShares(true, 1, 1, 1, 1)).expect(s == before and safety)
    .then(ChangeShares(true, 1, 2, 1, 2)).expect(s == before and safety)
    .then(ChangeShares(true, 2, 2, 0, 1)).expect(s == before and safety)
    .then(ChangeShares(true, 2, 2, 2, 1)).expect(s == before and safety)
  run zero_debit_fundingTest = init.then(DebitLoss(true, 1, 0, false)).expect(s.lots.length() == 0 and safety)
    .then(DebitLoss(true, 2, 0, true)).expect(s == before and safety)
    .then(DebitLoss(true, 3, 1, false)).expect(s == before and safety)
    .then(ChangeShares(true, 1, 1, 1, 1)).expect(safety)
    .then(DebitLoss(true, 2, 1, false)).expect(safety)
    .then(DebitLoss(true, 2, 1, false)).expect(s == before and safety)
    .then(DebitLoss(true, 2, 2, false)).expect(s == before and safety)
    .then(DebitLoss(false, 3, 1, false)).expect(s == before and safety)
    .then(Funding).expect(s.index == before.index and s.lots == before.lots and safety)

  // No lot exists. A permutation of owners 1 and 2 passes every V1 invariant.
  // The final accepted change introduces owner 3 after those entries exist.
  run ordering_before_first_lotTest = init.then(ChangeShares(true, 1, 1, 1, 1))
    .expect(s.lots.length() == 0 and safety)
    .then(ChangeShares(true, 2, 2, 1, 2))
    .expect(s.lots.length() == 0 and safety)
    .then(ChangeShares(true, 3, 3, 1, 3))
    .expect(s.lots.length() == 0 and safety_without_order)
    .expect(inv_index_append_only)
    .expect(s.index == List(1, 2, 3) and safety)
}
