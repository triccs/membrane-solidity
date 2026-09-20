# P3 FIXUP — D15 refuter items

> **SUPERSEDED IN PART, 2026-09-18.** A second adversarial review found item 2's
> zero-at-fold a +17,088-per-era regression on the liquidation path, the
> differential's floor count and amplification bound unsound, and its
> `worstBidderShortfall == 0` claim REFUTED once asserted per-op. Corrections
> and the replacement measurements are in **gas-audit/P3-FIXUP2-PROGRESS.md**;
> the sections below are kept as the record of what the FIRST batch did, with
> in-place correction notes where a claim is now known to be false.

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`. D15 itself is `0d2537e5`; this file
tracks the five fixup items raised by the adversarial review, which found the
MECHANISM sound (fold math, split-fold guard, ordering, bidder safety) and the
EVIDENCE vacuous.

Baseline to beat: `gas-audit/results/membrane-isolate-P3-D15.json`
(S2 steady 570,921; S3 769,089; batch N20 6,411,293).

## Status

| item | code | build | suites | gas | commit |
|---|---|---|---|---|---|
| 1 lazy compaction (OWNER RULING) | done | done | done | done | |
| 2 zero the cumulative counters | done | done | done | done | |
| 3 differential evidence | done | done | 16/16 | n/a | |
| 4 size + docs | done | done (23,509 B) | n/a | n/a | |
| 5 re-measure | done | done | done | `-isolate-P3-D15b` | |

## 1 — LAZY COMPACTION (owner: "Do the lazy compaction on claim/retract")

`retractBid` ALREADY compacted, by construction rather than by design: for a
dead record `_accrueBid` pays its collateral and sets `b.amount = 0`, so STEP 2
computes `retracted == 0`, STEP 4 reaches `b.amount == 0` and swap-pops through
`_removeBid` with `liveMember == false` (so `liveBids` is untouched). The change
there is the RULING, written down: it returns **0 CDT**, not a revert — a revert
would strand the record in `bids[]` forever with no way for the owner to reclaim
the storage, and `BidNotFound` is a false statement about a record that
demonstrably exists. The collateral pay-out is what makes the 0 honest.

`claimLiquidations` is the NEW code: after `_foldPending` + `_accrueBid`, a
record whose `epochSnapshot != s.currentEpoch` is swap-popped through
`_removeBid`. `_accrueBid` deliberately does not roll a retired record's
`epochSnapshot`, which is what makes the test decidable; and it has just credited
the last collateral the record can ever be owed (`b.amount` is 0 afterwards), so
popping it loses nothing. `liveBids` is NOT decremented — `_recordDraw` counted
the record out of the live set at drain time. `_removeBid` re-keys the moved
tail, and every later iteration of the claim loop re-reads `bidIndex` from
storage, so it sees the fix-up.

RESTORED PROPERTY: after a drain cycle in which every owner settles,
`bids.length == liveBids`. That is the M1-LQ-1 bound D15's first cut traded away
(`test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids` had been INVERTED to assert
one dead record per cycle).

## 2 — `CumulativeDrawOverflow` cliff

`_foldPending` now ZEROES `cumCdt/cumColl/setCdt/setColl` instead of advancing
the settled prefix. They are only read as the difference `cum - set`, so
`pending == 0` is preserved exactly.

WHY IT MATTERED: `cumCdt` was already bounded per drain cycle (a tier's depth can
never exceed `bidThreshold + minimumBid`, so ~3.4e14 drain cycles would be needed
to cross 2^128). `cumColl` is the caller's `sentAmount`, which nothing in the
contract bounds — a tier's LIFETIME collateral could cross 2^128 and then revert
`CumulativeDrawOverflow` on every later liquidation into it. Bricked.

PRICE: the first draw after a fold pays a zero->non-zero SSTORE (20k) on the
`cum` slot instead of a non-zero->non-zero one (2.9k), earning the matching 4,800
refund at fold time. The overflow check stays as belt and braces (a single
unfolded run is still only bounded by the caller).

## 3 — Differential evidence

- **Headline numbers ASSERTED**, not logged: `worstBidderShortfall == 0` and
  `worstDeviation <= _tol()`, plus a documented regression tripwire.
- **`_tol()` derived by counting floors.** The old bound was
  `(drawCount + 1) * 1e12` with `drawCount += 6` per liquidation — ~1e15 wei of
  slack against a measured worst of 5,872. The new one counts FOUR floors per
  (liquidation x tier) — the sum step, the product step, and the two accrual
  floors — and MEASURES the amplification `d / P_snap` from `maxSubmit` and
  `minProduct` (the smallest product any tier actually held) instead of assuming
  the theoretical `SCALE_FACTOR` floor.
- **Conservation is no longer vacuous.** `_wire` pre-minted 1e30 of collateral to
  the queue, so every payout was covered whatever it was. Collateral now enters
  ONLY through `_preSend` + `liquidate` (the engine's Step 3); a reverted
  `liquidate` un-does its pre-send. Assertions are two-sided: per side,
  `queue holds 0 at rest`, `owed <= escrow balance` (custody) and
  `paid + owed <= delivered` (never overpays in aggregate); across sides, a
  bidder's CUMULATIVE `received + owed` is compared, so an under-payment cannot
  hide behind a payout that already happened.
- **`claimLiquidations` is in revert parity.** `_claim`/`_claimOn` used to call
  each side separately inside a `try/catch` returning 0, which excluded the whole
  function from success/revert parity. It is now driven through `_both` on the
  ids BOTH sides hold. The two genuine divergences are asserted explicitly
  instead of swallowed: the empty-array claim
  (`test_EmptyArrayClaim_IsTheDocumentedDivergence`) and the deferred-only dead
  records (swept, paid, and asserted to compact).
- **`test_MultiTier_WithWaitingPromotion` actually promotes now.** It submitted
  100e18 against a `BID_THRESHOLD` of 1e24 and never created a waiting bid. A bid
  only WAITS when `total + amount >= bidThreshold + minimumBid`, and only STAYS
  waiting while `total > bidThreshold` (promotion fires on `total <= bidThreshold`
  at the head of every walk), so the tier is now loaded to `threshold + 500`
  first.
- **New deterministic sequences**: two full drains e -> e+1 -> e+2 with the claim
  only at the end, and a scale-bump sequence that asserts `scale >= 2` was
  actually reached (the `scaleDiff >= 2` wipe branch).
- 256-run fuzz kept.

## 4 — Size + docs

- **SIZE RESTATED AGAINST EIP-170.** The D15 line ("689 B OVER budget") measured
  LiqQueue against **22,300 B, which was the LiquidationEngine's budget**. The
  only hard ceiling is EIP-170's 24,576 B. Measured 2026-09-17:

```
$ forge build --sizes --skip CuratorAprRate.t.sol
| Contract               | Runtime Size (B) | Initcode Size (B) | Runtime Margin (B) | Initcode Margin (B) |
| LiqQueue               | 23,509           | 24,237            | 1,067              | 24,915              |
| LiqQueueEagerReference | 21,881           | 22,609            | 2,695              | 26,543              |
| LiquidationEngine      | 21,565           | 22,146            | 3,011              | 27,006              |
| LiquidationEscrow      |  3,057           |  3,319            | 21,519             | 45,833              |
```

  21,881 -> 22,989 (D15, +1,108) -> **23,509 B** (this fixup, +520), i.e.
  **1,067 B under EIP-170** and 24,915 B under the initcode limit. Deployable;
  `scripts/check-sizes.sh` flags it on the BASELINE rule, not the limit. The
  known-red trio (Cdp 55,019 / LtvDisco 46,869 / Transmuter 50,826) is untouched.
- Stale comments fixed in `contracts/LiqQueue.sol`: the consume-walk note that
  cited `s.bids.length == 0` at a dead line number, the `_foldPending` note that
  claimed a pending-drained tier KEEPS its active bit (it clears it —
  `_syncTierBitAfterPop` is stated on `liveBids`), the `_totalBidSupply` /
  `tierMasks` NatSpec that still defined the bit on `bids.length`, and five
  `_drainSlot`-as-present-tense references.
- `specs/verbose/01-credit-core.md` retractBid section gained the dead-record
  behaviour and the compaction.
- Quint/Rust note CORRECTED (both refuter claims VERIFIED): `liq_queue.qnt`
  declares `epoch_scale_sum` at `:96`, initialises it empty at `:102` and only
  ever carries it forward as a frame condition (`:294, :339, :352, :447, :480,
  :525, :543, :676`) — it never writes the map, so Quint does not model the
  Liquity index and is NOT a second site to change. `bid.rs`
  `execute_pool_liquidation` closes at `:684` (`:680` is the `new_product` arm of
  a ternary); the `591-680` citations are now `591-684`.
- `scripts/selector-conformance.json`: the three interfaces D15's eager-reference
  harness declares (`ILiquidationEscrowRef`, `ILqTransmuterDrawRef`,
  `ILqVirtualDepthRef`) were unclassified, which made the gate red. Classified
  against the same implementers as their originals.

## NEGATIVE CONTROL — both fixes are load-bearing, measured not argued

With the two code hunks temporarily reverted (`_foldPending`'s zeroing and
`claimLiquidations`' compaction branch) and nothing else changed:

```
[FAIL: CumulativeDrawOverflow()] test_LiqQueue_D15_CumulativeDrawsBeyond2Pow128_DoNotOverflow()
[FAIL: D15 compaction: bids.length == liveBids: 1 != 0] test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids()
[FAIL: one record gone: 3 != 2] test_LiqQueue_D15_Compaction_ClaimPopsDeadRecords_AndReindexes()
```

So the 2^128 cliff was REACHABLE (not a theoretical concern) and the restored
array bound depends on the claim-side compaction. Code restored byte-for-byte
afterwards and the suite re-run green (97/97).

## 5 — RE-MEASURE

`ATTR_SUFFIX=-isolate-P3-D15b forge test --match-path 'test/gas-audit/*' --skip
CuratorAprRate.t.sol --isolate` -> `gas-audit/results/membrane-isolate-P3-D15b.json`.
`--isolate` numbers are already net of EIP-3529 refunds.

| scenario | P2 (D3+D4) | P3 (D15) | P3 (D15b) | d vs D15 | d vs P2 |
|---|--:|--:|--:|--:|--:|
| S1 timer-expiry steady | 586,327 | 554,731 | 554,489 | -242 | -31,838 |
| S1r registry-wired steady | 651,466 | 619,902 | 619,677 | -225 | -31,789 |
| S1r registry-wired fee0 | 634,675 | 603,111 | 602,886 | -225 | -31,789 |
| **S2 bandBreach steady** | 602,517 | **570,921** | **570,679** | **-242** | **-31,838** |
| S2 steady fee0 | 585,726 | 554,130 | 553,888 | -242 | -31,838 |
| S2 virgin | 705,117 | 673,521 | 673,279 | -242 | -31,838 |
| **S3 3 tiers, two drained** | 926,092 | **769,089** | **768,883** | **-206** | **-157,209** |
| S3b walk 30 tiers | 719,101 | 687,679 | 687,959 | **+280** | -31,142 |
| S5 small position | 572,602 | 541,006 | 540,764 | -242 | -31,838 |
| S6 batch N1 | 624,229 | 592,633 | 592,391 | -242 | -31,838 |
| S6 batch N5 | 1,850,501 | 1,819,205 | 1,817,999 | -1,206 | -32,502 |
| **S6 batch N20** | 6,448,964 | **6,411,293** | **6,406,472** | **-4,821** | **-42,492** |
| C0 noop / C1 ownerView | 21,191 / 4,057 | = | = | 0 | 0 |

**COMPACTION DOES NOT COST THE LIQUIDATION PATH ANYTHING** — it only runs in
`claimLiquidations` / `retractBid`. Every liquidation scenario is within +-0.05%
of D15, and 11 of 12 moved DOWN. The single regression is S3b (+280, 0.04%).

**CORRECTED 2026-09-18 — the "~net zero" claim below was WRONG, and the
threshold branch it dismissed is what shipped (`a933abd7`).**

~~The counter-zeroing (item 2) moved gas the OTHER way from what its design note
feared, and the net is favourable.~~ Under D15 the FOLD paid a zero->non-zero
20k SSTORE on the `set*` slot and the liquidation paid a warm 2.9k on `cum*`.
Zeroing swaps those: the fold pays 2.9k (and earns the 4,800 refund) and the
FIRST draw after a fold pays 20k. In the gas-audit scenarios no tier has been
folded before the measured liquidation, so the liquidation side looked
unchanged and the saving looked like a pure bidder-side win.

**It is not net zero: it is +17,088 per era ON THE LIQUIDATION PATH.** Zeroing
cycles the `cum` slot 0 -> non-zero -> 0 FOREVER, so the first draw of EVERY era
pays the 20k, not once. The bidder's 4,800 refund does not offset a repeating
20k on the other side, and the gas scenarios are all era-1 blind, which is why
nothing here measured it. MEASURED under `--isolate`
(`test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold`):

| second draw on a tier | zero-at-fold | threshold reset |
|---|--:|--:|
| after a bidder FOLD | 146,805 | **129,717** |
| with NO fold between | 132,115 | 132,127 |

So the threshold branch — "more code, same safety, NOT built or measured" — was
built, measured and shipped as `CUM_RESET_THRESHOLD = 2^127`. See
gas-audit/P3-FIXUP2-PROGRESS.md.

### Bidder side, vs the D15 numbers (`test_BidderSideGas_WhereTheWorkMoved`)

| op on a tier with pending settlement | eager | D15 | D15b | d vs D15 |
|---|--:|--:|--:|--:|
| `submitBid` | 232,207 | 300,355 | **280,467** | **-19,888** |
| `retractBid` | 121,220 | 125,939 | 125,944 | +5 |
| `claimLiquidations` | 84,831 | 88,632 | 88,929 | +297 |

200-bid tier drain: eager 1,972,851, deferred **111,515** (D15: 118,774).
`test_DrainGas_DoesNotGrowWithBidCount`: 20 bids 111,509 vs 200 bids 100,710.

### What compaction itself costs (`test_CompactionGas_DeadVsLiveRecord`, NEW)

Gross `gasleft()` deltas inside one transaction, so NOT net of refunds (unlike
the `--isolate` table above):

| | gas |
|---|--:|
| `claimLiquidations` on a DEAD record (compaction fires) | 142,395 |
| `claimLiquidations` on a LIVE record (no compaction) | 111,729 |
| `retractBid` on a DEAD record (compaction fires) | 68,593 |
| `retractBid` on a LIVE record (no compaction) | 75,013 |

The dead-record RETRACT is CHEAPER than the live one (it moves no CDT and the
swap-pop clears slots). The dead-record CLAIM is dearer, but most of that gap is
the cross-epoch `_calculateLiquidatedCollateral` path (two `epochScaleSum`
lookups) that a same-epoch record short-circuits, not the pop. The cost of the
compaction CHECK on the untouched live path is the +297 / +5 in the table above.

### Differential (`test/LiqQueueDeferredDifferential.t.sol`, 16/16)

```
D15 differential: liquidations driven  : 120
D15 differential: worst |deferred-eager| (wei): 15259
D15 differential: documented divergences: 131
D15 differential: worst BIDDER shortfall (wei): 0
D15 differential: derived bound (wei): 448641864
D15 differential: measured amplification d/P: 154491
```

ASSERTED, not logged: `worstBidderShortfall == 0`; `worstDeviation <= _tol()`
(448,641,864, down from 7.21e14 — a 1.6-million-fold tightening); and a separate
regression tripwire at 50,000 wei against the measured 15,259. 257-run fuzz kept.

### Suites (my runs, this worktree)

| suite | result |
|---|---|
| `test/LiqQueueDeferredDifferential.t.sol` | 16/16 |
| `test/LiqQueue.t.sol` | 97/97 |
| `test/invariants/LiqQueueInvariants.t.sol` | 30/30 |
| `test/invariants/LqVirtualBidInvariants.t.sol` | 8/8 |
| `test/invariants/Hp50SharedPrincipalInvariants.t.sol` | 10/10 |
| `test/Hp50SharedPrincipal.t.sol` | 17/17 |
| `test/W6Stage3LqVirtualBid.t.sol` | 13/13 |
| `test/LiquidationQueueWiring.t.sol` | 3/3 |
| `test/LiquidationEngine.t.sol` | 64/64 |
| `test/LqProfile/*` | 39/39 |
| `test/gas-audit/*` | 30/30 |
| `script/DeployFullSystem.s.sol` | ran successfully |
| `script/DeployLiquidationCore.s.sol` | ran successfully |
| `scripts/check-selector-conformance.py` | exit 0 |
