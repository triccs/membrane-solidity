// Parent-run transformation controls only; no model/domain changes.
module maturity_fold_controls {
  import carry_full_close_maturity as Original from "./original"
  import carry_full_close_maturity_rewritten_controls as Rewritten from "./candidate_control_import"

  pure val prefix: Original::State = { ...Original::EMPTY,
    lots: List({ ts: 1, c: 2, w: 2 }, { ts: 2, c: 5, w: 8 }, { ts: 3, c: 6, w: 11 }),
    head: 1, tail: 3, base: 2, baseW: 2, mature: 2, live: 6 }
  pure val truncated: Original::State = { ...prefix, tail: 2, live: 5 }
  pure val headTwo: Original::State = { ...prefix, head: 2, base: 5, baseW: 8, mature: 5 }
  pure val replacement: Original::Lot = { ts: 4, c: 7, w: 15 }

  pure def agree(x: Original::State): bool =
    Original::representation(x) and Rewritten::representation(x)
    and Original::sumActive(x) == Rewritten::sumActive(x)
    and Original::sumActiveW(x) == Rewritten::sumActiveW(x)
    and Set(0, 1, 2, 3, 4).forall(cutoff =>
      Original::firstAfter(x, cutoff) == Rewritten::firstAfter(x, cutoff))
    and Set(0, 1, 2, 3, 4, 5, 6, 7).forall(target =>
      Original::firstAmount(x, target) == Rewritten::firstAmount(x, target))

  pure def rejected(x: Original::State): bool =
    not(Original::representation(x)) and not(Rewritten::representation(x))

  action initControls: bool = Original::init
  run emptyHelpersTest = initControls.expect(agree(Original::EMPTY)
    and Original::putLot(List(), 0, replacement) == Rewritten::putLot(List(), 0, replacement))
  run expiredPrefixHelpersTest = initControls.expect(agree(prefix) and agree(headTwo)
    and Original::sumActive(prefix) == 4 and Rewritten::sumActiveW(prefix) == 9)
  run truncatedSuffixHelpersTest = initControls.expect(agree(truncated)
    and Original::sumActive(truncated) == 3 and Rewritten::sumActiveW(truncated) == 6
    and Set(0, 1, 2, 3).forall(index =>
      Original::putLot(truncated.lots, index, replacement) == Rewritten::putLot(truncated.lots, index, replacement)))
  run malformedTailRejectedTest = initControls.expect(rejected({ ...prefix, tail: 4 }))
  run noncanonicalEmptyRejectedTest = initControls.expect(rejected({ ...prefix, head: 1, tail: 1 }))
  // Only ordering is broken: all cumulative-weight identities remain valid.
  run preHeadOrderRejectedTest = initControls.expect(rejected({ ...headTwo, baseW: 5,
    lots: List({ ts: 1, c: 2, w: 2 }, { ts: 1, c: 5, w: 5 }, { ts: 3, c: 6, w: 8 }) }))
  run preHeadWeightRejectedTest = initControls.expect(rejected({ ...headTwo,
    lots: Original::putLot(headTwo.lots, 0, { ts: 1, c: 2, w: 3 }) }))
}
