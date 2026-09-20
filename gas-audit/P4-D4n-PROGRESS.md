# P4 — D4-narrow: the per-liquidation oracle memo, narrowed to what is safe

> **HISTORICAL — D4 AND D4-NARROW WERE REJECTED (owner ruling B5, 2026-09-20).**
> Nothing in this file is in the tree. No price memo is merged in any form:
> `_liqMemoGate`, `_memoRead`, `_memoWrite`, `_PX_MEMO_BASE` and `_liqMemoSeq`
> do not exist in `contracts/Cdp.sol`, so EVERY `Cdp.sol:NNNN` citation below is
> DANGLING and resolves to unrelated code — read them as coordinates in the
> rejected branch (`proposal/liquidation-gas-behavioral`), never as a map of the
> current file. Every price read on the liquidation path goes to the live
> oracle, exactly as master has it. Kept as the record of WHY it was rejected
> (see `specs/CAPITAL_LOSS_SURFACE.md` §GB, "REJECTED — no row because there is
> no code"); do not re-propose a price memo without a new owner ruling.

Branch `proposal/liquidation-gas-behavioral`. This REPLACES PROPOSAL D4
(`c7e7f6d8`), which the P2 refuter rejected. `c7e7f6d8` is NOT reverted — the
narrowing is built on top of it.

Baseline for gas: `gas-audit/results/membrane-isolate-P3-D15c.json` at
`0f5e66ad`, which CONTAINS D4-as-built. The `--isolate` snapshot is ALREADY net
of EIP-3529 refunds — never subtract `__refund` from it.

---

## HEADLINE — the ≈8k bar is structurally unreachable, so D4 should be REJECTED

GAS_DECISIONS' own rule: *"If the real-adapter saving falls below ≈ 8k, the
recommendation becomes 'reject D4, keep D3'."*

**Measured: −4,808 on S7d. The design's ceiling is −7,342 even with zero
bookkeeping.** The bar cannot be met by any implementation of this spec.

Why, counted on the trace rather than argued. The original waste was **11 oracle
reads for 2 denoms** (6 `getPrice` + 5 `isPriceSafe`, 69,895 gas on S7d, 7 of
them redundant at 25,699 gas). D4-as-built removed 7 of the 11. The narrowing
spec puts **5 of those 7 permanently out of reach**:

| removed by D4-as-built | D4-narrow | why |
|---|---|---|
| `isPriceSafe(WETH)` in `positionCollateral` | **LIVE** | it IS the engine's `AssetFrozen` hard stop, read AFTER Step-1.5's external calls |
| `isPriceSafe(CDT)` in `positionCollateral` | **LIVE** | same ladder, safety axis never memoised |
| `isPriceSafe(CDT)` in the post-op assert | **LIVE** | memo closed at STEP 4.1 |
| `getPrice(CDT)` in the post-op assert | **LIVE** | STEP 6 must re-derive independently |
| `getPrice(WETH)` in the post-op assert | **LIVE** | STEP 6 must re-derive independently |
| `getPrice(WETH)` in `positionCollateral` | **memoised** | engine-authored read inside the window |
| `getPrice(CDT)` in `positionCollateral` | **memoised** | engine-authored read inside the window |

So exactly **2** reads survive as savings. On the real `Oracle` +
`ChainlinkAdapter` stack a read costs 3,655–3,693, giving a gross ceiling of
**7,342** — below 8,000 before a single gas of bookkeeping is paid.

**Trace confirmation** (`--isolate -vvvv`, inside the MEASURED `Cdp::liquidate`
frame of `test_S7d_oracleRealChainlinkAdapter_steady`):

| | oracle reads in the measured frame |
|---|---|
| no D4 (P2-D3) | 11 — 6 `getPrice` / 5 `isPriceSafe` |
| D4-as-built | 4 — 2 / 2 |
| **D4-narrow** | **9 — 4 `getPrice` / 5 `isPriceSafe`** |

---

## WHAT WAS BUILT (spec (a)–(f))

| spec | done |
|---|---|
| (a) never memoise the safety axis | `_SAFE_MEMO_BASE`, the STEP-3 stamp, the memo branches in `_isPriceSafeView` / `_requirePriceSafe` / `_creditPriceWithSource`, and the dead `unsafe = 2` encoding are all DELETED |
| (b) price memo read ONLY by engine-facing reads | `_liqMemoGate` packs `[epoch:96 \| reader:160]`; `_memoRead` returns 0 unless `msg.sender == reader` (`Cdp.sol:4905-4914`). The CDT seed in `accrueAndReadDebt` is KEPT — measured worth it (it is 1 of the 2 surviving hits) |
| (c) close the memo before STEP 6 and STEP 7 | STEP 4.1, `Cdp.sol:2133`, the instant `liquidationEngine.liquidate` returns — BEFORE the settlement readback, STEP 6 and STEP 7. The old STEP-8 close is gone |
| (d) drop the can't-hit reads from the STEP-2b resolver | `_resolvePrices` and `_reconcileCustody` carry no `_memoRead` at all |
| (e) per-call epoching | `_liqMemoSeq` unchanged; gate opened per call at STEP 0, and only when an engine is wired |
| (f) `_assertPositionSolventPostOp` reads live | restored to the pre-D4 body; its header's "LIVE oracle … deliberately INDEPENDENT" is true again |

### Memo consumers after the change — the COMPLETE list

**Reads** — 2 call sites, both `_memoRead(_PX_MEMO_BASE, …)`:
- `_creditPriceWithSource` (`Cdp.sol:5358`) — the CDT PRICE rung only; the
  `isPriceSafe` rung above it is live.
- `_resolvePricesView` (`Cdp.sol:5404`).

**Writes** — 2 call sites, both `_memoWrite(_PX_MEMO_BASE, …)`:
- `liquidate` STEP 2b (`Cdp.sol:2077`) — the resolved collateral prices.
- `accrueAndReadDebt` (`Cdp.sol:4281`) — `cdtDenom`, only on a
  `CreditPriceSource.Oracle` verdict.

**Frames in which a read can actually HIT** — only those whose `msg.sender` is
the wired engine while its `liquidate` call is in flight, i.e. exactly:
- `positionCollateral` → `_liquidationPrices` → `_resolvePricesView`
- `positionCollateral` → `_creditPriceForController` → `_creditPriceWithSource`
- `accrueAndReadDebt` → `_creditPriceWithSource` (empty on the first touch —
  this is the call that SEEDS it)

The engine's other Cdp entrypoints (`applyVenueRecall`,
`markVenueLiquidationFailed`, `getDeployedTo`, `pullFee`,
`sellCollateralViaWall`, `recordPendingBadDebt`) read no oracle price at all, so
they are unaffected. Every public view called by anyone else —
`positionCollateralValue`, `quoteFrozenAuction`, `positionCollateral` from a
non-engine caller, `creditPriceSource` — resolves LIVE.

---

## GAS — `--isolate`, `membrane-isolate-P4-D4n.json` vs `…-P3-D15c.json`

```
rm -f snapshots/membrane.json
ATTR_SUFFIX=-isolate-P4-D4n forge test --match-path 'test/gas-audit/*' \
  --skip CuratorAprRate.t.sol --isolate -vv
cp snapshots/membrane.json gas-audit/results/membrane-isolate-P4-D4n.json
```

`vs no-D4` is derived by adding back D4-as-built's own measured delta from
P2-PROGRESS (D15's items are orthogonal per scenario), because the D15c baseline
already contains D4-as-built.

| scenario | D15c (has D4) | D4-narrow | Δ vs D15c | D4-as-built vs no-D4 | **⇒ D4-narrow vs no-D4** |
|---|--:|--:|--:|--:|--:|
| **S7d real ChainlinkAdapter** | 607,487 | **624,776** | **+17,289** | −22,097 | **−4,808** |
| S7c oracle TWAP shape | 586,667 | 589,611 | +2,944 | −3,982 | −1,038 |
| S7b oracle Chainlink shape | 576,818 | 578,413 | +1,595 | −1,284 | **+311** |
| **S2 bandBreach steady** | 570,691 | 571,318 | +627 | +1,129 | **+1,756** |
| **S2 steady fee0** | 553,900 | 554,527 | +627 | +1,129 | **+1,756** |
| S1r registryWired steady | 619,689 | 620,316 | +627 | +1,129 | +1,756 |
| **S1r steady fee0** | 602,898 | 603,525 | +627 | +1,129 | **+1,756** |
| S1 timerExpiry steady | 554,501 | 555,128 | +627 | +1,129 | +1,756 |
| S2 virgin | 673,291 | 673,918 | +627 | +1,129 | +1,756 |
| S3 3 tiers / S3b walk 30 | 768,919 / 687,971 | 769,546 / 688,598 | +627 ea | +1,129 ea | +1,756 ea |
| S5 smallPosition steady | 540,776 | 539,745 | **−1,031** | +2,547 | +1,516 |
| **S6 batch N5** | 1,818,059 | 1,821,194 | +3,135 | +5,645 | **+8,780** |
| **S6 batch N20** | 6,406,712 | 6,419,252 | +12,540 | +22,580 | **+35,120** |
| S6 batch N1 | 592,403 | 593,030 | +627 | +1,129 | +1,756 |
| C0 noop / C1 ownerView | 21,191 / 4,057 | = | **0** | 0 | 0 |

**Non-liquidation lifecycle (S8) — D4-narrow is strictly BETTER than
D4-as-built**, because dropping the can't-hit reads removes the per-call TLOAD
tax D4 levied on every ordinary path:

| scenario | D15c | D4-narrow | Δ |
|---|--:|--:|--:|
| S8 borrow existing position | 356,913 | 356,243 | −670 |
| S8 open+deposit+borrow one tx | 733,966 | 733,296 | −670 |
| S8 deposit existing position | 190,817 | 190,507 | −310 |
| S8 repay partial | 343,734 | 343,444 | −290 |
| S8 router join (control) | 481,542 | 480,562 | −980 |
| S8 wrapper open+borrow | 487,399 | 486,419 | −980 |
| S8 open (deposit only) | 459,949 | 459,949 | 0 |
| S8 repay full + withdraw all | 392,841 | 392,857 | +16 |

**Crossover.** The bookkeeping is ≈2,463 gas per liquidation (down from
D4-as-built's 3,602) against 2 saved reads, so D4-narrow pays iff a redundant
oracle read costs more than ≈1,230 gas. The gas suite's stub charges 327–373 and
loses badly; the real Chainlink stack charges 3,655–3,693 and wins — but only by
4.8k, not the 8k the ruling requires.

## SIZE (`forge build --sizes --skip CuratorAprRate.t.sol`)

| contract | D4-as-built (= D15c) | D4-narrow | Δ |
|---|--:|--:|--:|
| **Cdp** | 55,019 | **54,677** | **−342** |
| LiquidationEngine | 21,565 | 21,565 | 0 |
| Debt | 7,193 | 7,193 | 0 |
| LiqQueue | 23,575 | 23,575 | 0 |

Well under the "must not exceed 55,019 B" ceiling. Build still exits 1 on the
pre-existing known-red EIP-170 trio (Cdp / LtvDisco / Transmuter).
`audit/size-baseline.txt` NOT touched.

## TESTS

D4-as-built shipped with **zero** tests (`git show c7e7f6d8 -- test/` is empty),
so there was nothing to ADAPT. Seven tests were ADDED; each fails on
`c7e7f6d8` for the reason named in its `REGRESSION IF` block.

`test/Cdp.t.sol` (+6 tests, +2 mock changes):
1. `MockLiquidationEngine` — additive `armProbe` / `_runProbe`, INERT unless
   armed, so every pre-existing test using this mock is byte-unchanged. It
   replays the real engine's Cdp-facing order (`accrueAndReadDebt` → the
   Step-1.5 external-call window → `positionCollateral`) so a test can move the
   world mid-cascade.
2. `D4nThirdPartyProbe` — new; reads the PUBLIC `positionCollateralValue` from
   inside the cascade.
3. `test_D4Narrow_PostOpAssert_NoMidCascadeMove_Passes` — control.
4. `test_D4Narrow_PostOpAssert_MidCascadeCrash_RevertsOnTheLivePrice` — a price
   that falls between STEP 2b and STEP 6 must revert `PositionUnsolventPostOp`.
   PASSES (i.e. does not revert) on D4-as-built.
5. `test_D4Narrow_BreakerTripMidCascade_IsVisibleToTheEngine` — `anyAssetFrozen`
   must be true when the breaker trips during the cascade.
6. `test_D4Narrow_BreakerTripMidCascade_FiresTheAssetFrozenHardStop` — and the
   stop must propagate out of `liquidate`.
7. `test_D4Narrow_MemoServesTheEngineOnly_ThirdPartyViewIsLive` — pins BOTH
   sides in one cascade: the engine gets the memo (the gas win is real), the
   third party gets the live price.
8. `test_D4Narrow_FreshEpochPerCall_BatchDoesNotInheritPrices` — two
   liquidations in ONE transaction; the second must re-resolve.

`test/UsdcBlacklistAuction.t.sol` (+1 test, +1 mock change):
9. `BL_Engine.armPriceMove` — additive, inert unless armed.
10. `test_D4Narrow_BlacklistAuctionQuote_UsesTheLivePrice` — STEP 7's stored
    `frozenFaceValue` must use the live price. Needs a NON-frozen custodied
    entry in the lot (the frozen denom is priced 0 at STEP 2b and so is never
    memoised), which the test makes by setting `setCustodiedDenom(ATOM, true)`.
    The `_stageMidCascadeFreeze` route was tried first and abandoned: it goes
    through `_useIssuerToken`, which is broken on this branch by the
    PRE-EXISTING `AssetTokenAlreadyWired(USDC)` defect (8 red tests).

**FULL REPO** `forge test --skip CuratorAprRate.t.sol` →
**4,242 passed / 11 failed / 3 skipped**. The 11:
- 8 × `UsdcBlacklistAuction` `AssetTokenAlreadyWired(USDC)` — documented
  pre-existing set.
- 1 × `CoverageContainmentInvariants::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`
  — documented pre-existing set.
- 1 × `LiqQueueDeferredDifferential` deviation tripwire — the OTHER agent's
  in-flight D15 work, not touched here.
- 1 × `R22AllocatorCostBasis::testFuzz_R22_LedgerBoundedOnBothSides` overflow —
  reproducible, and `test/regression/R22AllocatorCostBasis.t.sol` contains ZERO
  references to `Cdp`, `oracle` or `liquidate`, so it cannot be caused by this
  change. NOT in the previously documented 9; flagged as newly-visible.

Green and explicitly re-verified: `test/Cdp.t.sol` 133/133 ·
`test/invariants/CdpInvariants.t.sol` 27/27 · `test/LiquidationEngine.t.sol`
64/64 · `test/Oracle.t.sol` 65/65 · `test/OracleAdapters.t.sol` 19/19 ·
`test/Oracle4626Adapter.t.sol` 19/19 · `test/N1CdpThresholdToDelay.t.sol` 3/3 ·
`test/W6Stage3LqVirtualBid.t.sol` 13/13 · all `test/Stream4/*` ·
`test/gas-audit/*` 39/39 under `--isolate`.

**Deploy sims** — `script/DeployFullSystem.s.sol` and
`script/DeployLiquidationCore.s.sol` both print "Script ran successfully".

## UNRESOLVED

1. **The recommendation.** On GAS_DECISIONS' stated rule the verdict is now
   *reject D4, keep D3* — the measured −4,808 is below ≈8k and the design's
   ceiling (−7,342) is below it too. That ruling is the owner's, not mine;
   GAS_DECISIONS was not edited.
2. If D4 is dropped, `c7e7f6d8` + this commit should both be reverted together.
3. `R22AllocatorCostBasis` fuzz failure is unexplained (not this change).
4. Not measured: whether a much heavier oracle (a Pendle-PT source, several
   times a Chainlink read) would push 2 reads past 8k. It would need ≈4,000+ gas
   per read for the 2-read ceiling alone to clear the bar.
