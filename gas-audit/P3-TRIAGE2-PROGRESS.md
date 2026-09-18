# P3 TRIAGE 2 — the 9,859-wei BIDDER SHORTFALL (D15 differential)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, parent tip `3bb9eb31`.

`FOUNDRY_FUZZ_RUNS=3000 forge test --match-test testFuzz_IdenticalOpSequences
--fuzz-seed 424242` failed at run 145:

```
BIDDER SHORTFALL past the tripwire: retractable CDT: 9859 > 5000
args=[259568201333915552752092481622292451889]
```

**VERDICT: ROUNDING-CLASS. Not a defect. The 5,000 constant was the thing that
was wrong — and it was the SECOND fitted constant to be beaten.** The earlier
story ("a shortfall arises only via the victim's own retract") is **REFUTED**:
this sequence contains ZERO retracts before the shortfall.

> NOTE on reproduction: `FOUNDRY_FUZZ_RUNS` does **not** widen this test.
> The inline `/// forge-config: default.fuzz.runs = 256` above
> `testFuzz_IdenticalOpSequences` overrides the profile and the env var. To
> sweep wider, edit that line (this triage ran it at 3,000 and put it back).

---

## 1 — THE SEQUENCE

12 ops; ops 0-1 are no-op liquidation skips (empty queue). Tier 5 is where it
happens. **No retract occurs anywhere before the shortfall** — the only retracts
in the run are the final settle's.

| op | action | numbers |
|---|---|---|
| 2 | SUBMIT `BIDDERS[1]` tier 5 | `190,577,784,143,182,427,172` → id 1 |
| 3 | SUBMIT `BIDDERS[2]` tier 5 | `371,906,862,903,283,986,460` → id 2 |
| 4 | LIQUIDATE | max `281,242,323,523,233,206,816`, sent `92,143,961,397,475,209,988` |
| 5 | SUBMIT `BIDDERS[2]` tier 0 | `451,518,825,710,319,759,165` → id 3 |
| 6 | LIQUIDATE | max `366,380,574,616,776,482,990`, sent `63,195,523,004,648,834,030` |
| 7 | LIQUIDATE | max `332,187,975,455,669,162,338`, sent `44,651,496,010,714,934,691` |
| 8 | LIQUIDATE | max `12,598,883,617,059,850,951`, sent `86,399,049,437,053,206,020` |
| 9 | **SUBMIT `BIDDERS[0]` tier 5** | **`934,081,396,609,783,187,590` → id 4 — THE JOIN** |
| 10 | SUBMIT `BIDDERS[0]` tier 1 | `885,514,422,681,612,467,281` → id 5 |
| 11 | LIQUIDATE | max `1,453,988,372,678,125,840,428`, sent `59,929,758,917,496,514,797` |

The shortfall appears at **op 11**, on `retractable CDT` for **`BIDDERS[0]`
(0x1111)** — and 0x1111 is the bidder that JOINED at op 9. It never retracts,
and no other bidder in the tier is short (ids 1 and 2 come out bit-identical on
both sides). It stays at 9,859 for the rest of the run.

`_assertConserves` (CDT custody, `queue holds no collateral at rest`, collateral
custody, `paid + owed <= delivered`) held on **BOTH** sides at **every** op —
the instrumented replay ran with those assertions live and only the two
tripwires converted to logs; the conversion was reverted before committing.

## 2 — ATTRIBUTION (Python reconstruction; matches to the wei)

**IT IS A ONE-WEI DENOMINATOR, FROZEN BY A JOIN, DIVIDED INTO A BIG PRINCIPAL.**

Tier 5 takes three draws (ops 4/7/8) with nobody touching it in between, so:

```
eager, floors once per draw:  P = floor(floor(P4·T7/T4)·T8/T7) = 38,389,875,452,482,580
deferred, ONE fold:           P = floor(P4·T8/T4)              = 38,389,875,452,482,581
                                                            gap = 1 wei
```

Op 9's bid **freezes that wei into its own `productSnapshot`**, and every later
reconstruction divides by it:

```
live = floor(d · P / P_snap)        d = 934,081,396,609,783,187,590
coll = floor(d · ΔS / P_snap)       P = 15,554,035,258,671,918 (EQUAL on both sides after op 11)

liveE = 378,452,256,124,694,915,345     liveD = 378,452,256,124,694,905,486   → 9,859
pendE =  22,901,641,486,632,836,763     pendD =  22,901,641,486,632,836,167   →   596
```

so the amplifier is the value over the snapshot, on both legs:

| term | value |
|---|--:|
| `live / P_snap` | **9,858.1** → shortfall **9,859** |
| `pend / P_snap` | **596.6** → shortfall **596** |
| `d / P_snap` (the bound's amplifier) | 24,331 |
| relative size | **2.6e-17** of the principal |

**NEITHER SIDE OVER-ATTRIBUTES.** Exact entitlement `d·T11/T10 =
378,452,256,124,694,916,167`; eager sits 823 below it, deferred 10,682 below.
Both floors are downward, which is why conservation survives either way — the
deferred side is here the LESS accurate of the two, not the more accurate one
(the op-11 fold floored its 1-wei product advantage away while the bid kept the
larger denominator).

**THE MISSING WEI ARE STRANDED, NOT TRANSFERRED.** The tier's `total` is exact
subtraction and is bit-identical on both sides throughout. After the full
settle, tier 5 holds `1,080` wei on the eager side and `10,939` on the deferred
side with no bids left — the difference is the shortfall to the wei, and no
bidder's balance absorbed it.

**THE BRIEF'S CANDIDATE BOUND DOES NOT APPLY.** `(#mid-run retracts + 1) ×
FLOORS × maxPrincipal / product` presumes a retract; this sequence has none.
The re-seeding event is a **SUBMIT into a tier with un-folded draws pending**.
Retract and submit are the same class of event — both freeze a snapshot — so
the bound has to count SNAPSHOT-FREEZING ACTIONS, and the safe way to do that
is the draw count, which upper-bounds the index gap either way.

## 3 — THE DERIVED BOUND (replaces the constant)

```
|live_E − live_D| ≤ d·|P_E/P_snapE − P_D/P_snapD| + 1
                  ≤ (d / P_snap)·(|δP| + |δP_snap|) + 1            [P ≤ P_snap]
|coll_E − coll_D| ≤ (d / P_snap)·|δΔS| + (coll / P_snap)·|δP_snap| + 1
δ ≤ FLOORS_PER_DRAW_PER_TIER × draws
```

shipped as `_shortfallTripwire(kind)`:

```
principal leg:  FLOORS(6) × (drawCount+1) × ceil( maxSubmit              / minProductE )
collateral leg: FLOORS(6) × (drawCount+1) × ceil((maxSubmit + collSentE) / minProductE )
```

- `maxSubmit` and `collSentE` are the harness's OWN inputs; `minProductE` is the
  **eager reference's** smallest product. Nothing the contract under test writes
  can widen its own gate (the FIXUP2 self-widening trap).
- The collateral leg is NOT scaled by `maxCollPerCdt`: that rate reaches 8.3e17
  on the 40-seed corpus and puts the gate at 9.3e25 wei, i.e. vacuous. The
  correct second amplifier is `coll / P_snap`, and `coll ≤ collSentE`.

**Numbers for this seed:** amp = `934,081,396,609,783,187,590 /
15,554,035,258,671,918` = 60,054; 5 draws ⇒ bound = `6 × 6 × 60,054` =
**2,161,944** against a 9,859-wei shortfall — inside by **219x**, where the
fitted 5,000 failed by 2x. 40-seed corpus: principal leg **112,161,192**,
collateral leg **790,823,088**, measured shortfall **0**.

**PLUS AN ABSOLUTE RELATIVE-SANITY CAP.** Above 5,000 wei (which survives only
as the dust floor), a shortfall must be ≤ `1 / RELATIVE_SANITY_DIVISOR = 1e-9`
of the value it is measured against. Rounding is ~1e-17 relative (measured 2.6e-17
here), a mis-attribution is percent-scale, so the cap sits ~8 orders above
legitimate rounding and ~7 below a 1% bug. `worstShortfallRel` (parts per 1e18)
is tracked and logged by `test_ReportWorstDeviation`; the 40-seed corpus reports 0.

## 4 — A THIRD FITTED CONSTANT FELL

The MAGNITUDE gate `_devTripwire()` = `50,000 × maxCollPerCdt` was also beaten,
by the steerability test's idle arm: **51,111 wei** at a collateral-per-CDT rate
of 1 (so the FIXUP4 factor is inert). Cause: FIXUP4's own derivation carries a
DRAW COUNT (`(n+1) + Σ(i−1)·k_i/T_{i−1}`), and 50,000 absorbed it at the ~10
draws per sequence the corpus drives; one tier taken to 201 draws leaves that
regime. **Fix:** `_devTripwire(kind) = max(fitted, _shortfallTripwire(kind))` —
the sharp constant keeps guarding the corpus regime, the derived bound takes
over outside it, and a `max` is never below the value it replaces.

## 5 — STEERABILITY (`test_D15_Steerability_ChurnCannotOpenAGap`)

**Answer: NO. An attacker cannot make another bidder short by more than the
pre-D15 code already did, and nothing it costs the victim ever reaches the
attacker.**

Mechanism first. The only lever A has on B's `floor(d_B·P/P_snap_B)` is `P`'s
accumulated floor error; A adds to it only by forcing FLUSHES; a flush with no
pending draw is a no-op; so the extra floors A can buy are capped by the number
of DRAWS — and one floor per draw IS the eager (pre-D15) chain. **Maximal churn
drives the deferred queue exactly onto the pre-D15 queue and cannot go past it.**
In production the draw side is Cdp-only, so A cannot manufacture draws either.

Measured, 200 rounds, victim and attacker in the same tier:

| arm | victim `|E−D|` | attacker gain | attacker gas |
|---|--:|--:|--:|
| 1 — A retracts `MINIMUM_BID` before every draw | **0** | **0** | 104,863,537 (524,318/action) |
| 2 — A idle, same draws (the control) | 93,334 over 201 draws (**462/draw**) | 147,000 (its own rounding) | 0 |

- The whole budget A could ever move is arm 2's gap, and it grows at most ONE
  product floor per draw: ceiling `d / P_snap` = **1,658 wei/draw**, measured 462.
- **Cost: ~1,123 gas per wei** the attacker can strand (and it strands them —
  arm 1 shows the attacker's own totals track the reference exactly, gain 0).
- Where the wei go: escrow dust. The tier `total` is unchanged and exact; only
  the per-bid reconstructions sum further below it. Seed 424242 pins the same
  thing at settle: eager strands 1,080, deferred strands 10,939, nobody is paid
  the 9,859.
- `_assertConserves` runs on every op of both arms.

## 6 — CONTRACT BISECT

`git show <sha>:contracts/LiqQueue.sol > contracts/LiqQueue.sol`, rebuild, run
an oracle-free replay of the 11 ops, restore (`git diff --stat contracts/`
empty, verified, and the restored file byte-compared against the pre-bisect copy).

| `contracts/LiqQueue.sol` at | product gap at join | shortfall |
|---|--:|--:|
| `0d2537e5` — D15 itself | 1 | **9,859** |
| `08203abc` — fixup batch 1 (lazy compaction, zero-at-fold) | 1 | **9,859** |
| `a933abd7` — threshold reset | 1 | **9,859** |
| HEAD | 1 | **9,859** |

**No fixup introduced it.** It is D15's own arithmetic, unchanged since the
proposal commit; earlier seeds simply never joined a bid onto a tier that was
carrying un-folded draws AND then drew it.

## 7 — WHAT CHANGED

`test/LiqQueueDeferredDifferential.t.sol` only. **No contract change.**

1. `minProductE` — the eager reference's smallest product, tracked per op.
2. `_shortfallTripwire(kind)` — the derived per-sequence shortfall bound above.
3. `_dev` — the fitted 5,000 constant replaced by TWO gates (derived bound +
   relative-sanity cap); assertion messages now carry `short`, `bound`, `eager`.
   `BIDDER_SHORTFALL_TRIPWIRE` survives as the dust floor of gate 2.
4. `_devTripwire(kind)` — now `max(fitted, derived)`; see §4.
5. `worstShortfallRel` tracked and logged; `worstBidderShortfall` unchanged.
6. `test_D15_JoinMidDivergence_Seed424242_IsRoundingClass` — new, pins the whole
   sequence: the 1-wei product gap at the join, both snapshots, both payouts,
   both amplifiers, the exact entitlement both sides sit below, the
   1,080 / 10,939 stranded residues, and both gates.
7. `test_D15_Steerability_ChurnCannotOpenAGap` — new, both arms, §5.

## 8 — SUITES (this worktree, my runs)

| suite | result |
|---|---|
| `test/LiqQueueDeferredDifferential.t.sol` (full, incl. the 256-run fuzz) | **19 passed / 0 failed** (was 17) |
| `testFuzz_IdenticalOpSequences` @ 3,000 runs × seeds 424242 / 1449679427 / 0xC0FFEE / 7 / 42 / 0xD15FEED | **green, 18,006 runs** |
| same @ 256 runs, seeds 424242 / 1449679427 / 0xC0FFEE / 7 / default (after clearing the cache) | green, all five |
| `test/LiqQueue.t.sol` | 98 passed, 1 skipped (`--isolate`-only gas test) |
| `test/invariants/LiqQueueInvariants.t.sol` | 30/30 |

`cache/fuzz/failures/LiqQueueDeferredDifferentialTest/testFuzz_IdenticalOpSequences`
removed (that entry only, AFTER it replayed green at 3,000 runs). `cache/fuzz/`
is UNTRACKED (`?? cache/fuzz/`) and nothing under `cache/` was staged.

## 9 — THE CORRECTED OWNER-FACING SENTENCE

> The deferred queue can pay a bidder LESS than the pre-D15 queue would have,
> and it does not take a retract to get there: a bid that JOINS a tier carrying
> un-folded draws freezes a `productSnapshot` one wei away from the eager
> chain's, and the next liquidation turns that wei into `value / P_snap` wei —
> **9,859 wei on a 378e18 principal, 2.6e-17, the worst the fuzz has found in
> 18,000+ runs.** Neither side ever over-attributes (both floor below the exact
> entitlement), conservation holds on every op, and the missing wei are
> STRANDED as escrow dust in the emptied tier — no bidder, and no attacker,
> is ever paid them. An attacker CANNOT steer it: forcing a flush before every
> draw is the most it can do, and that drives the deferred queue exactly onto
> the pre-D15 queue (measured: 0 wei of gap, 0 gain, 105M gas for 200 actions).
> Both gates that bound this are now DERIVED per sequence from the floor count
> and the run's own amplifiers, plus an absolute 1e-9 relative-sanity cap —
> three fitted constants have now been beaten by widened fuzzing, and none is
> left in the bidder-facing path.
