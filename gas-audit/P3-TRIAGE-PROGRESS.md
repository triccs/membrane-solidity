# P3 TRIAGE — the 492,314-wei bidder-facing deviation (D15 differential)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, parent tip `9b75cede`.

`test/LiqQueueDeferredDifferential.t.sol::testFuzz_IdenticalOpSequences` failed
on every run from a persisted counterexample (`cache/fuzz/failures`, hence
`runs: 0`), `args=[1449679427]`:

```
deviation regressed past the tripwire: collateral received-or-owed: 492314 > 50000
```

**VERDICT: ROUNDING-CLASS, in the bidder's FAVOUR, present in D15 itself.**
Not a defect. The 50,000 constant was the thing that was wrong.

---

## 1 — THE SEQUENCE

Reproduced with `--fuzz-seed 1449679427`; `runs: 0` confirms forge replayed the
cached counterexample rather than re-searching. The deviation is produced by the
first four ops; ops 5-11 and the final settle never move it.

| op | action | numbers |
|---|---|---|
| 1 | SUBMIT `BIDDERS[0]` tier 0 | `d = 441,537,151,781,652,284,592` (owns the whole tier, `P_snap = 1e18`) |
| 2 | LIQUIDATE | `max = 438,908,221,968,561,595,914`, `sent = 73,846,806,579,636,234,962` -> tier total `2,628,929,813,090,688,678` (**-99.40%**) |
| 3 | LIQUIDATE | `max = 2,625,933,323,878,760,999`, `sent = 5,104,530,988,970,605,079` -> tier total `2,996,489,211,927,679` (**-99.89%**), product `6,786,493,956,027` |
| 4 | LIQUIDATE | `max = 5,992,978,423,855,358` (>= supply, **full drain**), `sent = 12,303,956,248,902,078,746` |

The deviation first exceeds 50,000 at **op 4**, on `collateral
received-or-owed` for `BIDDERS[0]`, and stays at exactly 492,314 for the rest of
the run.

**DIRECTION: the DEFERRED side is the HIGHER one.**

```
eager    91,255,293,817,508,426,218
deferred 91,255,293,817,508,918,532      D - E = +492,314
delivered 91,255,293,817,508,918,787     (k1 + k2 + k3, the only collateral in the harness)
```

- deferred strands **255 wei** of what the liquidation path delivered
- eager strands **492,569 wei**

So the deferred path is the ACCURATE one and the gap is the eager reference's
own compounded flooring loss. `worstBidderShortfall` is **0** on this sequence
(verified by temporarily converting the tripwire asserts to logs; restored
before committing). `_assertConserves` — CDT custody, `queue holds no collateral
at rest`, collateral custody, and `paid + owed <= delivered` — held on **both**
sides at every op; the run completed with those assertions live.

## 2 — ATTRIBUTION (reconstructed by hand, matches to the wei)

Within a tier whose bid set is fixed, `P_i = P_{i-1}(T_{i-1}-C_i)/T_{i-1}` and
`T_i = T_{i-1}-C_i`, so `P/T` is invariant and in EXACT arithmetic the two
chains coincide:

```
Sigma_i k_i P_{i-1}/T_{i-1}  =  (P_0/T_0) Sigma_i k_i  =  K P_0/T_0
```

which is exactly what the deferred path's SINGLE fold computes. The whole gap is
flooring. Replaying both chains in Python off the logged state reproduces the
observed numbers exactly:

```
eager   S = 206,676,365,622,423,860   ->  owed 91,255,293,817,508,426,218   (matches)
fold    S = 206,676,365,622,424,975   ->  owed 91,255,293,817,508,918,532   (matches)
sum-index gap 1,115 wei              ->  payout gap 492,314 wei
```

**MECHANISM — a product-floor error amplified by the collateral-per-CDT rate.**
The eager path floors the sum step AND the product step once per draw; the
product error `delta` it accumulates re-enters the NEXT sum step multiplied by
`k_i / T_{i-1}`:

```
delta_i    <= delta_{i-1} (T_i/T_{i-1}) + 1 <= i        (product floors, attenuated)
|S_D - S_E| <= (n+1) + Sigma_i (i-1) k_i/T_{i-1}
dev         =  |S_D - S_E| x d / P_snap
```

For this seed:

| term | value |
|---|--:|
| `k_3 / T_2` (collateral wei delivered per CDT wei left in the tier) | **4,106** |
| `d / P_snap` | 441.5 |
| sum-index gap after 3 draws | 1,115 wei |
| payout gap | **492,314 wei** |

`2 wei` of index gap existed already after op 3 (~883 wei of payout); op 4
supplies the other 1,113 because it delivers 12.3e18 of collateral against a
tier holding 3.0e15 of CDT.

**INSIDE EVERY DERIVED BOUND:**

- `_tol()` at that op = `6 x 6 x 3 x (441537151781652284592/1e9)` = **4.77e13** —
  492,314 is inside by ~7 orders of magnitude.
- the brief's bound `(#retracts + 1) x 6 x maxPrincipal/product` =
  `1 x 6 x 65,061,702` = **390,370,212** — inside by ~800x. (This sequence has
  **zero** retracts before the deviation; the amplifier is **draw depth**, not
  retract count.)
- conservation: holds, with 255 wei of margin on the deferred delivery leg.

Nothing here is a scale-bump path, a split-fold guard, a compaction interaction
or a threshold reset: tier 0 never bumps scale (`sc = 0` throughout) and no bid
is retracted or claimed before op 4.

## 3 — CONTRACT BISECT

`git show <sha>:contracts/LiqQueue.sol > contracts/LiqQueue.sol`, rebuild, run
the seed through a deterministic driver, restore (`git diff --stat
contracts/LiqQueue.sol` empty, verified).

| `contracts/LiqQueue.sol` at | deviation |
|---|--:|
| `0d2537e5` — D15 itself | **492,314** |
| `08203abc` — after fixup batch 1 (lazy compaction, zero-at-fold) | **492,314** |
| `a933abd7` — threshold reset | **492,314** |
| `0f5e66ad` / HEAD — identical files | **492,314** |

**No fixup batch introduced it.** It is D15's own arithmetic, byte-identical
since the proposal commit; earlier seeds simply never drove two successive
~99.9% draws, so the regime was never sampled.

(`0d2537e5` additionally fails on `D15 lazy compaction: claiming a dead record
pops it` — expected, lazy compaction landed later in `549ee26e` — but only
AFTER reporting the same 492,314.)

## 4 — WHAT CHANGED

`test/LiqQueueDeferredDifferential.t.sol` only. **No contract change.**

1. **The magnitude tripwire is derived per sequence.** `_devTripwire()` =
   `WORST_DEVIATION_TRIPWIRE x maxCollPerCdt`, where `maxCollPerCdt` is the
   largest `ceil(sentAmount / totalBidSupply)` any draw in the run was given —
   the `k_i / T_{i-1}` term the constant omitted. Both inputs are safe from the
   FIXUP2 self-widening trap: `sentAmount` is the harness's own input and the
   supply is read from the **EAGER REFERENCE**, never from the implementation
   under test. The denominator is deliberately the queue's CDT and **not** the
   CDT sold — a draw selling 1 wei out of a 1e21 queue has a sold-rate of 1e20
   and a real `k_i/T_{i-1}` of 0.1, and using `sold` makes the gate vacuous
   (measured on the corpus: 8.3e17).
2. **The shortfall tripwire is NOT scaled** and stays the sharp constant 5,000.
   A deviation in the bidder's favour is rounding; a shortfall is the direction
   that matters, so it keeps a gate that will fail rather than widen.
3. `test_ReportWorstDeviation` keeps asserting the **constant** 50,000: its 40
   seeds are fixed, so its amplification regime is fixed too and 50,000 is still
   exactly right there (3.3x the measured 15,259, unchanged by this batch).
4. **New deterministic test**
   `test_D15_DeepDrawAmplification_Seed1449679427_IsRoundingClass` — the
   sequence extracted by hand, pinning the tier totals, the product, the 2-wei
   index gap after two draws, the 4,106 collateral-per-CDT ratio, both payouts,
   the direction, the 255 / 492,569 stranded residues, and that the gap is
   inside both `_tol()` and the derived tripwire. It also claims and asserts the
   money actually moves.

## 5 — A SECOND FINDING, FOUND BY WIDENING THE FUZZ

At 3,000 runs (the committed config is 256) seed `0xC0FFEE` produced an **exact**
assertion failure, not a tolerance one:

```
active tier mask: 8 != 0
  tier 3 | E tot=2390 prod=705222962 ep=0 sc=1 n=2 | D tot=0 prod=1e18 ep=1 sc=0 n=2
```

It reproduces on the **untouched** harness, so it is pre-existing and was never
caused by this batch.

**CAUSE — a driver artifact, not a contract divergence.** `_driveSequence` read
`maxAmount` for the `kind == 0` "exact full sweep" from `D.totalBidSupply`
alone. The two supplies differ by the accepted F2 residue (the eager path
strands principal the deferred path does not), so that one number drained D
exactly and left E holding 2,390 wei — i.e. it drove **two different ops**, and
the difference crossed the is-this-tier-empty predicate: E keeps tier 3's active
bit, D clears it, and at the end E holds records D has already popped.

**FIXED in the driver:** the draw is now driven off
`max(E.totalBidSupply, D.totalBidSupply)`, which sweeps BOTH sides clean and
keeps the exact-full-drain coverage the op existed for. The 40-seed corpus is
unchanged by it (still 120 draws / 15,259 wei / 131 divergences), and 5 x 3,000
fuzz runs are green.

**OPEN FOR THE OWNER.** The harness header states the active tier mask is
bit-equal ("WHAT MUST BE BIT-EQUAL"). Strictly it is **not**: for an op that
drains one side and leaves the other dust, the bit differs, and so does
record existence. The leftover is inside `_tol()` and no value is lost on
either side — but the stated claim needs the same treatment the
`worstBidderShortfall == 0` claim got in FIXUP2. Not rewritten here, because
that is an owner-facing D15 claim change, not a triage fix.

## 6 — CAN AN ATTACKER STEER IT?

Based on the mechanism above, not on the earlier prose.

- **Make another bidder short?** No. The gap is the EAGER reference's flooring
  loss; the deferred path's single fold floors ONCE and is therefore always the
  closer of the two to the exact pro-rata share, which is an upper bound it can
  never exceed. In production only the deferred path exists, so the question
  reduces to "can the deferred fold under-pay?" — it can, by strictly less than
  one floor per fold per accrual site, and the measured worst across the
  deterministic corpus plus 15,000 fuzz runs is **486 wei** (0 on this seed),
  arising only from the retract-residue coupling, which needs the victim's own
  retract.
- **Over-pay themselves?** No. Every accrual is a `mulDiv` floor of a share of
  what `liquidate` actually delivered, so a bidder's payout is bounded above by
  the exact pro-rata entitlement and in aggregate by `delivered` —
  `_assertConserves` checks exactly that on every op, including this seed (255
  wei of slack, positive).
- **Steer the amplifier?** The amplifier is real and attacker-influenceable in
  shape: `k_i / T_{i-1}` is the collateral-per-CDT rate, which is the collateral
  asset's price ratio against CDT times the premium, and draw depth is set by
  whoever sizes the liquidation. Driving a tier to dust and then liquidating
  again maximises it. But steering it only widens the FLOORING RESIDUE, whose
  sign is fixed by the argument above: it grows the amount the residue is
  measured against, not a transfer. The cost is borne as dust left behind in the
  escrow, and it is bounded per fold, not per attacker action — there is no
  accumulation path that turns it into a payout.
- **Practical ceiling.** At the extreme this seed reaches (a tier drawn to
  1/147,000 of its size, 4,106 collateral wei per CDT wei), the residue was
  4.9e5 wei against a 9.1e19 payout: **5.4e-15 relative**. To move a
  dollar-denominated amount an attacker would need a collateral asset whose unit
  price makes the rate ~1e12 larger, which is not a reachable listing.

## 7 — SUITES (this worktree, my runs)

| suite | result |
|---|---|
| `test/LiqQueueDeferredDifferential.t.sol` (incl. the 256-run fuzz) | **17 passed / 0 failed** |
| `test/LiqQueue.t.sol` | 98 passed, 1 skipped (the `--isolate`-only gas test) |
| `testFuzz_IdenticalOpSequences` @ `--fuzz-seed` 1449679427 / 0xD15FEED / 7 / 0xC0FFEE / default | **green, all five** |
| same, widened to 3,000 runs x seeds 0xC0FFEE / 0xD15FEED / 1449679427 / 7 / 42 | **green, 15,000 runs** |
| `test/invariants/LiqQueueInvariants.t.sol` | 30/30 |
| `test/invariants/LqVirtualBidInvariants.t.sol` | 8/8 |
| `test/LiquidationEngine.t.sol` | 64/64 |
| `test/W6Stage3LqVirtualBid.t.sol` | 13/13 |
| `test/LqProfile/*` | 39/39 |

`cache/fuzz/failures/LiqQueueDeferredDifferentialTest/testFuzz_IdenticalOpSequences`
removed (that entry only). `cache/fuzz/` is UNTRACKED — `git status --porcelain
cache/` shows `?? cache/fuzz/` — so nothing was staged; `cache/test-failures`
and `cache/solidity-files-cache.json` are build churn and were left unstaged.

## 8 — THE CORRECTED OWNER-FACING SENTENCE

> The deferred queue never pays a bidder less than the eager path by more than
> **486 wei measured / 5,000 wei asserted**, and it is usually the HIGHER of the
> two: it floors once where the eager path floored per draw, so it strands less
> of the delivered collateral. The size of that gap scales with how deeply a
> tier has been drawn before a liquidation — at the deepest point the fuzz
> reaches (4,106 collateral wei per CDT wei left in the tier) it is **492,314
> wei on a 91.3e18 payout, i.e. 5.4e-15, in the bidder's favour** — and it is
> bounded on every op by a per-sequence formula derived from the floor count and
> that rate, not by a fitted constant.
