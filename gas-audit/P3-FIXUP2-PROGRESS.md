# P3 FIXUP 2 — second-refuter items on D15

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`. The second adversarial review of the
first fixup batch (`549ee26e`…`08203abc`) found **compaction SOUND** and three
things to fix. All four items below are built, measured and committed.

| item | commit | code | tests | measured |
|---|---|---|---|---|
| 1 threshold reset replaces zero-at-fold | `a933abd7` | done | done | done |
| 3 compaction test gaps | `3feb2f60` | n/a | done | negative-controlled |
| 2 differential holes (a)-(d) | `e8e80eb8` | n/a | done | done |
| 4 docs | this commit | n/a | n/a | n/a |

Baselines: `gas-audit/results/membrane-isolate-P3-D15b.json`, LiqQueue 23,509 B.
New snapshot: `gas-audit/results/membrane-isolate-P3-D15c.json`.

---

## 1 — ZERO-AT-FOLD WAS A +17,088-PER-ERA REGRESSION ON THE LIQUIDATION PATH

`af2920fa` zeroed `cumCdt/cumColl/setCdt/setColl` at EVERY fold. That cycles the
packed `cum` slot `0 → non-zero → 0` forever, so the **first draw of every era**
pays a 20,000-gas zero→non-zero SSTORE instead of a 2,900-gas
non-zero→non-zero one. Not once — once per era, on the hottest path in the
protocol. It also left `setCdt/setColl` DEAD (only ever written 0), and the
4,800 refund it earned on the bidder side does not offset a repeating 20k on the
other side. Every `--isolate` gas scenario is **era-1 blind** (no tier is folded
before the measured liquidation), which is exactly why nothing caught it.

### The change (`contracts/LiqQueue.sol`)

```solidity
uint128 internal constant CUM_RESET_THRESHOLD = uint128(1) << 127;   // 2^127

// _foldPending tail:
if (cc > CUM_RESET_THRESHOLD || ck > CUM_RESET_THRESHOLD) {
    s.cumCdt = 0; s.cumColl = 0; s.setCdt = 0; s.setColl = 0;
} else {
    s.setCdt = cc; s.setColl = ck;          // the PREFIX scheme, restored
}
```

Both pairs are monotone non-decreasing, `set <= cum` always (`_foldPending` is
`set`'s only writer and assigns the `cum` it just read, or zeroes both together).

### Why the 2^128 cliff is still closed — the proof the item asked for

1. **Every fold leaves `cum <= 2^127`.** It either passed the threshold and both
   pairs went to 0, or it did not and `cum` is unchanged at or below it.
2. **Therefore an unfolded RUN starts from at most 2^127**, and the 2^128 wall
   can only be reached by a run that itself adds more than 2^127 wei — one
   caller's own `sentAmount` stream between two bidder actions.
3. The cliff that was REAL is the one in (1): `cumCdt` is bounded per drain cycle
   by `MAX_BID_THRESHOLD`, but `cumColl` takes the caller's unbounded
   `sentAmount`, so a tier's LIFETIME collateral could cross 2^128 and brick
   every later liquidation into it. That is now unreachable.
4. **`_recordDraw`'s overflow check STAYS as belt and braces** precisely because
   of the residue in (2): the reset removes the unbounded-LIFETIME cliff, not the
   unbounded-SINGLE-RUN one, and a single run is still only bounded by the caller.

**Split-fold with `set* != 0` is correct.** Everything downstream reads only the
DIFFERENCE `cum - set` (`_slotView`, and `_foldPending`'s early return), and
`_recordDraw`'s split path folds → adds the new draw to `cum` → folds again, so
the second fold sees `pending == c/k` exactly, with or without a non-zero prefix.
The first fold in that path may take the reset branch, in which case `cum` is 0
and `nc = c`; still exact.

### The gas assertion the previous batch lacked

`test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold`
(`test/LiqQueue.t.sol`). Two identical tiers on two assets, both take a first
partial draw, only ATOM's bidder then folds (a claim); the second draw is
measured on each.

**MUST RUN UNDER `--isolate`.** Inside one transaction the second write to a slot
is a dirty-slot write (100 gas) whatever the scheme, so the comparison is
vacuous. The test probes for isolation (two same-slot SSTOREs from two external
calls) and `vm.skip`s rather than passing on a measurement it did not make. It
therefore shows as `1 skipped` in an ordinary suite run — that is by design.

```
forge test --match-path test/LiqQueue.t.sol --match-test DrawAfterFold \
  --skip CuratorAprRate.t.sol --isolate -vv
```

| second draw on a long-lived tier | zero-at-fold (reverted) | THRESHOLD RESET |
|---|--:|--:|
| era-1 draw, virgin tier | 181,005 | 181,017 |
| **era-2 draw AFTER a bidder fold** | **146,805** | **129,717** |
| second draw with NO fold between | 132,115 | 132,127 |

**Per-era cost of the fold, made visible: +17,088 gas** (146,805 − 129,717).

Against the unfolded control the threshold reset is **2,410 CHEAPER**, all of it
structural — but NOT from `_slotView`'s early return: `_slotView` is not on the
liquidation path, `liquidate` reaches it only via `_foldPending`, which only
runs through waiting-bid PROMOTION. The saving is `_recordDraw`'s split-fold
guard: with no pending left after the fold, it skips a cold `productSnapshot`
SLOAD (~2,100 gas) and the `mulDiv` that would otherwise check it (~300 gas).
Neither is an SSTORE-class difference. The assertions are `gAfterFold <=
gNoFold + 100` (the regression guard) and `gNoFold <= gAfterFold + 3,000` (the
two draws must be doing the same work).

**CI NOTE:** this test self-`vm.skip`s without `--isolate` (see above), and no
workflow under `.github/workflows/` passes `--isolate` today — CI must run it
under a dedicated `--isolate` invocation or it only ever shows `1 skipped`
there, never a real pass of this regression check.

**NEGATIVE CONTROL** — zero-at-fold restored, nothing else changed:

```
[FAIL: a fold must not make the NEXT DRAW more expensive: 146805 > 132215]
      test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold()
```

Code restored byte-for-byte and re-run green.

### `CumulativeDrawOverflow` test KEPT and strengthened

`test_LiqQueue_D15_CumulativeDrawsBeyond2Pow128_DoNotOverflow` now drives
**6 cycles × 1e38 = 6e38 wei** (1.76× 2^128 = 3.40e38) with a fold between each,
so the reset branch fires on the 2nd, 4th and 6th fold (2^127 = 1.70e38). With
the prefix scheme and NO reset the fourth cycle reverts.

---

## 2 — DIFFERENTIAL HOLES (`test/LiqQueueDeferredDifferential.t.sol`)

### (a) `FLOORS_PER_DRAW_PER_TIER` 4 → **6**

The 4 counted the NON-BUMP regime only, while the harness deliberately drives
tiers into the bump regime (`test_ScaleBumps_ReachScaleDiffTwo`,
`test_NearTotalDraws_ForceScaleBumps`). Counted from the code, per
(liquidation × tier), worst case — line numbers `contracts/LiqQueue.sol` at
`3feb2f60`, and each is now listed in the constant's NatSpec:

| # | line | expression | regime |
|---|---|---|---|
| 1 | `:2298` | `v.sum += mulDiv(pendColl, v.product, pre)` | always (sum step) |
| 2 | `:2318` | `mulDiv(v.product, v.total, pre)` | always (product step) |
|   | `:2321` | `mulDiv(v.product * SCALE_FACTOR, v.total, pre)` | the BUMP arm REPLACES `:2318` — one floor either way, counted once |
| 3 | `:2167` / `:2170` | `mulDiv(b.amount, v.product, b.productSnapshot)` | always (remaining) |
| 4 | `:2171` | `scaled / SCALE_FACTOR` | **BUMP ONLY** |
| 5 | `:2218` | `(nextScaleSum - referenceSum) / SCALE_FACTOR` | **BUMP ONLY** |
| 6 | `:2222` | `mulDiv(b.amount, totalPortion, b.productSnapshot)` | always (liquidated) |

The two extra are exactly the two `/SCALE_FACTOR` divisions the refuter named.

### (b) The amplification no longer reads the run's own product

`amp = maxSubmit / minProduct` was SELF-WIDENING: `_slotView` clamps
`newProduct` to 1 (`:2322`), so a defect that depressed `productSnapshot`
inflated its own tolerance by the same factor it corrupted the payout by, and
the assertion could not fail.

```
amp = maxSubmit / MIN_LEGIT_PRODUCT          MIN_LEGIT_PRODUCT = SCALE_FACTOR = 1e9
```

`SCALE_FACTOR` is the floor the bump machinery guarantees: the bump arm fires
exactly when the new product would fall below `SCALE_FACTOR` and multiplies it
back up by `SCALE_FACTOR`. `minProduct` is then asserted against that floor
SEPARATELY — `_assertMinProductIsLegitimate`, called from `_assertParity`, i.e.
on every op of every sequence and every fuzz run — so a depressed product FAILS
instead of widening. `maxSubmit` stays measured: it is the harness's own input,
not contract-derived, so a defect cannot move it.

**FIXUP3 CORRECTION (2026-09-18): the paragraph above is WRONG.**
`SCALE_FACTOR` is NOT a guaranteed floor — the bump arm's own output,
`floor(P · SCALE_FACTOR · T / pre)`, is itself below `SCALE_FACTOR` whenever
`P · T < pre` (a single large draw against a deep tier reaches this; worked
example in `MIN_LEGIT_PRODUCT`'s NatSpec in the differential).
`_assertMinProductIsLegitimate` no longer hard-asserts `minProduct >=
MIN_LEGIT_PRODUCT`; it asserts the invariant the
code actually gives (`0 < productSnapshot <= DECIMAL_FRACTIONAL`) and keeps
`minProduct` as a LOGGED diagnostic. `_tol()`'s `amp` still uses the CONSTANT
`MIN_LEGIT_PRODUCT` as its denominator — that choice was never wrong, only its
justification here was.

MEASURED, 40-seed corpus (`test_ReportWorstDeviation`):

```
D15 differential: liquidations driven  : 120
D15 differential: worst |deferred-eager| (wei): 15259
D15 differential: documented divergences: 131
D15 differential: worst BIDDER shortfall (wei): 0
D15 differential: derived bound (wei): 4343286033568944
D15 differential: amp = maxSubmit / MIN_LEGIT_PRODUCT: 997081274924
D15 differential: maxSubmit (wei): 997081274924534156974
D15 differential: minProduct held (floor is 1e9): 6453939701425618
```

Derivation: `6 × 6 × 121 × 997,081,274,924 = 4,343,286,033,568,944`. The old
self-widening formula gave `4 × 6 × 121 × 154,491 = 448,641,864`. The new bound
is ~9.7e6× looser as a PROOF — and that is the honest price of not letting the
run set its own denominator. The sharp guard is the 50,000-wei tripwire, which
is kept AND is now stated per-op, so the fuzz actually enforces it.
`minProduct` sits 6.45e6× above the asserted floor, so the floor assertion has
real room to fail.

### (c) THE HEADLINE ASSERTIONS MOVED INTO `_dev` — AND ONE OF THEM FAILED

`assertEq(worstBidderShortfall, 0)` and the tripwire lived only in
`test_ReportWorstDeviation`. Forge resets state per test function, so the
256-run fuzz and the ten deterministic sequences accumulated
`worstBidderShortfall` into a variable **nothing ever read**.

Stated per-op, it is **REFUTED**, on BOTH bidder legs:

```
retractable CDT              158,805,117,167,489,455,741 (D)
                           < 158,805,117,167,489,456,227 (E)     486 wei
collateral received-or-owed    9,709,732,441,624,262,345 (D)
                           <     9,709,732,441,624,262,375 (E)    30 wei
```

~3e-18 relative. **CAUSE:** superadditivity of `mulDiv`'s floor makes the gap
one-signed only across a run of draws with a FIXED bid set. `retractBid` debits
the FLOORED live principal, so a partial retract mid-run reseeds the two chains
differently and the gap can go either way. `_dev`'s own NatSpec already said so
("instead of asserting a monotonicity that the retract-residue coupling does not
actually give") while the report test asserted it anyway.

So the bidder statement is now a **BOUND, not a direction**:
`BIDDER_SHORTFALL_TRIPWIRE`, asserted per-op for every bidder-facing comparison.
**BISECTED** over the 256-run fuzz at `--fuzz-seed 0xD15FEED`:

| tripwire | result |
|--:|---|
| 100 | FAILED |
| 200 | FAILED |
| 400 | FAILED |
| **486** | **ok** |
| 500 / 600 / 800 / 1,000 | ok |

i.e. the measured worst shortfall is **exactly 486 wei**. Set to **5,000**
(10× headroom); green at seeds `0xD15FEED`, `1`, `0xBEEF`, `0x5EED42`.

Also now per-op: `assertLe(dev, WORST_DEVIATION_TRIPWIRE)` (50,000) and
`_assertMinProductIsLegitimate`. `assertLe(dev, _tol())` was already per-op.
`_dev`'s `bool bidderFacing` became `uint8 kind`
(`KIND_STATE` / `KIND_BIDDER_VALUE` / `KIND_BIDDER_PRINCIPAL`) so a comparison
says what it is comparing. The false direction claim is corrected in
`contracts/LiqQueue.sol`'s composition proof and at both NatSpec sites.

**THIS IS AN OWNER-FACING CHANGE OF CLAIM.** GAS_DECISIONS' D15 row and the
first fixup both state "bidder shortfall 0" as a property. It is not one. The
magnitude is dust (486 wei on a 1.59e20 principal) but the STATEMENT has to
change.

### (d) `test_ScaleBumps_ReachScaleDiffTwo` now asserts on a BID, not the tier

It asserted the TIER's scale ≥ 2, which does not mean any BID took the
`scaleDiff >= 2` wipe branch. It now reads each record's OWN `scaleSnapshot`
through a new `getActiveBid` on the test's `ILq` interface (the `Bid` struct is
byte-identical on both implementations), asserts the two sides snapshot the same
scale, asserts `tierScale - scaleSnapshot >= 2` — the branch's actual input —
and asserts the branch's effect (remaining principal 0) on BOTH sides.

---

## 3 — COMPACTION TEST GAPS (`test/LiqQueue.t.sol`)

**(a) NEW `test_LiqQueue_D15_Compaction_MultiIdClaim_TailIsALaterTarget`.** Every
existing compaction test claimed ONE id per call, so the case that actually needs
`bidIndex` re-read from storage mid-loop was untested. Four dead records at
indices 0..3, all ALICE's (a multi-id claim must be single-owner —
`claimLiquidations` reverts `NotBidOwner` otherwise), claimed as `[a, d]` in ONE
call: popping `a` at index 0 swap-pops the TAIL — `d` — into index 0, so the
next iteration must re-read `bidIndex[d]`. Asserts the call pays exactly
`owedA + owedD` (measured from `pendingCollateral` before the claim) and moves
exactly that much collateral; `b` and `c` keep their own shares; `c` is re-keyed
to index 0 by `d`'s pop and `b` never moves; a second multi-id call `[b, c]`
pays the remainder and empties the array. Principals are DISTINCT
(100k/200k/300k/400k).

**(b)** `test_LiqQueue_D15_Compaction_LeavesLiveRecordsAlone` gave both live bids
50,000, so a crossed index read the SAME number either way. Now **50,000 vs
70,000**, asserted BY ID through `bidIndex`, plus a distinct-index assertion and
a 70,000 retract.

**(c)** `tierMasks(asset)` asserted after EVERY compaction pop in (a) and (b),
against `_expectActiveBit` (the eager live-set predicate) and against the literal
expected bit — including both ruling cases: popping the LAST dead record of a
tier that HAS since taken a live bid (bit STAYS set) and of one that has NOT (bit
clear).

**NEGATIVE CONTROL** — the swap-pop re-key in `_removeBid`
(`tailLoc.indexPlusOne = idx + 1`) turned into a self-assignment:

```
[FAIL: the moved tail was re-keyed to index 0: 3 != 1] ..._ClaimPopsDeadRecords_AndReindexes
[FAIL: panic: array out-of-bounds access (0x32)]       ..._LeavesLiveRecordsAlone
[FAIL: panic: array out-of-bounds access (0x32)]       ..._MultiIdClaim_TailIsALaterTarget
[FAIL: assertion failed: 3 != 2]                       test_RetractBid_SwapAndPopReindex
[FAIL: panic: array out-of-bounds access (0x32)]       test_TierMask_DustAfterLastRetract_KeepsBitAndSupply
[FAIL: panic: array out-of-bounds access (0x32)]       test_TierMask_WalkEquivalence
```

92 passed / 6 failed under the mutation; restored byte-for-byte and re-run green.

---

## 4 — DOCS

- **GAS_DECISIONS.md `Cdp` 54,518 vs 55,019 — BOTH LABELLED.** They are different
  branches, not a transcription error: **54,518 B** is
  `feat/liquidation-gas-neutral`, **55,019 B** is this proposal branch with D4.
  Verified by `forge build --sizes` on this worktree (55,019).
- **The hand-transcribed sizes block is replaced by forge's own rows**, grepped
  verbatim out of the box, and now includes the known-red trio.
- **`_drainSlot` present tense fixed** (D15 row): it *was* O(bids in tier) before
  D15, which deleted it.
- **P3-FIXUP-PROGRESS.md's "~net zero" claim** (§5) is struck through in place
  with the measured +17,088, and the file carries a SUPERSEDED-IN-PART banner.

---

## MEASUREMENTS

### Gas — `--isolate`, `membrane-isolate-P3-D15c.json` vs `…-D15b.json`

```
rm -f snapshots/membrane.json
ATTR_SUFFIX=-isolate-P3-D15c forge test --match-path 'test/gas-audit/*' \
  --skip CuratorAprRate.t.sol --isolate -vv
cp snapshots/membrane.json gas-audit/results/membrane-isolate-P3-D15c.json
```

| scenario | D15b | D15c | Δ |
|---|--:|--:|--:|
| C0 noop / C1 ownerView | 21,191 / 4,057 | = | 0 |
| S1 timer-expiry steady | 554,489 | 554,501 | +12 |
| S1r registry-wired steady | 619,677 | 619,689 | +12 |
| S1r registry-wired fee0 | 602,886 | 602,898 | +12 |
| **S2 bandBreach steady** | **570,679** | **570,691** | **+12** |
| S2 steady fee0 | 553,888 | 553,900 | +12 |
| S2 virgin | 673,279 | 673,291 | +12 |
| **S3 3 tiers, two drained** | **768,883** | **768,919** | **+36** |
| S3b walk 30 tiers | 687,959 | 687,971 | +12 |
| S5 small position | 540,764 | 540,776 | +12 |
| S6 batch N1 | 592,391 | 592,403 | +12 |
| S6 batch N5 | 1,817,999 | 1,818,059 | +60 |
| **S6 batch N20** | **6,406,472** | **6,406,712** | **+240** |

**+12 gas per DRAW** (S3 = 3 draws, N5 = 5, N20 = 20 — the deltas scale exactly
with draw count), i.e. **+0.002% on S2**. The brief asked for these to be
UNCHANGED; they are not, and the +12 is reported rather than rounded away. It is
NOT the SSTORE class the item is about (that is the 17,088 the change removes):
the same +12 shows on the era-1 virgin draw in the unit test (181,005 →
181,017), where no fold runs at all, so it is via-IR codegen shift from the added
branch and constant — the known non-additive-size/gas trap, not new work on the
path.

The S8_* rows in `-D15c` are the position-lifecycle scenarios, owned by another
agent in this worktree; they are present because the run covers
`test/gas-audit/*` as specified, and `-D15b` predates them. No tracked
`attr-*.json` / `slots-*.jsonl` was modified.

### Size

```
$ forge build --sizes --skip CuratorAprRate.t.sol     # rows grepped out of forge's box, verbatim
| Contract                                                                           | Runtime Size (B) | Initcode Size (B) | Runtime Margin (B) | Initcode Margin (B) |
| Cdp                                                                                | 55,019           | 55,937            | -30,443            | -6,785              |
| LiqQueue                                                                           | 23,575           | 24,303            | 1,001              | 24,849              |
| LiqQueueEagerReference                                                             | 21,881           | 22,609            | 2,695              | 26,543              |
| LiquidationEngine                                                                  | 21,565           | 22,146            | 3,011              | 27,006              |
| LiquidationEscrow                                                                  | 3,057            | 3,319             | 21,519             | 45,833              |
| LtvDisco                                                                           | 46,869           | 47,794            | -22,293            | 1,358               |
| Transmuter                                                                         | 50,826           | 52,383            | -26,250            | -3,231              |
```

`LiqQueue` **23,575 B**, i.e. **+66 B** over the 23,509 B the brief expected
(the threshold branch and its constant), and **1,001 B under EIP-170**. The
build still exits 1 on the pre-existing known-red trio (Cdp / LtvDisco /
Transmuter), unchanged by this batch.

### Suites (my runs, this worktree)

| suite | result |
|---|---|
| `test/LiqQueue.t.sol` | 98 passed, 1 skipped (the `--isolate`-only gas test) |
| `test/LiqQueue.t.sol --isolate --match-test DrawAfterFold` | 1/1 |
| `test/LiqQueueDeferredDifferential.t.sol` (incl. 256-run fuzz) | 16/16 |
| `test/invariants/LiqQueueInvariants.t.sol` | 30/30 |
| `test/invariants/LqVirtualBidInvariants.t.sol` | 8/8 |
| `test/invariants/Hp50SharedPrincipalInvariants.t.sol` | 10/10 |
| `test/Hp50SharedPrincipal.t.sol` | 17/17 |
| `test/W6Stage3LqVirtualBid.t.sol` | 13/13 |
| `test/LiquidationQueueWiring.t.sol` | 3/3 |
| `test/LiquidationEngine.t.sol` | 64/64 |
| `test/LqProfile/*` | 39/39 |
| `test/gas-audit/*` (`--isolate`) | 39/39 |
| `script/DeployFullSystem.s.sol` | Script ran successfully |
| `script/DeployLiquidationCore.s.sol` | Script ran successfully |

---

## OPEN FOR THE OWNER

1. **The bidder-shortfall claim changed.** "A bidder is never paid less than the
   eager path" is FALSE; the true statement is "never by more than 486 wei
   measured / 5,000 wei asserted". Dust, but D15's acceptance case rested on the
   stronger sentence.
2. **+12 gas per draw** from the threshold branch, against −17,088 per era saved.
   Break-even is one fold per ~1,400 draws; every realistic tier folds far more
   often than that, so this is favourable everywhere except a tier that is drawn
   1,400+ times without a single bidder action.
3. **LiqQueue is 23,575 B**, 1,001 B under EIP-170 — the margin keeps shrinking
   (21,881 → 22,989 → 23,509 → 23,575).
