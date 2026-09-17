# R1 — LiqQueue per-asset tier-occupancy bitmap

Branch `feat/liqqueue-tier-bitmap`, worktree `.claude/worktrees/gas-audit-liquidation`.
Base commit `3a442413`.

## Status log

- [x] Code map re-verified against HEAD (write sites + walk sites, line numbers below).
- [ ] BEFORE `forge build --sizes` (running)
- [ ] Contract edit
- [ ] Tests
- [ ] AFTER build + size
- [ ] Suite runs
- [ ] Gas re-measure
- [ ] Spec sync

## Verified line numbers at base commit

| Site | Line(s) | Action |
| --- | --- | --- |
| last state var `_lqBackstopWired` | contracts/LiqQueue.sol:610 | append masks after |
| `getSlot` (exposes `activeBids`,`waitingBidsLen`) | :1629-1652 | reuse in invariants, no new view needed |
| `submitBid` active push | :1196-1199 | set active bit |
| `submitBid` waiting push | :1204-1206 | set waiting bit |
| STEP 3 waiting walk | :1369-1372 | mask-gated |
| STEP 4 consume walk | :1410 | mask-gated only when `!vw.active` |
| `_totalBidSupply` | :2139-2143 | mask-iterated |
| `_drainSlot` pop loop / reset | :1943-1975 | clear active bit |
| `_partialDraw` | :1997+ | no change |
| `_processWaitingBids` promotion | :2107-2124 | sync waiting bit, set active bit |
| `_removeBid` | :2304-2316 | sync the popped list's bit |
| `updateQueue` maxPremium shrink/grow | :1100-1136 | no change (range mask handles it) |

## BEFORE sizes (commit 3a442413, `forge build --sizes --skip CuratorAprRate.t.sol`)

| Contract | Runtime (B) | Initcode (B) | Runtime margin | Initcode margin |
| --- | --- | --- | --- | --- |
| LiqQueue | 21,399 | 22,163 | 3,177 | 26,989 |
| LiquidationEngine | 22,205 | 22,689 | 2,371 | 26,463 |

(`EXIT=1` on the known-red EIP-170 trio — Cdp/LtvDisco/Transmuter — not an R1 regression.)

## Edits applied

- contracts/LiqQueue.sol +140 (masks, `tierMasks` view, `_rangeMask`/`_setTierBit`/`_syncTierBitAfterPop`,
  5 write sites, 3 walk sites)
- test/LiqQueue.t.sol +253 (4 unit tests + `test_TierMask_WalkEquivalence` differential + `_walkCase`)
- test/invariants/LiqQueueInvariants.t.sol +40 (3 invariants)
- specs/verbose/01-credit-core.md +30, specs/SPEC_MAP.md +2

Verified `LqProfileRegistry.sol:1484` `slotDepth = escrowedTotal + vDepth + pDepth` — confirms the
registry-wired consume walk must NOT be mask-gated.

## Running: AFTER `forge build --sizes`

## AFTER sizes

| Contract | Runtime (B) | Initcode (B) | Runtime margin | Initcode margin |
| --- | --- | --- | --- | --- |
| LiqQueue | 21,756 (+357) | 22,520 (+357) | 2,820 | 26,632 |
| LiquidationEngine | 22,205 (unchanged) | 22,689 | 2,371 | 26,463 |

Storage layout verified safe: `_lqBackstopWired` (LiqQueue.sol:610) WAS the last state variable;
both masks append after it at :647/:650. No existing slot moves.

## Running: test suites (3 parallel forge processes)
- test/LiqQueue.t.sol
- test/invariants/LiqQueueInvariants.t.sol
- LqVirtualBidInvariants + LqProfile/* + LiquidationQueueWiring + N1CdpThresholdToDelay + regression/* + LiquidationEngine

## Test results — ALL GREEN

| Suite | Result |
| --- | --- |
| test/LiqQueue.t.sol | 91 passed, 0 failed (was 86; +5 new). Includes `test_StressMega_1000Iters` and `test_StressUltra_10000Iters` with the <=600k O(1) per-call gas assertion. |
| test/invariants/LiqQueueInvariants.t.sol | 29 passed, 0 failed (was 26; +3 new) |
| test/invariants/LqVirtualBidInvariants.t.sol | 8 passed |
| test/LqProfile/* (4 suites) | 15 + 4 + 4 + 16 = 39 passed |
| test/LiquidationQueueWiring.t.sol | 3 passed |
| test/N1CdpThresholdToDelay.t.sol | 3 passed |
| test/regression/* (13 suites) | 33 passed |
| test/LiquidationEngine.t.sol | 57 passed |
| test/gas-audit/* (isolate and non-isolate) | 26 passed each |

## R1 gas table (isolate; membrane-isolate.json -> membrane-isolate-R1.json)

| scenario | before | after | delta | pct |
| --- | ---: | ---: | ---: | ---: |
| C0_noopCall | 21,191 | 21,191 | 0 | 0.00% |
| C1_ownerView | 4,057 | 4,057 | 0 | 0.00% |
| S1_timerExpiry_steady | 1,020,662 | 866,219 | -154,443 | -15.13% |
| S1r_bandBreach_registryWired_steady | 1,007,211 | 855,126 | -152,085 | -15.10% |
| S2_bandBreach_steady | 929,960 | 775,517 | -154,443 | -16.61% |
| S2_bandBreach_virgin | 1,251,244 | 1,096,801 | -154,443 | -12.34% |
| S3_bandBreach_3slots_virgin | 1,462,091 | 1,317,825 | -144,266 | -9.87% |
| S3b_bandBreach_walk30_virgin | 1,337,243 | 1,114,033 | -223,210 | -16.69% |
| S5_smallPosition_debtZeroed_steady | 898,628 | 744,185 | -154,443 | -17.19% |
| S6_batch_N1_steady | 954,472 | 800,029 | -154,443 | -16.18% |
| S6_batch_N5_steady | 2,713,716 | 2,421,501 | -292,215 | -10.77% |
| S6_batch_N20_steady | 9,310,824 | 8,501,964 | -808,860 | -8.69% |
| S7b_oracleChainlinkShape_steady | 938,500 | 784,057 | -154,443 | -16.46% |
| S7c_oracleTwapShape_steady | 951,047 | 796,604 | -154,443 | -16.24% |
| S7d_oracleRealChainlinkAdapter_steady | 989,982 | 835,539 | -154,443 | -15.60% |

## S2-steady attribution — where the 154,443 went

| label | before total | after total | delta |
| --- | ---: | ---: | ---: |
| Cdp::liquidate | 929,960 | 775,517 | -154,443 |
| LiquidationEngine::liquidate | 655,917 | 501,474 | -154,443 |
| LiqQueue::liquidate | 243,752 | 159,042 | -84,710 |
| LiqQueue::totalBidSupply (standalone view) | 82,806 | 13,073 | -69,733 |

-84,710 + -69,733 = -154,443 — the entire saving is the two LiqQueue tier walks.

## Artifacts written

- gas-audit/results/membrane-isolate-R1.json, membrane-noisolate-R1.json
- gas-audit/results/trace-{S2_bandBreach_steady,S3b_bandBreach_walk30_virgin,S1r_bandBreach_registryWired_steady}-isolate-R1.txt
- gas-audit/results/attr-*-noisolate-R1.json (side-effect of the non-isolate run; renamed off the bare
  names the harness writes so they cannot be confused with the baseline `-isolate`/`-noisolate` set)

## DONE — nothing outstanding.

---

# R1-FIX — adversarial review REFUTED the original mask invariant

Review finding (valid, reproduced): the R1 bit was defined as
`bit p set <=> slots[asset][p].bids.length > 0`, justified by
"`totalBidAmount > 0 => bids.length > 0`". That implication is FALSE.

- `_accrueBid` (LiqQueue.sol:1888) / `_calculateRemainingBid` (:1911) materialise a bid's
  live principal with a FLOORING `OZMath.mulDiv`.
- `retractBid` debits only that floored amount: `s.totalBidAmount -= retracted;` at
  **LiqQueue.sol:1326**, and `_removeBid(...)` (which pops the bid and calls
  `_syncTierBitAfterPop`) runs AFTER, at **LiqQueue.sol:1331**.
- So a full retract of a tier's LAST bid after a partial draw leaves
  `bids.length == 0` with `totalBidAmount > 0` — DUST.

Counterexample (harness config `minimumBid 1_000`, `bidThreshold 5_000_000`):
`submitBid(p=1, 1_000_000)` A; `submitBid(p=1, 1_000_000)` B; `liquidate(maxAmount=3)`
=> total 1_999_997; `retractBid(A,0)` => 999_999; `retractBid(B,0)` => **total 1,
bids.length 0**. Old naive `_totalBidSupply` counted that 1 wei; the masked version
did not.

## FIX — redefine the ACTIVE bit as an OR (exactness by construction)

`bit p set <=> slots[asset][p].bids.length > 0 || slots[asset][p].totalBidAmount > 0`

Implemented only in `_syncTierBitAfterPop`'s active arm. NOTHING zeroes `totalBidAmount`
(that would change pre-existing dust semantics — the dust is inherited by the next bid
pushed into the tier). Waiting arm unchanged (`waitingBids.length == 0`), because waiting
principal is never credited to `totalBidAmount`.

Why this is exact everywhere:
- `totalBidAmount` only becomes non-zero at the two push sites (`submitBid` active branch,
  `_processWaitingBids` promotion), which BOTH `_setTierBit` in the same statement group.
- `_drainSlot` zeroes `totalBidAmount` (LiqQueue.sol:2062) BEFORE its
  `_syncTierBitAfterPop` (:2073), so the clear it triggers is honest.
- => a CLEARED bit implies `totalBidAmount == 0`, so masked `_totalBidSupply` == naive Σ
  in every reachable state (`wantTotal`, `slotCollateral`, `totalBidSupply`,
  `escrowedBidSupply`, and the engine's `consumeCdt == 0` branch all unchanged).
- STEP-4 skip stays exact: a dust-only tier KEEPS its bit, is visited, and
  `_consumeSlotLegs` zeroes its `slotTotal` at LiqQueue.sol:2360
  (`s.bids.length == 0 ? 0 : s.totalBidAmount`) — consume == 0 exactly as before.

## R1-FIX verification — ALL GREEN

| Suite | Result |
| --- | --- |
| test/LiqQueue.t.sol | **92 passed, 0 failed** (was 91 at base R1; +1 = `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply`) |
| test/invariants/LiqQueueInvariants.t.sol | **29 passed, 0 failed** (same 29; `invariant_active_mask_matches_bids` retargeted to the OR, handler gained `retractFull` + `resizeQueue`) |
| test/invariants/LqVirtualBidInvariants.t.sol | 8 passed |
| test/LiquidationQueueWiring.t.sol | 3 passed |
| test/LiquidationEngine.t.sol | 57 passed |
| test/gas-audit/* (--isolate) | 26 passed |

### Gas — snapshots/membrane.json -> gas-audit/results/membrane-isolate-R1.json

Only ONE scenario moved vs the pre-fix R1 numbers; everything else is byte-identical.

| scenario | baseline | R1 (pre-fix) | R1-FIX | d vs R1 | d vs baseline |
| --- | ---: | ---: | ---: | ---: | ---: |
| S2_bandBreach_steady | 929,960 | 775,517 | **775,517** | 0 | -154,443 |
| S3_bandBreach_3slots_virgin | 1,462,091 | 1,317,825 | 1,318,155 | **+330** | -143,936 |
| (all 13 others) | — | — | unchanged | 0 | — |

The +330 on S3 is the ONLY cost of the fix: that scenario drains 3 slots, and the active arm of
`_syncTierBitAfterPop` now reads `s.totalBidAmount` as well as `s.bids.length`. `_drainSlot` zeroes
`totalBidAmount` immediately before the call, so it is a WARM SLOAD (~110 gas x 3 = 330).

### Sizes (read from out/LiqQueue.sol/LiqQueue.json)

| Contract | Runtime | vs pre-fix R1 | vs baseline | Margin (EIP-170) |
| --- | ---: | ---: | ---: | ---: |
| LiqQueue | **21,815** | +59 | +416 | 2,761 |
| LiquidationEngine | 22,205 | 0 | 0 | 2,371 |

### Engine seam re-checked

`LiquidationEngine.sol:1772-1774` sizes the seizure off `q.totalBidSupply(...)` and `continue`s when
`consumeCdt == 0`. With the OR definition `totalBidSupply` returns the dust (as the pre-R1 naive sum
did), so that branch is NOT taken on a dust-only queue — matching pre-R1 exactly. The pre-fix mask
would have returned 0 and taken the `continue`: that was the live divergence the fix closes.
