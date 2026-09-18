# P3 — P1 fixups + D15 deferred LiqQueue settlement

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, cut from `7911dfa5`. Tip at session
start: `9430bae6`.

Baseline for gas: `gas-audit/results/membrane-isolate-P2-D4.json` (the latest
proposal snapshot; D3+D4 applied). The `--isolate` snapshot is ALREADY net of
EIP-3529 refunds.

## Status

| item | code | build/sizes | suites | gas | deploy sims | commit |
|---|---|---|---|---|---|---|
| A (P1 fixups) | done | done | done | n/a (0) | done | `6cc99e56` |
| D15 oracle harness | done | done (21,881 B, byte-identical to LiqQueue) | done | — | — | see D15 |
| D15 LiqQueue | done | done (22,989 B, **+1,108**) | done | done | done | see below |

## D15 RESULTS

### Liquidation-side gas (`--isolate`, already net of refunds), vs `membrane-isolate-P2-D4`

| scenario | P2 (D3+D4) | P3 (D15) | delta |
|---|--:|--:|--:|
| S2 steady | 602,517 | 570,921 | **−31,596** |
| S2 steady fee0 | 585,726 | 554,130 | **−31,596** |
| S1r registry-wired fee0 | 634,675 | 603,111 | **−31,564** |
| S1 timer-expiry steady | 586,327 | 554,731 | −31,596 |
| S2 virgin | 705,117 | 673,521 | −31,596 |
| **S3 (3 tiers, two drained)** | 926,092 | **769,089** | **−157,003** |
| S3b (walk 30 tiers) | 719,101 | 687,679 | −31,422 |
| S5 small position | 572,602 | 541,006 | −31,596 |
| S6 batch N1 | 624,229 | 592,633 | −31,596 |
| S6 batch N5 | 1,850,501 | 1,819,205 | −31,296 |
| S6 batch N20 | 6,448,964 | 6,411,293 | −37,671 |

S3's EIP-3529 refund also drops 198,300 → 72,100: the eager drain earned refunds by
zeroing slots it should not have been writing in the first place. The `--isolate`
numbers above are already net of that, so −157,003 is the true saving.

### The unbounded drain, measured directly (`test_DrainWith200Bids_IsConstantGas`)

`LiqQueue.liquidate` fully draining a tier that holds **200 bids**:

| | gas |
|---|--:|
| eager reference | **1,980,152** |
| deferred | **118,774** |

and `test_DrainGas_DoesNotGrowWithBidCount`: 20 bids 118,768 vs 200 bids 100,670 —
flat (lower at 200 only because the slots are warmer). This was the liveness risk:
there is no cap on active bids per tier, so the eager drain was unbounded.

### Bidder-side gas — where the work MOVED (`test_BidderSideGas_WhereTheWorkMoved`)

Worst case: a tier carrying THREE unsettled draws, so the flush pays a cold
`epochScaleSum` write plus the product/sum/scale writes at once.

| op on a tier with pending settlement | eager | deferred | delta |
|---|--:|--:|--:|
| `submitBid` | 232,207 | 300,355 | **+68,148** |
| `retractBid` | 121,220 | 125,939 | +4,719 |
| `claimLiquidations` | 84,831 | 88,632 | +3,801 |

The `submitBid` number is the honest worst case and the main thing to weigh: the
first bidder to touch a tier after a run of liquidations pays the fold for all of
them. It is paid ONCE per pending era, by whoever acts first, not per liquidation.

### Differential result (`test/LiqQueueDeferredDifferential.t.sol`, 10/10)

Driven against `contracts/test-harness/LiqQueueEagerReference.sol` (a verbatim copy
of the pre-D15 contract, 21,881 B — byte-identical size, which is the check that
the copy is faithful).

- `testFuzz_IdenticalOpSequences`: **257 runs** x 12 ops, green.
- `test_ReportWorstDeviation`: 40 seeds x 12 ops = **720 ops**, green. MEASURED:
  - worst `|deferred − eager|` over EVERY compared quantity: **5,872 wei**
  - worst BIDDER shortfall (deferred below eager): **0** on this 40-seed
    deterministic corpus. NOT a general property — FIXUP2's 256-run fuzz found
    shortfall in BOTH directions once a retract lands mid-run: worst measured
    486 wei on retractable CDT and 30 wei on collateral received-or-owed,
    bounded by the `BIDDER_SHORTFALL_TRIPWIRE` regression gate at 5,000 wei.
    The missing wei is stranded as escrow dust, not lost.
  - tolerance bound in force: 7.21e14 wei — the measured worst is ~1.2e11x inside it.
- BIT-EQUAL in every run: whether an op reverts and with which error, the WAITING
  tier mask, and the ACTIVE tier mask.
- Within the bound: `liquidate`'s (amountSold, amountReceived), per-tier effective
  capacity, `totalBidSupply`, `escrowedBidSupply`, per-bidder retractable CDT and
  claimable collateral, and `retractBid` / `claimLiquidations` payouts.

**Why `totalBidSupply` is NOT bit-equal** (it was expected to be): `retractBid`
debits the FLOORED live principal, and that principal is exactly where the fold's
one-floor-instead-of-many shows up. From the first full retract off a drawn tier the
two `totalBidAmount`s differ by the residue the eager path strands and the deferred
path does not — the same mechanism as GAS_DECISIONS finding F2, in the deferred
path's favour. That difference then propagates into capacity and into `liquidate`'s
returns. Bounded, measured at 5,872 wei worst over 720 ops.

### TWO REAL DEFECTS THE DIFFERENTIAL CAUGHT (both fixed; neither was rounding)

1. **A dust-only tier was consuming an entire `sentAmount`.** `_consumeSlotLegs`
   gates a tier's consumable depth on `s.bids.length == 0 ? 0 : s.totalBidAmount` —
   the guard that makes GAS_DECISIONS F3's dust unconsumable. Under deferral the
   array is no longer emptied by a drain, so a tier with 767 wei of stale
   `totalBidAmount` and a dead record in its array became consumable, and the
   pro-rata split then allocated it the WHOLE `sentAmount` (measured divergence:
   9.9e19). FIX: `PremiumSlot.liveBids`, a `uint32` packed into `totalBidAmount`'s
   slot (so the consume walk now reads ONE slot where it read two), holding exactly
   what `bids.length` meant before D15. `_recordDraw` zeroes it on a full drain,
   `_consumeSlotLegs` and `_syncTierBitAfterPop` are both stated on it, and the R1
   masks are consequently bit-equal to the eager path again.
2. **`_accrueBid` resurrected retired records.** It rolled every bid's
   `epochSnapshot` forward, so a record a drain had retired became indistinguishable
   from a live one and `liveBids` underflowed on the next retract. FIX: roll the
   snapshots ONLY when the record is still in the current epoch. Safe because a
   retired record's `b.amount` is already 0, so it can never double-claim — and it
   drops one SSTORE from every retract and claim.

### Test edits, with reasons

Contract-behaviour edits (expected, they are the stated behaviour change):
- `test/LiqQueue.t.sol` `test_Liquidate_FullDrainSingleSlot`,
  `test_Liquidate_LowestPremiumFirst`, `test_ClaimLiquidations_DrainsAccrued`,
  `test_DrainSlot_PreservesPending`, `test_LQ_D_12_TwoPortionClaim_AcrossEpoch`,
  `test_LiqQueue_DoesNotDoublePull`, `test_WaitingBids_PromoteOnLiquidate` — all
  asserted `claimableCollateral == X` and/or `getBidLoc(...).exists == false` after
  a drain. The aggregate is write-never now and the record survives, so each was
  re-pointed at the bid's own `pendingCollateral` and the per-id claim. NO assertion
  about an AMOUNT, an ORDER or a TOTAL was changed: every one still asserts the
  bidder is paid exactly `1e18`.
- `test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids` — **SUPERSEDED by the owner's
  LAZY-COMPACTION ruling (D15b); the property below is no longer inverted, it is
  restored.** What follows is the D15 state, kept for the record. Its property was
  INVERTED on purpose. It asserted `bids.length == 0` after each of 100 drain cycles, i.e. the
  M1-LQ-1 unbounded-growth remediation. What M1-LQ-1 actually protected against was
  the drain's O(bids) WALK; that walk is now gone from every path, so array length
  is no longer a gas vector — it is storage the submitter already paid for. The test
  now asserts the property that replaced it: the drain's gas does not track the
  array length, and the same total collateral is still owed (per-bid instead of
  aggregated). **This is a real trade and it is the owner's call** — see the
  disclosure list below.
- `test_TierMask_DrainClears_PartialDrawKeeps`, `test_TierMask_ShrinkMaxPremium_*` —
  `getSlot`'s 6th return is now the RAW array length (it counts dead records), so
  those `nb == 0` assertions became `nb == 1` plus a new `liveBidCount == 0`. The
  MASK assertions were restored to their original values by the `liveBids` fix.

Semantics-only edits (the property is unchanged, the reader moved):
- `test/LiqQueue.t.sol` `_expectActiveBit` and `test_TierMask_WalkEquivalence`, and
  `test/invariants/LiqQueueInvariants.t.sol` `invariant_active_mask_matches_bids` —
  the bid half of the mask's OR predicate now reads `liveBidCount` instead of
  `getSlot`'s raw length, plus a NEW assertion that the raw length covers the live
  set (so `liveBids` drifting above the array would still fail).

FULL REPO: `forge test --skip CuratorAprRate.t.sol` → **4,187 passed, 9 failed,
3 skipped** across 153 suites. The 9 are the documented PRE-EXISTING set, identical
to the one N1, N2, N3, P1 and P2 each re-verified: 8 x `UsdcBlacklistAuction`
`AssetTokenAlreadyWired(USDC)` + 1 x
`CoverageContainmentInvariants::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`.
Neither file references LiqQueue.

Untouched and green without edits: `test/invariants/LqVirtualBidInvariants.t.sol`
(8/8), `test/invariants/Hp50SharedPrincipalInvariants.t.sol` (10/10),
`test/Hp50SharedPrincipal.t.sol` (17/17), `test/W6Stage3LqVirtualBid.t.sol` (13/13),
`test/LiquidationQueueWiring.t.sol` (3/3), `test/LiquidationEngine.t.sol` (64/64),
`test/N1CdpThresholdToDelay.t.sol` (3/3), `test/LqProfile/*` (39/39),
`test/regression/*` (19/19), `test/gas-audit/*` (30/30). The 1k/10k stress regimes
and the `< 600k` O(1) gas bound in `test/LiqQueue.t.sol` pass unchanged.

### SIZE — RESTATED AGAINST EIP-170 (the 22,300 B "budget" was not LiqQueue's)

`LiqQueue` 21,881 → **22,989 B (+1,108)** at D15, → **23,509 B** after the D15b
fixup. The "689 B OVER budget" framing measured it against **22,300 B, which was
the LiquidationEngine's budget**. The only hard ceiling is EIP-170's 24,576 B and
LiqQueue is **1,067 B under it** (initcode 24,237 B, 24,915 B under the 49,152 B
initcode limit). It is deployable; `scripts/check-sizes.sh` fails it only on the
BASELINE rule, not the limit. Measured 2026-09-17:

```
$ forge build --sizes --skip CuratorAprRate.t.sol
| Contract               | Runtime Size (B) | Initcode Size (B) | Runtime Margin (B) | Initcode Margin (B) |
| LiqQueue               | 23,509           | 24,237            | 1,067              | 24,915              |
| LiqQueueEagerReference | 21,881           | 22,609            | 2,695              | 26,543              |
| LiquidationEngine      | 21,565           | 22,146            | 3,011              | 27,006              |
| LiquidationEscrow      |  3,057           |  3,319            | 21,519             | 45,833              |
```

The known-red EIP-170 trio (Cdp 55,019 / LtvDisco 46,869 / Transmuter 50,826) is
untouched by D15 and by the fixup.
Identified levers, none measured: delete the now write-never `claimableCollateral`
mapping + getter + its `claimLiquidations` branch (ABI removal, several test
readers); drop `SlotView.keyEpoch`/`keyScale`; fold `_sumAt` into its one hot
caller. Per the measured lesson in GAS_DECISIONS, size deltas here are NOT additive
— these must be selected and measured as a configuration, which did not fit this
session.

### Environment note for whoever picks this up

`forge build` on this worktree is a ~45–60 minute cold cycle and the Data volume
sits at 1.8–2.4 GiB free, so budget ONE build per iteration and write the whole
change before compiling. Adding
`contracts/test-harness/LiqQueueEagerReference.sol` (a second 21,881 B contract)
made it worse; it is the price of having a real equivalence oracle.

## PART A — P1 refuter fixups (one commit)

1. **`LiquidationEngine` constructor cap guard.** `contracts/LiquidationEngine.sol`
   constructor now checks `MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE` and
   `DEBT_MINIMUM` against `type(uint96).max` before the narrowing casts, the same
   `ConfigValueAboveCap` check `setResidualDustValue` / `setLiqDebtMinimum` use.
   Both constants are compile-time (1e18 / 100e18), so solc folds the comparisons
   away — expected size delta 0, expected gas delta 0.
2. **Seed corpus `CDP-C-6` re-anchored.** `audit/seed-corpus/manifest.jsonl`:
   anchor `// [STEP 4: stage the propagation, call engine]` (deleted by D2) →
   `// [STEP 4.5: F1 — settle from the engine's reported result.` (exists exactly
   once in `contracts/Cdp.sol`). Mutation re-pointed from the deleted
   `repayPropagation` write to the STEP 4.5 result handling
   (`_applyPartialLiquidation` / `_closePositionFully`). `validation` flipped from
   `pending` to `confirmed` — the debt/ledger update IS CDP-side. Schema, rubric,
   severity and class unchanged.
3. **D1 leftovers deleted.** `contracts/invariants/LiquidationEngineInvariants.sol`:
   `inv_stats_capped` + `Config.stats_cap` + the classification comment line.
   `test/invariants/LiquidationEngineInvariants.t.sol`: the three
   `test_inv_stats_capped_*` literal-fed unit tests and the `c.stats_cap = 500`
   line in `_liveConfig`.
   **LEFT IN PLACE, with reason:** `contracts/invariants/Invariants.sol:72`
   `InvariantId.LE_stats_capped`. It is an enum entry in the global ID registry
   with zero callers anywhere in `contracts/ test/ script/ tools/ scripts/`;
   deleting it renumbers every subsequent `InvariantId`, which is a
   cross-organ change unrelated to D1. `specs/SPEC_MAP.md`'s `LE.inv_stats_capped`
   row maps Quint→Rust (both still have it) and is likewise untouched.
   Docs synced: `test/invariants/README.md` (divergence note),
   `specs/verbose/01-credit-core.md` (invariant table row + participates-in list
   + the PORT DIVERGENCE paragraph).

Result: `forge build --sizes` LiquidationEngine **21,565 B** (identical to the
D3/D4 value in P2-PROGRESS line 313 — the two constant comparisons fold away, as
predicted). LiqQueue 21,881 B untouched. LiquidationEngine.t.sol 64/64,
invariants/LiquidationEngineInvariants 25/25, gas-audit 30/30, both deploy sims
"Script ran successfully". Commit `6cc99e56`.

## PART B — D15 deferred LiqQueue settlement

### The design that was built

**`totalBidAmount` stays EAGER.** This is the load-bearing decision and it is
not what the brief assumed. Deferring the tier's escrowed depth would have
forced every reader of effective capacity — `_totalBidSupply`'s masked walk,
`totalBidSupply()`, `escrowedBidSupply()`, `_consumeSlotLegs`' `slotTotal`, the
drain test `nPart == slotTotal`, `_processWaitingBids`' `capacityAvailable`,
`retractBid`'s debit — to load and subtract the pending counters, which costs a
cold SLOAD per occupied tier on the very walk the proposal is trying to make
cheap. Debiting `totalBidAmount` on the liquidation path is ONE SSTORE the eager
path already paid, and it makes every one of those call sites byte-identical.

What is deferred is the INDEX work: `sumSnapshot`, `productSnapshot`,
`currentEpoch`, `currentScale` and `epochScaleSum[...]`.

**Storage.** `PremiumSlot` gains two packed slots:
`{uint128 cumCdt, uint128 cumColl}` (written by the liquidation path) and
`{uint128 setCdt, uint128 setColl}` (written by the flush); `pending = cum −
settled`. Cumulative rather than zero-on-flush so the liquidation path's SSTORE
is always non-zero→non-zero (2.9–5k) instead of alternating with a
zero→non-zero 20k. `_recordDraw` reverts `CumulativeDrawOverflow` rather than
truncating; 2^128 wei is 3.4e20 tokens at 18 dp, cumulative over one tier's
lifetime.

**`pre`, the pre-draw depth, is recoverable** as `totalBidAmount + pendCdt` — no
third counter.

**A full drain is `totalBidAmount == 0` with pending > 0.** The fold then does
what `_drainSlot` did MINUS the loop: `S += K·P/T`, write
`epochScaleSum[(closing epoch, closing scale)]`, reset `P = 1e18`, `S = 0`,
`epoch += 1`, `scale = 0`. The bid records stay as dead old-epoch entries;
`_calculateRemainingBid` already returns 0 on an epoch mismatch and
`_calculateLiquidatedCollateral` already reconstructs a cross-epoch share from
that one `epochScaleSum` entry, so a dead bid reads back as worth zero principal
and exactly the collateral the eager aggregate credited. It is popped when its
owner next acts.

**Flush sites:** `submitBid`, `retractBid`, `claimLiquidations` (per bid's tier,
idempotent) and waiting-bid promotion inside `liquidate` (lazily, on the first
actual promotion, so a tier whose waiting bids all stay put pays nothing).

**Views fold on read** through `_slotView` → a `SlotView` memory struct that
`_calculateRemainingBid`, `_calculateLiquidatedCollateral`, `_accrueBid`,
`getSlot`, `getActiveBidLive` and `pendingCollateral` all consume. `_foldPending`
is `_slotView` plus the writes, so there is exactly ONE copy of the fold math.

### Hard parts, and how each was handled

1. **More than one scale bump in one aggregated fold.** Handled by a GUARD, not
   a loop. `_recordDraw` asks, before recording, whether the aggregate INCLUDING
   this draw would push the product below `SCALE_FACTOR`; if so it flushes the
   earlier pending first (which by induction never bumps), records, and flushes
   again — so the bump lands on exactly the draw the eager path bumped on, with
   the eager single-bump-and-clamp code. The invariant maintained is: *the
   pending set never contains a combination whose aggregate fold bumps the
   scale.* A bump is only reachable at all when a draw leaves under ~1e-9 of a
   tier, so the guard costs one `mulDiv` and one extra SLOAD, and only when
   pending is already non-empty. Without it the two sides can land on different
   (product, scale) REPRESENTATIONS of the same real product, which is harmless
   for value but moves the `scaleDiff >= 2 → 0` wipe boundary — a behaviour
   difference, not a rounding one.
2. **Pending-drained tier receives a new bid.** `submitBid` flushes first, so the
   epoch bump happens before the push and the new bid starts in the new epoch.
3. **`retractBid`'s `totalBidAmount -= retracted` and the dust semantics.**
   Untouched: the flush runs before the bid-set change and `totalBidAmount` is
   already effective, so `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply`
   holds unchanged.
4. **Views report post-fold values.** `getSlot`, `getActiveBidLive`,
   `pendingCollateral` all go through `_slotView`.
5. **Size** — measured below.
6. **Batch liquidations.** Repeated draws on one tier in one tx accumulate into
   `cumCdt`/`cumColl` (warm SSTOREs after the first) and debit `totalBidAmount`
   each time; the guard re-evaluates per draw.

### Exactness argument

Within a tier consumption is pro-rata, so while the bid set is fixed, sequential
draws (c1,k1),(c2,k2) compose into the aggregate:
`S + k1·P/T + k2·(P·(T−c1)/T)/(T−c1) = S + (k1+k2)·P/T`,
`P·(T−c1)/T · (T−c1−c2)/(T−c1) = P·(T−c1−c2)/T`, `T − c1 − c2`.
Every bidder's `d·(T−ΣC)/T` and `d·ΣK/T` follow. The only differences are
wei-level: the fold floors once where the eager path floored per draw. `mulDiv`'s
floor is superadditive (`floor(a)+floor(b) ≤ floor(a+b)`) and the eager product
chain compounds its own flooring, so **for a run of draws with a FIXED bid
set** the deferred side is never below the eager side for a bidder, and never
above what the tier received (ΔS is itself floored, so `Σ_i d_i·ΔS/P = ΔS·T/P
≤ K`). A RETRACT in the middle of such a run breaks the fixed-bid-set premise
(`retractBid` debits the FLOORED live principal, reseeding the two chains
differently), so the direction is NOT a property once that happens — MEASURED
worst case (256-run fuzz): 486 wei on retractable CDT, 30 wei on collateral
received-or-owed, either direction, bounded by the 5,000-wei
`BIDDER_SHORTFALL_TRIPWIRE` regression gate; the missing wei is stranded as
escrow dust, not lost.

### Divergences that are NOT rounding (for the ruling)

- **`DrainedClaimAccrued` is never emitted** and `claimableCollateral` is never
  written. The collateral lands on the bid's own `pendingLiquidatedCollateral`
  instead of the per-bidder aggregate. The mapping and its public getter are
  kept for ABI stability but are write-never on a fresh deploy.
- **`claimLiquidations(asset, [])` no longer works for a drained bidder** — with
  no aggregate to drain it reverts `ZeroAmount`. They must pass their bid ids
  (which still resolve, because the record survives).
- **`retractBid` on a drained bid succeeds with `retracted == 0`** and pops the
  dead record, where the eager path reverted `BidNotFound`.
- **`SlotDrained` is emitted at FLUSH time**, not inside `liquidate`.
- **The tier masks are BIT-EQUAL** to the eager path. The first cut did leave a
  drained tier's bit set (an over-approximation); the `liveBids` fix below made it
  exact again — `_recordDraw` retires the live set and clears the bit at exactly
  the point `_drainSlot` used to. `invariant_active_mask_matches_bids` is restated
  on `liveBidCount` rather than `getSlot`'s raw length, but its MEANING is
  unchanged.
- **`getSlot(...).activeBids` is now the RAW `bids[]` length** and counts dead
  records until their owners act. The live count is the new view
  `liveBidCount(asset, premium)`; everything load-bearing (the consume walk, the
  R1 masks, the invariant) is stated on that.
- **M1-LQ-1 note:** the unbounded-growth remediation was the drain's bid walk.
  That walk is gone from EVERY path, so array growth is no longer a gas-DoS
  vector; it is now only storage the attacker paid for at `submitBid`.
  **D15b:** the owner ruled LAZY COMPACTION on claim/retract, so the M1-LQ-1
  BOUND is back as well: after a drain cycle in which every owner settles,
  `bids.length == liveBids`. See gas-audit/P3-FIXUP-PROGRESS.md.


## D15b — REFUTER FIXUPS

The adversarial review found the MECHANISM sound and the EVIDENCE vacuous. The
five items, what changed and what it measured, are in
**`gas-audit/P3-FIXUP-PROGRESS.md`**. Headline: the liquidation path is
UNCHANGED to slightly cheaper (S2 steady 570,921 -> 570,679, S3 769,089 ->
768,883, batch N20 6,411,293 -> 6,406,472), the bidder side got CHEAPER
(submitBid worst +68,148 -> +48,260 over eager), and the differential's two
headline numbers are now ASSERTED against a bound derived by counting floors
(448,641,864 wei) instead of a 7.21e14-wei blanket.
Snapshot: `gas-audit/results/membrane-isolate-P3-D15b.json`.
