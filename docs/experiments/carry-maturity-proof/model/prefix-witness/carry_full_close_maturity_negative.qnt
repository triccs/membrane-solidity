// Deliberate MODEL faults, not Solidity mutants or a Solidity mutation kill rate.
// Each named run MUST FAIL its final expectation; invoke separately (memo).
module carry_full_close_maturity_negative {
  import carry_full_close_maturity.* from "./carry_full_close_maturity"
  action corruptState(nextState: State): bool = all {
    s' = nextState, before' = before, clock' = clock,
    oldResult' = oldResult, candidateResult' = candidateResult, full' = full,
    removed' = removed, expired' = expired, consumed' = consumed, fromMature' = fromMature
  }
  action corruptCandidate(nextState: State): bool = all {
    s' = s, before' = before, clock' = clock,
    oldResult' = oldResult, candidateResult' = nextState, full' = full,
    removed' = removed, expired' = expired, consumed' = consumed, fromMature' = fromMature
  }
  action badBase: bool = corruptState({ ...s, base: s.base + 1 })
  action badPrefix: bool = {
    val last = s.lots[s.tail - 1]
    val newTs = s.lots[0].ts
    val priorC = atC(s, s.tail - 2)
    val priorW = atW(s, s.tail - 2)
    corruptState({ ...s, lots: putLot(s.lots, s.tail - 1,
      { ...last, ts: newTs, w: priorW + (last.c - priorC) * newTs }) })
  }
  action badResetBacking: bool = corruptState({ ...s, lots: List() })
  action badEvent: bool = corruptCandidate({ ...candidateResult,
    updates: candidateResult.updates.slice(0, candidateResult.updates.length() - 1) })
  action badGrace: bool = corruptCandidate({ ...candidateResult, graceStart: 0, graceEnd: 0 })

  pure def prefixWeightsValid(x: State): bool = range(0, x.tail).foldl(true, (ok, i) =>
    ok and x.lots[i].w - atW(x, i - 1) == amount(x, i) * x.lots[i].ts)

  run badBaseCounterexample = init.then(Record(2)).then(badBase).expect(inv_representation)
  run badPrefixCounterexample = init.then(Record(2)).then(Tick(1)).then(Record(4))
    .then(badPrefix).expect(prefixWeightsValid(s) and inv_mass and inv_uint_bounds)
    .expect(inv_representation)
  run badResetBackingCounterexample = init.then(Record(2)).then(Record(0))
    .then(badResetBacking).expect(inv_full_backing_grace)
  run badEventCounterexample = init.then(Record(2)).then(Record(0))
    .then(badEvent).expect(inv_equivalence)
  run badGraceCounterexample = init.then(Tick(1)).then(Record(2)).then(Record(0))
    .then(badGrace).expect(inv_equivalence)

  // Positive witness ONLY: corrupted ordering retains weights, mass and uint bounds.
  run badPrefixPreconditionsWitness = init.then(Record(2)).then(Tick(1)).then(Record(4))
    .then(badPrefix).expect(prefixWeightsValid(s) and inv_mass and inv_uint_bounds)
}
