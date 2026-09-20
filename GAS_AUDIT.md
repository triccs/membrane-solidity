# GAS_AUDIT — Membrane per-position liquidation vs Morpho Blue `liquidate`

**Date:** 2026-09-15 · **Branch:** `test/liquidation-gas-audit` (cut from `master` @ `3203e8f5`) · **Forge:** 1.5.1-stable
**Morpho Blue:** `lib/morpho-blue` @ `55d2d99` (tag `v1.0.0`, mainnet release), compiled with its own settings (solc 0.8.19, via-IR, `optimizer_runs = 999999`, EVM `paris`) under `[profile.morpho]`.
**Membrane:** default profile (solc 0.8.28, via-IR, `optimizer_runs = 200`, EVM `prague`) — the settings the protocol will deploy with (runs are pinned low by EIP-170 pressure on `Cdp`).
**Morpho IRM:** `lib/morpho-blue-irm` @ `0717a37` (real `AdaptiveCurveIrm`, used in the `adaptiveIrm` scenario).

Everything below is **measured** (`vm.snapshotGasLastCall` + `vm.lastCallGas().gasRefunded`, `--isolate`, `-vvvv` traces, `vm.startStateDiffRecording`). Estimates are labelled *est.* Reproduction commands are in §7.

---

## 0. Headline

| | Membrane (steady state, cold, production queue depth 30) | Morpho Blue (cold) | ratio |
|---|---|---|---|
| Partial liquidation, single collateral, band breach, queue fills from 1 tier | **929,960** | **107,433** (mock IRM) / **116,528** (real AdaptiveCurveIrm) | 8.7× / 8.0× |
| Same, identical Chainlink-shaped mock oracle on both sides | 938,500 | 112,877 | 8.3× |
| Membrane's real `Oracle.sol` + `ChainlinkAdapter` (11 reads) vs Morpho's Chainlink-shaped mock (1 read) | 989,982 | 112,877 | 8.8× |
| Batch marginal cost per extra position (external loop, N5→N20) | **439,807** | **27,892** | 15.8× |

Numbers are `--isolate` transaction gas: net of EIP-3529 refunds (evidence: a batch root frame shows self-gas below its children by exactly the recorded refund, and M5b < M5 despite extra work), **including** the 21,000 intrinsic + calldata (control `C0_noopCall` = 21,191 / 21,169 on the two sides), so both sides carry the same fixed ~22k.

Where the 930k goes (S2 steady, trace frames, isolate):

```
Cdp::liquidate                       929,960   self 178,380   ← position accrual + segment pops, propagation slots, stats counter, guards, 3 events
├─ SystemDiscounts::getDiscountFor     4,781                  ← inside _accruePosition
├─ 2× freeze/blacklist probes (revert) 1,184                  ← _isFrozenFor via _liquidationPrices (4 more inside positionCollateral and the post-engine freeze read)
├─ Debt::recordAccruedInterest        29,223
├─ LiquidationEngine::liquidate      655,917   self 224,463   ← 20 cold SLOAD, 22 SSTORE incl. _lastResult stash + _stats ring, 7 events
│  ├─ Cdp::accrueAndReadDebt          16,875                  ← second accrual (early-returns) + credit-price ladder (2 oracle reads)
│  ├─ Cdp::getDeployedTo               2,949                  ← venue-recall step reads it even with no venues
│  ├─ Cdp::positionCollateral         22,322                  ← engine re-reads the position + re-prices it (4 oracle reads)
│  ├─ Cdp::pullFee ×3                 62,750                  ← 3 WETH transfers (keeper fee, protocol fee, seizure→LiqQueue) + 6 balanceOf
│  ├─ LiqQueue::totalBidSupply        82,806                  ← 31-tier cold walk (view), called BEFORE the real walk
│  └─ LiqQueue::liquidate            243,752   self 188,118   ← 3 more 31-tier walks (~46 cold SLOAD), tier bookkeeping
│     ├─ MembraneToken::transfer       7,972                  ← 4th leg: LiqQueue→Escrow
│     └─ LiquidationEscrow::move ×2   47,662                  ← receive collateral 15,821; burn consumed CDT 31,841 (incl. burn 14,778)
├─ LiquidationEngine::lastLiquidationResult 2,822             ← Cdp reads the stashed result back
├─ Collateral::currentMaxLTV ×2       21,724                  ← 19,112 cold (tail alignment check) + 2,612 warm (post-op solvency)
└─ Debt::decreaseOutstanding          24,445
```

Morpho, same scenario (M1_partial_cold): `Morpho::liquidate` 107,433 = self 73,467 (the 21k intrinsic is charged to this isolated frame; the contract itself does 4 cold SLOAD + 7 SSTORE and emits `AccrueInterest` + `Liquidate`) + `transferFrom` 18,068 + `transfer` 12,588 + `oracle.price` 2,266 + `irm.borrowRate` 1,044.

**The single largest structural gap** (§5) is the LiqQueue tier walk: four passes over `0..maxPremium` (production `LQ_MAX_PREMIUM = 30`) per collateral asset per liquidation, 78 cold SLOADs, ≈ 326k of the 930k. Closing it needs a storage-layout **addition** (a non-empty-tier bitmap and a running supply total per asset), not a migration.

**R1 is now implemented and measured** (§8): the steady cold path is **775,517** (−154,443, −16.6%) with no behavioural change. **After every remaining "none / needs-review" reduction in §4** (est. −296k more) it lands near **≈ 480k**, i.e. ≈ 4.1× Morpho's real-IRM `liquidate` (≈ 4.8× on execution gas excluding the shared 22k intrinsic). The residual is the price of the mechanism: five contracts on the path instead of one, pre-funded tiered bids with escrow accounting instead of a liquidator `transferFrom`, and per-position rate segments instead of shares.

---

## 1. Scenario table (Step 1)

### 1a. Cold storage, `--isolate` (primary; tx gas net of refunds, incl. 21k intrinsic)

| # | Scenario | Membrane scenario | gas | refund | Morpho scenario | gas | refund |
|---|---|---|---|---|---|---|---|
| 1 | Single collateral / single debt, LiqQueue fill 1 slot, **timer-expiry** path (2nd call after 8h) | `S1_timerExpiry_steady` | 1,020,662 | 98,400 | — (no delay concept) | — | — |
| 2 | Same, **band-breach** path (immediate) | `S2_bandBreach_steady` | **929,960** | 104,800 | `M1_partial_cold` | **107,433** | 0 |
| 2' | Same, Morpho with real AdaptiveCurveIrm | — | — | — | `M1_partial_adaptiveIrm` | 116,528 | 0 |
| 3 | Fill spans **3 premium slots** (two fully drained + one partial) | `S3_bandBreach_3slots_virgin` | 1,462,091 | 232,200 | — (no queue) | — | — |
| 3b | Fill from the **top tier** (walk crosses 30 empty tiers) | `S3b_bandBreach_walk30_virgin` | 1,337,243 | 93,600 | — | — | — |
| 4 | **Cold storage** | every row in this table is cold (`--isolate`); warm = §1b | | | | | |
| 4' | **First-ever** liquidation on a fresh deployment (virgin engine/queue/escrow slots) | `S2_bandBreach_virgin` | 1,251,244 | 93,600 | n/a (Morpho has no protocol-level first-touch slots) | | |
| 5 | **Small position, forced full repay** (debt < 2,000-CDT floor ⇒ debt → 0; residual collateral stays deposited, the position is **not** closed) | `S5_smallPosition_debtZeroed_steady` | 898,628 | 133,600 | `M5_fullClose_noBadDebt` (seize all collateral, no bad debt — Morpho's shape does close) | 102,341 | 4,800 |
| 5b | Bad-debt branch | not measured (see §6) | — | — | `M5b_fullClose_badDebt` | 96,116 | 14,400 |
| 6 | Batch N=1 (external loop wrapper) | `S6_batch_N1_steady` | 954,472 | 104,800 | `M6_batch_N1` | 110,989 | 0 |
| 6 | Batch N=5 | `S6_batch_N5_steady` | 2,713,716 | 524,000 | `M6_batch_N5` | 222,562 | 0 |
| 6 | Batch N=20 | `S6_batch_N20_steady` | 9,310,824 | 2,096,000 | `M6_batch_N20` | 640,949 | 0 |
| 6 | **Marginal per extra position** (N1→N5 / N5→N20) | | **439,811 / 439,807** | | | **27,893 / 27,892** | |
| 7a | Oracle: Chainlink-shaped mock (identical mock contract both sides: 1 `latestRoundData` + 2 SLOAD per read) | `S7b_oracleChainlinkShape_steady` | 938,500 | 104,800 | `M7b_oracleChainlinkShape` | 112,877 | 0 |
| 7b | Oracle: TWAP/PT-shaped mock (identical both sides: `getPtToAssetRate` doing 4 SLOAD + 1 `latestRoundData`) | `S7c_oracleTwapShape_steady` | 951,047 | 104,800 | `M7c_oracleTwapShape` | 122,697 | 0 |
| 7c | Oracle: Membrane's **real** `Oracle.sol` + `ChainlinkAdapter` (+ CDT feed) | `S7d_oracleRealChainlinkAdapter_steady` | 989,982 | 104,800 | (Morpho real oracle = 7a shape) | | |
| 7d | Oracle: real Pendle-PT path (`ExpirySeriesAdapter`) | **not built** (§6, est. in §3/H5) | | | | | |
| 7e | Realistic liquidator tx: `onMorphoLiquidate` callback + stubbed swap (2 ERC20 transfers) | n/a (Membrane keeper needs no capital) | | | `M7_callbackLiquidator` | 131,177 | 22,700 |
| R | Production `LqProfileRegistry` backstop wired (virtual/pot legs per tier) | `S1r_bandBreach_registryWired_steady` | 1,007,211 | 104,800 | — | | |
| C | Controls: no-op external call / 1-SLOAD view | `C0` 21,191 / `C1` 4,057 | | | `C0` 21,169 / `C1` 2,676 | | |

Oracle mocking: no `FORK_URL` was available, so oracles are mocked identically on both sides (rows 7a/7b use the *same* mock contracts from `gas-audit/morpho/OracleShapes.sol`; the baseline rows use a single-SLOAD price stub on both sides: Membrane `RW_Oracle`, Morpho `OracleMock`). Row 7c is Membrane's real adapter stack against a mock `AggregatorV3`.

### 1b. Same-transaction warm/dirty numbers (secondary — setup writes make slots warm *and* dirty; not a standalone liquidation)

| Scenario | Membrane | Morpho |
|---|---|---|
| Partial, band breach / M1 | 630,695 | 50,985 (mock IRM) / 47,180 (adaptive IRM) |
| Timer expiry | 644,776 | — |
| 3 slots / walk30 | 1,279,726 / 1,155,678 | — |
| Small position full repay | 622,563 | 50,693 |
| Batch N1 / N5 / N20 | 653,803 / 2,958,231 / 11,599,836 | 37,769 / 128,670 / 469,549 |
| Chainlink shape / TWAP shape / real adapter | 634,235 / 638,282 / 667,217 | 43,829 / 45,161 |
| Registry wired | 678,246 | — |

For N5/N20 the warm-mode Membrane batch totals exceed the isolate totals because refunds are applied only at an isolated transaction boundary.

### 1c. Deltas that matter

| Delta | gas | what it prices |
|---|---|---|
| S2 virgin − S2 steady | +321,284 | one-off first-liquidation premium (29 vs 16 zero→nonzero SSTOREs) — pay once per deployment |
| S3 − S2 virgin | +210,847 | two extra **funded** tiers, fully drained (`_drainSlot` O(bids): 22 nonzero→zero + 9 zero→nonzero SSTOREs in LiqQueue) |
| S3b − S2 virgin | +85,999 | 29 extra **empty** tiers crossed by the consume loop ⇒ **2,965 gas / empty tier**; the two unconditional walks (`totalBidSupply` 82,806 + waiting-bid promotion) are already inside S2 |
| S1r − S2 steady | +77,251 | production `LqProfileRegistry` backstop: `legConsume` ×2 38,029 + `potUsable` ×2 24,666 (nesting `usableCdt` → `seniorRefillEscrow`) + `legSupply` ×2 3,748 + `biddingEscrowTotalOf` ×2 3,288, and the queue's own walk grows (`totalBidSupply` 82,806 → 112,559) |
| S7d − S2 steady | +60,022 | real `Oracle.sol` + `ChainlinkAdapter` for **11** price reads (vs stub) — 5,456 / read |
| S7b − S2 steady / M7b − M1 | +8,540 / +5,444 | Chainlink-shaped mock: Membrane pays it 11× (but 8 of the 11 are warm re-reads), Morpho 1× |
| S7c − S2 steady / M7c − M1 | +21,087 / +15,264 | TWAP-shaped mock |
| S1 − S2 (steady) | +90,702 | timer-expiry path: timer delete, 8h accrual segment work, `StatsAppended` outcome; keeper-fee leg absent under `--isolate` (basefee = 0, see §6) |
| M1 adaptive − M1 mock | +9,095 | real AdaptiveCurveIrm (`borrowRate` 10,139 vs 1,044) |
| M7 − M1 | +23,744 | callback liquidator with 2-transfer stub swap; a real DEX route would add 100–150k |

---

## 2. Attribution by source (Step 2)

Full per-scenario tables (per-contract SLOAD cold/warm, SSTORE by class, calls-in, every trace frame ≥ 10k, events, reconciliation) are in `gas-audit/results/ATTRIBUTION-membrane.md` and `gas-audit/results/ATTRIBUTION-morpho.md`; machine-readable in `attribution-*-summary.json` and the raw `attr-*-isolate.json` / `trace-*-isolate.txt`. Cost keys: cold SLOAD 2,100, warm 100, SSTORE zero→nonzero 22,100 (cold), nonzero→nonzero 5,000 (cold) / 2,900 (warm), →zero 5,000 − 4,800 refund, LOG 375 + 375/topic + 8/byte, cold account 2,600.

### 2a. Cross-scenario counts (isolate)

| Scenario | net gas | refund | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | external calls | ERC20 transfers | logs | reverted calls |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **Membrane S2 steady** | 929,960 | 104,800 | **186** | 297 | 16 | 40 | 9 | **52** | 5 | 22 | 6 |
| Membrane S2 virgin | 1,251,244 | 93,600 | 187 | 296 | 29 | 28 | 4 | 52 | 5 | 22 | 6 |
| Membrane S1 timer | 1,020,662 | 98,400 | 187 | 294 | 17 | 35 | 5 | 48 | 4 | 21 | 6 |
| Membrane S3 3 slots | 1,462,091 | 232,200 | 223 | 333 | 37 | 33 | 26 | 55 | 6 | 30 | 6 |
| Membrane S5 full repay | 898,628 | 133,600 | 186 | 272 | 16 | 36 | 15 | 47 | 5 | 22 | 6 |
| Membrane S6 batch N5 | 2,713,716 | 524,000 | 298 | 2,117 | 73 | 196 | 45 | 265 | 25 | 110 | 30 |
| Membrane S1r registry | 1,007,211 | 104,800 | 195 | 310 | 17 | 40 | 9 | 66 | 5 | 22 | 6 |
| Membrane S7d real Chainlink | 989,982 | 104,800 | 194 | 344 | 16 | 40 | 9 | 74 | 5 | 22 | 6 |
| **Morpho M1 cold** | 107,433 | 0 | **10** | 22 | 0 | 12 | 0 | **4** | 2 | 4 | 0 |
| Morpho M1 adaptive IRM | 116,528 | 0 | 11 | 22 | 0 | 13 | 0 | 4 | 2 | 5 | 0 |
| Morpho M5b bad debt | 96,116 | 14,400 | 10 | 29 | 0 | 13 | 3 | 4 | 2 | 4 | 0 |
| Morpho M6 batch N5 | 222,562 | 0 | 14 | 114 | 0 | 48 | 0 | 16 | 10 | 16 | 0 |
| Morpho M7 callback | 131,177 | 22,700 | 13 | 27 | 1 | 15 | 1 | 8 | 4 | 6 | 0 |

The 6 reverted calls per Membrane liquidation are the `isBlacklisted` / `isBlackListed` custody probes (`try/catch` on every collateral leg; WETH has neither selector, so all six revert — ~700 gas each plus revert overhead, paid on mainnet too).

### 2b. Membrane S2 steady — per contract

| contract | calls-in | SLOAD cold | warm | SSTORE 0→x | x→y | x→0 | noop | trace gas | self gas | named line items ≥ 10k |
|---|---|---|---|---|---|---|---|---|---|---|
| Cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 929,960 | 178,380 | `liquidate` self 178k; `positionCollateral` 22,322; `accrueAndReadDebt` 16,875; `pullFee` ×3 62,750 (self 12,920) |
| LiquidationEngine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 655,917 | 224,463 | `liquidate` self 224k (incl. `_lastResult` delete+push churn, `_stats` ring append, 7 events) |
| LiqQueue | 2 | **78** | 78 | 2 | 4 | 0 | 0 | 326,558 | 270,924 | `totalBidSupply` 82,806; `liquidate` 243,752 (self 188,118) |
| LiquidationEscrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 47,662 | 31,546 | `move` ×2 (receive collateral 15,821; burn leg 31,841 incl. `MembraneToken::burn` 14,778) |
| Debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 58,195 | 58,195 | `recordAccruedInterest` 29,223; `decreaseOutstanding` 24,445 |
| WETH (MembraneToken) | 11 | 5 | 10 | 1 | 6 | 1 | 0 | ~63k | | `transfer` ×4 51,788 (three via `pullFee`, one LiqQueue→Escrow 7,972); `balanceOf` ×8 7,352; 6 reverted freeze probes 3,552 |
| CDT (MembraneToken) | 2 | 3 | 1 | 0 | 2 | 0 | 0 | ~15k | | `burn` 14,778 |
| Collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 21,724 | 18,656 | `currentMaxLTV` ×2 |
| Oracle stub | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 9,873 | 9,873 | `getPrice` ×6, `isPriceSafe` ×5 (real adapter stack: 69,895) |
| SystemDiscounts / LtvDisco | 1 / 2 | 2 / 1 | 0 / 1 | 0 | 0 | 0 | 0 | 4,781 / 3,068 | | |
| Events | | | | | | | | est. 37,579 | | 22 logs, 55 topics, 1,088 B data |
| Pure math / memory / ABI | | | | | | | | residual | | via-IR memory structs (`LiquidationPropagation`, arrays) — not separable from self gas without opcode traces |

### 2c. Morpho M1 cold — per contract

| contract | calls-in | SLOAD cold | warm | SSTORE x→y | trace gas | line items |
|---|---|---|---|---|---|---|
| Morpho | (root) | 4 | 19 | 7 | 107,433 | self 73,467: `position[id][borrower]` (1 packed slot), `market[id]` (3 packed slots), `Liquidate` + `AccrueInterest` events; the 21k intrinsic sits in this frame |
| loanToken (ERC20Mock) | 1 | 3 | 2 | 3 | 18,068 | `transferFrom` (allowance + 2 balances) |
| collateralToken (ERC20Mock) | 1 | 2 | 1 | 2 | 12,588 | `transfer` (2 balances, steady liquidator) |
| oracle | 1 | 1 | 0 | 0 | 2,266 | `price()` |
| irm (mock / AdaptiveCurveIrm) | 1 | 0 / 1 | 0 | 0 / 1 | 1,044 / 10,139 | `borrowRate` |
| Events | | | | | | 4 logs (2 `Transfer`, `AccrueInterest`, `Liquidate`), 320 B |

---

## 3. Diff against Morpho's design choices (Step 3)

| Morpho property | Membrane has it? | What not having it costs Membrane (measured / est.) | Adopting it vs the non-negotiable semantics |
|---|---|---|---|
| **Singleton, no proxies/delegatecall on the hot path** | Partly. No proxies or delegatecalls on the path (EIP-1167 clones exist only for USDC custody, off-path). But the path spans **5 mutable contracts** (Cdp → LiquidationEngine → LiqQueue → LiquidationEscrow, plus Debt) and reads 5 more (Collateral, Oracle, LtvDisco, SystemDiscounts, tokens): 52 external calls, 10 distinct cold accounts (26k in cold-account charges alone), 7 engine↔Cdp round-trips (`positionCollateral`, `accrueAndReadDebt`, `getDeployedTo`, `pullFee` ×3 from the engine; `lastLiquidationResult` from Cdp) ≈ 108k of frames, ≈ 45k of it pure plumbing that R2 removes. | No conflict. Cdp is at the EIP-170 limit, so folding contracts is not an option; the fix is fewer round trips (§4 R2), not a singleton. |
| **Shares-based accounting: one position struct + one market struct** | No. Position = `StoredPosition` with dynamic `collateral_assets[]` (7 unpacked slots per asset), `rate_segments[]`/`peg_rate_segments[]` (2 slots each, LIFO-popped on repay), `deployedTo[]`; Cdp does 52 cold SLOADs + 17 SSTOREs on a single-collateral position. Morpho: 4 cold SLOADs, 7 SSTOREs. | Segment pops are inherent to per-borrow rate segments (fixed rate per segment). Replacing them with shares **conflicts** with the interest model — not proposed. Packing `CAsset` (7 → 4 slots: `bytes32` denom alone, amount, two LTVs as uint128, two indices as uint128) is layout-only and is not on the liquidation critical path (reads are cold either way). |
| **One `accrueInterest` per market per block; no per-position index rewrite** | No. Accrual is per position, runs **twice** per liquidation (`Cdp.liquidate` STEP 2 and again in `accrueAndReadDebt`; the second early-returns after 3 SLOADs), writes 4 position slots, and round-trips to `Debt` three times (`recordAccruedInterest` 29k, `settleRevenue` 3k, `decreaseOutstanding` 24k). | Per-position accrual is the cost of per-position rates; no conflict. The duplicate accrual and the three `Debt` calls are removable (§4 R8). |
| **Oracle returns one scaled price; no per-collateral post-processing** | No. `Oracle.getPrice` and `isPriceSafe` are separate calls that each re-enter the adapter; the path calls them **11 times** for one collateral (6 `getPrice`, 5 `isPriceSafe`: entry `_resolvePrices`, `_requirePriceSafe`, `positionCollateral`'s `_resolvePricesView` + `_isPriceSafeView`, two credit-price ladders, tail alignment). Real Chainlink adapter stack: 69,895 for the 11 reads (6,354/read; +5,456/read over the stub); Morpho: one `price()` read, 2,266 (mock) / 7,710 (Chainlink-shaped). | No conflict. Read once per tx, pass in memory (§4 R3): −55k at Chainlink shape, est. −300k at PT shape. |
| **No per-user config bitmap / no cross-reserve health computation** | No. `positionCollateral` recomputes value-weighted `avgMaxLtv` / `avgMaxBorrowLtv` / `avgMaxThresholdToDelay` across the position's collateral assets from stored per-asset LTVs; Cdp's tail then calls `Collateral.currentMaxLTV` twice (19,112 cold in `_assertCollateralRateAlignment`, 2,612 warm in the post-op solvency check, each hitting `LtvDisco.queryAverageLTV`), and accrual calls `SystemDiscounts.getDiscountFor` (4.8k). | The LTV averaging is what defines B and the 4% band — semantic, keep. The second (warm) `currentMaxLTV` read is not (§4 R11). |
| **Callbacks instead of flash loans; liquidator needs no pre-held tokens** | **Different model, and cheaper for the caller.** The keeper (`msg.sender`) needs no capital: debt is filled from CDT already escrowed by LiqQueue bidders; the keeper is paid a collateral fee. Morpho's liquidator must bring loan tokens or use the callback (M7: +23.7k with a 2-transfer stub; +100–150k with a real swap). Membrane's cost is on the other side: the escrow accounting + collateral hops (4 WETH `transfer`s, 2 `escrow.move`s, 1 CDT `burn` ≈ 127k). | Keep. The queue fill order is non-negotiable; §4 R4 removes the redundant hop, not the mechanism. |
| **Packed structs, `unchecked` where safe, minimal event payloads, no reentrancy guard on `liquidate`** | No on all four. `LiquidationTimer` and `AssetParams` tail pack; `CAsset`, `LiquidationResult`, `LiquidationEvent`, engine config (`feeExtractor`, `protocolFeeRecipient`, `liqFee`, `liqDebtMinimum`, `residualDustValue`…) do not. `unchecked`: 1 block in Cdp, 0 in the engine, 1 in LiqQueue. Events: **22 logs / 55 topics** per liquidation (est. 37.6k) vs Morpho 4 logs / 12 topics (est. 8.6k). Reentrancy: **four** non-transient OZ guards on the path (Cdp, Engine, LiqQueue, Escrow) ≈ 30k. | No conflict for any of them. Guards → `ReentrancyGuardTransient` (repo targets `prague`), events → consolidate, config → pack (§4 R5, R7, R10). |

---

## 4. Ranked reductions (Step 4 hypotheses folded in)

Savings are against **S2 steady = 929,960** unless stated. "Measured" = a scenario delta or a trace frame; "est." = counted SLOAD/SSTORE/call primitives × EIP-2929/3529 costs. Cost: S < 1 day, M = days, L = a refactor touching interfaces/specs. Semantic risk: **none** = no observable change to what any borrower/bidder/keeper receives; **needs review** = observable but non-economic (timing, events, spec mirrors); **conflicts** = would alter a mandated semantic.

| # | Reduction | Saving | Cost | Risk | Where |
|---|---|---|---|---|---|
| **R1** ✅ implemented, §8 | **LiqQueue tier index (H6).** Keep a per-asset `uint256` bitmap of tiers holding active **or waiting** bids (set on `submitBid` and promotion, cleared only when both `bids` and `waitingBids` are empty) and a running `totalBidSupply[asset]` (updated on submit/retract/drain). Iterate set bits ascending — identical fill order. Delete the engine's pre-call `totalBidSupply` view (the queue can return the fill). Removes 3 of the 4 O(maxPremium) walks and the 4th's empty-tier cost. | **≈ −148k measured components:** `totalBidSupply` view 82,806 + waiting-bid walk ≈ 66–70k (31 cold `waitingBids.length`, `LiqQueue.sol:2091`) + 2,965 / empty tier crossed (S3b; S2 crosses one) − ~8k for the two new reads | M | none (fill order preserved; add bitmap-consistency invariant to the Quint mirror) | `contracts/LiqQueue.sol:1369-1371` (waiting walk), `:1396` + `:2139-2142` (`_totalBidSupply`), `:1410` (consume walk), `:2169-2191` (`_consumeSlotLegs`), `:2091` (`_processWaitingBids`); `contracts/LiquidationEngine.sol:1771` (external `totalBidSupply`) → `LiqQueue.sol:1675` |
| **R2** | **Engine↔Cdp handoff by memory, not storage.** Cdp passes a `PositionSnapshot` (debt, collateral, prices, LTV averages, `deployedTo`) into `engine.liquidate` and the engine **returns** the result struct instead of stashing `_lastResult` (5 scalar slots + two delete-then-push arrays every call) for Cdp to read back through `try lastLiquidationResult()`. Drops `positionCollateral`, `accrueAndReadDebt`, `getDeployedTo`, `lastLiquidationResult` callbacks. | ≈ −70k: callbacks 22,322 + 16,875 + 2,949 + 2,822 (measured frames) + stash churn est. 25k (5 x→0, 4 re-push, 3 x→y) | M/L (ILiquidationEngine interface; Cdp bytecode at EIP-170 — measure `--sizes`) | none | `LiquidationEngine.sol:972-1052` (`_stashLiquidationResult`), `:1026-1050`, `:1080`, `:1304`; `Cdp.sol:2086-2130`, `:4208-4218`, `:4243` |
| **R3** | **Price memoization (H5).** Resolve `getPrice`/`isPriceSafe` once per asset (and once for CDT) at the top of `Cdp.liquidate`, pass down in memory; for external batching add an EIP-1153 transient per-tx cache keyed by denom (100 gas per re-read). 11 reads → 3. | **−55k measured** at real-Chainlink shape (S7d: 69,895 → ~15k); est. −300k at real PT shape (11 reads × ~30k each — S7e unbuilt, see §6) | M | none (all reads are same-block today) | `Cdp.sol:4760-4780` (`_resolvePrices`, `_requirePriceSafe`), `:5214-5223` (`_resolvePricesView`), `:5176-5190` (`_creditPriceWithSource`), `:4304-4310`; `Oracle.sol:416-455`, `:523-535` |
| **R4** | **Collateral custody hops (H1).** Today the "transfer-free" queue path moves collateral **four** times (CDP→keeper, CDP→protocol, CDP→LiqQueue, LiqQueue→Escrow) plus a CDT burn and two `escrow.move` bookings. (a) Send the seizure CDP→Escrow directly (LiqQueue custodies nothing since N4 anyway): −1 transfer, −1 `pullFee`, −1 `move`. (b) Accrue the protocol fee to a claimable accumulator instead of transferring per liquidation. Keeper fee stays physical. | ≈ −35k: (a) the LiqQueue hop = `transfer` 7,972 + `balanceOf` checks/call overhead ≈ 10k (none); (b) protocol-fee `pullFee` frame 12,950 − one accumulator SSTORE ≈ 8k (needs review); (c) folding the escrow's separate receive booking (`move` 15,821) into the seizure transfer ≈ 16k (needs review) | M | (a) none; (b) **needs review** — changes *when* the protocol receives its fee, not how much; (c) **needs review** — touches the `_move` EIP-170 seam and the custody ruling | `LiquidationEngine.sol:1716-1789` (`_step4_lqQueue`), `:1485-1665` (`_step9_feeTransfer`); `LiqQueue.sol:1355-1361`; `LiquidationEscrow.sol:229`; `Cdp.sol:4331` (`pullFee`) |
| **R5** | **Transient storage (H4).** (a) Replace the four OZ `ReentrancyGuard`s with `ReentrancyGuardTransient` (EVM target is already `prague`). (b) Move `repayPropagation` (5 fields written per call) and `_recalledDebtThisLiq` to transient slots. | est. −45k: guards 4 × ~7.5k; propagation 5 × ~3k | S | none | `Cdp.sol:5`, `LiquidationEngine.sol:6`, `LiqQueue.sol:6`, `LiquidationEscrow.sol:5` (imports); `Cdp.sol:2072` (`repayPropagation` write), `:2087` (`_recalledDebtThisLiq` reset), `:2186` |
| **R6** | **Bookkeeping nothing on-chain reads.** Engine `_stats` ring (`LiquidationEvent`, ~5 slots per call), `lastLiquidationTimestampForAsset` stamp, Cdp `liquidationStatsLength` — read only by views. Emit and drop the storage writes. | est. −30k (6–7 nonzero→nonzero SSTOREs + ring index) | S | **needs review** — the Quint spec mirrors `liquidation_stats` (`qnt:110`); lens/frontend consumers | `LiquidationEngine.sol:497-498`, `:2445`, `:1003`; `Cdp.sol:2176-2181` |
| **R7** | **Event diet.** 22 logs (`LiquidationStarted`, `CallerFeePaid`, `ProtocolFeePaid`, `LiqQueueWalk`, `SlotConsumed`, `Liquidated`, `LiquidationOutcomeFinalized`, `AssetLiquidationStamped`, `StatsAppended`, `PositionLiquidated`, `CollateralRateAlignmentChecked`, 5 `Transfer`, …) → one `Liquidated` event per contract boundary with packed payload. | est. −25k (log est. 37.6k → ~12k) | S | **needs review** — indexers/tooling (`tools/sensory`, lens) key on these | event declarations in `Cdp.sol:806`, `LiquidationEngine.sol:580` et al. |
| **R8** | **Single accrual + single `Debt` call.** Drop the second `_accruePosition` (early-returns but still costs the SLOADs and the call) and fold `recordAccruedInterest` / `settleRevenue` / `decreaseOutstanding` into one `Debt.settleLiquidation(interest, principal)`. | est. −20k (2 call frames ~5k, duplicate SLOADs, `basket`/`positionDebtOutstanding` re-reads) | S/M | none | `Cdp.sol:2015`, `:4917-4924`, `:2326` (`settleRevenue`), `:3753` (`decreaseOutstanding`); `Debt.sol` |
| **R9** | **Freeze probes gated by a per-asset flag.** 6 reverting `isBlacklisted`/`isBlackListed` staticcalls per liquidation (2 at entry via `_liquidationPrices`, 2 inside `positionCollateral`, 2 in the post-engine freeze read) on assets that have neither selector. | −6k measured (3,552 + revert overhead) | S | **needs review** — the USDC custody ruling makes probing load-bearing; flag must default *on* for fiat-style tokens | `Cdp.sol:3486-3490` (`_isFrozenFor`), `:4298`, `:2111`; `contracts/lib/AssetFreezeList.sol:35-36` |
| **R10** | **Pack engine config.** `feeExtractor` + `protocolFeeRecipient` + `liqFee` (uint96) in one slot; `liqDebtMinimum` + `residualDustValue` + `liquidationDelay` in another. H3 confirmed the fee/cap math itself is pure (`_applyFeeCap`, `_feeAmountForAsset`, `_immediateThreshold`, `_collateralValueTotal` read no storage); its inputs are 3 cold SLOADs + `block.basefee`. | est. −8k (4 fewer cold SLOADs) | S | none (constructor/setters only) | `LiquidationEngine.sol:423` (`feeExtractor`), `:441` (`protocolFeeRecipient`), `:444` (`liqFee`), `:452`, `:460`, `:466`; reads at `:1538`, `:1567-1568`, `:2421` |
| **R11** | **Read `Collateral.currentMaxLTV` once** (Cdp's tail calls it twice: `_assertCollateralRateAlignment` 19,112 cold, then the post-op solvency check 2,612 warm). | −3k measured (the warm second read; one cold read must remain) | S | none | `Cdp.sol:2188` → `:4632`, `:2200` |
| R12 | Delay/window state (H2): already minimal — `LiquidationTimer{bool,uint64,address}` packs into one slot; band-breach path reads it once (2.1k), timer path arms once (22.1k, first call) and deletes on expiry (refund-positive). Nothing to pack further; packing into the Cdp position slot would couple layouts for < 3k. | — | — | — | `LiquidationEngine.sol:315-319`, `:1338-1430` |
| R13 | `optimizer_runs` 200 → ≥1,000 for `LiquidationEngine`/`LiqQueue` (they are not the EIP-170 trio). | unmeasured (needs a per-contract profile) | S | none | `foundry.toml` |
| ✗ | Shares-based debt instead of rate segments; single-contract redeploy; liquidator-supplied capital instead of the queue; removing the timer/window/fill order/incentive cap. | — | — | **conflicts** | not proposed |

**None of R1–R11 changes the collateral a borrower loses in any scenario** — they touch indexing, plumbing, custody hops, guards, bookkeeping and events; the repay target (`_getRepayQuantities`), the fee ramp, the cap, the window and the fill order are untouched. R4(b) changes only *when* the protocol fee lands.

### Hypothesis verdicts

| | Verdict |
|---|---|
| H1 transfer-free queue path | **Refuted as-is**: 5 token moves + 2 escrow bookings + burn ≈ 127k on the queue-absorbed path. Two hops are removable with no semantic change (R4a); protocol fee accumulation needs review (R4b); fully transfer-free (collateral stays in CDP custody until bidder claim) would change the custody model — not proposed. |
| H2 timer/band SSTOREs | **Confirmed cheap**: 1 packed slot; 1 cold read on the breach path, 1 write on arm, 1 refund-positive delete on expiry. The per-asset `lastLiquidationTimestampForAsset` stamp (5k/asset/call) is the only lazy-clear candidate (R6). |
| H3 fee/cap math pure | **Confirmed**: pure functions; inputs 3 cold config SLOADs + basefee (R10 packs them). |
| H4 transient accumulators | **No batch endpoint exists** to host batch accumulators; per-call accumulators (`repayPropagation`, `_recalledDebtThisLiq`, 4 guard slots) are transient candidates ≈ −45k (R5). |
| H5 oracle dominance | Chainlink shape: 11 reads = 69.9k = 7% of the path (not dominant). PT shape: each `ExpirySeriesAdapter.readPrice` fans out to 7 Pendle/PT calls + 2 nested `Oracle` reads (~11 external calls); ×11 reads ≈ est. 300k+ — would be the largest external cost. A **storage** per-block cache is wrong (22k first write, 5k/block); intra-tx **memory** memoization (R3) is free, and a **transient** cache covers external multicall batching. |
| H6 slot walk | **Measured 2,965 gas per empty tier** in the consume loop, plus two unconditional 31-tier walks (≈ 150k) regardless of where bids sit. A bitmap skips empties and makes cost independent of `maxPremium` (R1). |

---

## 5. The single largest structural gap

**The LiqQueue tier walk.** Each liquidation walks `0..maxPremium` four times per collateral asset — three inside `LiqQueue.liquidate` (waiting-bid promotion `:1369-1371`, `_totalBidSupply` `:1396`, the consume loop `:1410`) plus the engine's external `totalBidSupply` pre-call (`LiquidationEngine.sol:1771` → `LiqQueue.sol:1675`), and `_legSupply` on top when the registry is wired — with no index of which tiers hold bids. At production depth 30 that is 78 cold SLOADs and ≈ 326k of the 930k steady cost (35%), scaling linearly with `maxPremium` and with the number of collateral assets in the position.

**Closing it does require a storage-layout change, but an additive one:** two appended per-asset mappings (`nonEmptyTiers` bitmap, `bidSupply` running total) on `LiqQueue`, kept consistent in `submitBid`, waiting-bid promotion, `retractBid`, `_drainSlot` and `_partialDraw`. No existing slot moves; the contracts are not upgradeable and are pre-launch, so the change is a redeploy-time edit. The residual queue cost after R1 (≈ 165k: `_consumeSlotLegs` + `_partialDraw` + escrow bookings + CDT burn) is the mechanism itself.

The second gap — the engine↔Cdp storage handoff and callbacks (R2, ≈ 70k) — needs **no** layout change (it removes `_lastResult`).

---

## 6. After all "none / needs review" reductions

| | gas | vs Morpho `liquidate` (mock IRM 107,433 / real IRM 116,528) |
|---|---|---|
| Today, S2 steady cold | 929,960 | 8.7× / 8.0× |
| − R1 (**154k measured**, §8) − R2 (70k) − R3 (55k) − R4a (10k) − R5 (45k) − R8 (20k) − R10 (8k) − R11 (3k) [risk **none**, Σ 365k] | ≈ 565k | 5.3× / 4.8× |
| − R4b+c (24k) − R6 (30k) − R7 (25k) − R9 (6k) [**needs review**, Σ 85k] | **≈ 480k** | **4.5× / 4.1×** |
| Execution-only (both minus the ~22k intrinsic+calldata) | ≈ 458k vs 85k / 95k | 5.4× / 4.8× |
| Batch marginal, est. after R1–R5 (shared state already warm) | ≈ 250k (from 440k) | vs 27.9k |

Sum-of-parts caveat: items overlap slightly (R2 and R3 both remove `positionCollateral` work; R4a and R5 both touch cold-account charges), so treat 485k as ±30k until the changes are measured with this suite. The remaining ≈4× is architectural (§3): five contracts and 52 external calls instead of one and four; escrowed tiered bids instead of a liquidator `transferFrom`; per-position segments instead of shares; 60+ SSTOREs of position/queue/escrow/debt state instead of 12.

**Not measured / caveats**
- **Venue recall is not a separate action on master.** The brief assumes it is; `_step1_5_venueRecall` (`LiquidationEngine.sol:1150-1291`) runs inside every `liquidate` and early-returns when `deployedTo` is empty. State it forces the path to read even then: `Cdp.getDeployedTo` (2,949) and `_recalledDebtThisLiq`. A position with venues would add up to 3 × (`retrievableCdt` ≤150k, `repayUserDebt` ≤500k, a CDT transfer, `applyVenueRecall`) *inside* the same call — excluded here per the brief.
- **Stability Pool:** there is no Stability Pool contract. The queue's shortfall does not fall through to a pool; it goes to the sell-wall router (unwired here, `_step5` early-returns because the queue filled the target) and bad debt to the Transmuter tranches. The production `LqProfileRegistry` virtual/pot legs compete *within* each tier (S1r, +77k). No scenario here exercised a shortfall or bad debt on the Membrane side.
- **`--isolate` zeroes `block.basefee`** (probe: 5 gwei in the test body, 0 inside the isolated call). The gas-indexed chunk floor was pinned with `setLiqDebtMinimum(2_000e18)` (production value), but the keeper-fee stipend leg (`LiquidationEngine.sol:1534`) is basefee-linear and absent from the isolate S1 number (one fewer WETH transfer, ~15k). S2 is unaffected (its fee leg comes from the LTV ramp).
- **S7e (real Pendle-PT adapter) was not built** in the time box; the four-mock recipe (`vm.etch` at the hard-coded Pendle oracle and factory addresses, `deployExpirySeries`, PT collateral registration) is written up in `gas-audit/PROVENANCE-membrane.md`. The est. 300k in R3/H5 is 11 reads × the adapter's 7+2-call fan-out at ~3k per call; treat as ±50%.
- **Oracle fidelity:** no fork RPC, so both sides use mocks; the S7b/S7c mocks are byte-identical contracts on both sides. Morpho's mainnet `MorphoChainlinkOracleV2` reads through Chainlink proxies (one extra hop per feed) — a few k more than M7b.
- **Token fidelity:** Membrane moves `MembraneToken` (OZ ERC20 + roles) as WETH; Morpho moves `ERC20Mock` (no infinite-approval fast path, so ≈ OZ). Neither models USDC/USDT proxy tokens.
- **Compiler settings differ by design** (200 vs 999,999 runs; prague vs paris) — each side is measured as it will be / is deployed.
- **S5 is a forced full repay, not a position close:** debt reaches zero and the residual WETH stays deposited (`test/gas-audit/MembraneLiquidateGas.t.sol:490-493`); Morpho's M5 seizes all collateral. Treat the pair as "small-position path", not identical shapes.
- **Refund source disagreement:** `vm.lastCallGas().gasRefunded` (snapshot `__refund`) and the state-diff harness disagree slightly for S5 (133,600 vs 125,425) and the N5 batch (524,000 vs 517,863); the tables follow the snapshot file.
- **Steady-state definition:** one prior liquidation on the same engine/queue/escrow (throwaway position, tier-0 bid drained to zero) and a keeper/liquidator that already holds the collateral token. First-ever-liquidation numbers are in S2 virgin (+321k one-off).
- **Attribution reconciliation residuals are negative** (−15% to −35%): the per-account storage estimate charges the 2,100 cold surcharge on both the SLOAD and a later SSTORE of the same slot. Counts are exact; use trace frames for gas.

---

## 7. Reproduction

```bash
# Membrane (default profile; --skip is a pre-existing compile break on master)
forge test --match-path 'test/gas-audit/*' --skip CuratorAprRate.t.sol --isolate            # cold, primary
ATTR_SUFFIX=-isolate forge test --match-path 'test/gas-audit/*' --skip CuratorAprRate.t.sol --isolate   # + attribution JSON
forge test --match-path 'test/gas-audit/*' --skip CuratorAprRate.t.sol                      # warm/dirty, secondary
# Morpho (own profile, own out/cache dirs)
FOUNDRY_PROFILE=morpho forge test --match-path 'gas-audit/morpho/*' --isolate
# Trace line items (≥10k) for any scenario; --last picks the measured (second) Cdp::liquidate root after the prime
python3 gas-audit/tools/trace_items.py gas-audit/results/trace-S2_bandBreach_steady-isolate.txt --root 'Cdp::liquidate' --last --min 10000
```

Artifacts: `gas-audit/results/membrane-{isolate,noisolate}.json`, `gas-audit/morpho/results-{isolate,noisolate}.json` (snapshot + `__refund` per scenario), `attr-*-{isolate,noisolate}.json`, `trace-*-isolate.txt`, `ATTRIBUTION-{membrane,morpho}.md`, `PROVENANCE-membrane.md`, `gas-audit/morpho/PROVENANCE.md`. Tests: `test/gas-audit/MembraneLiquidateGas.t.sol` (26 tests), `gas-audit/morpho/MorphoLiquidateGas.t.sol` (19 tests), shared harness `gas-audit/lib/GasAttribution.sol`.

---

## 8. R1 implemented and re-measured (2026-09-16, branch `feat/liqqueue-tier-bitmap`)

**Change** (`contracts/LiqQueue.sol`, PORT-ONLY index, no Rust counterpart): two per-asset bitmaps appended after the last state variable —
`activeTierMask[asset]` bit *p* ⇔ (`slots[asset][p].bids.length > 0` **or** `totalBidAmount > 0`), `waitingTierMask[asset]` bit *p* ⇔ `slots[asset][p].waitingBids.length > 0` — maintained at the five array write sites (`submitBid` both branches, waiting-bid promotion, `_removeBid`, `_drainSlot`; `_partialDraw` never touches the arrays) and consulted by three walks, all still ascending over `0..maxPremium` with a range mask:

```
liquidate(asset, …)
├─ STEP 3  waiting-bid promotion   for p in 0..maxPremium: skip unless waitingTierMask bit p   ← was: 31 cold SLOADs
├─ STEP 4  _totalBidSupply         sum only set bits of activeTierMask                          ← was: 31 cold SLOADs (×2: engine pre-call + internal)
└─ STEP 4  consume walk            registry unwired: skip unless activeTierMask bit p            ← exact: _consumeSlotLegs already returns 0 for empty tiers
                                   registry wired:   unchanged full walk (a tier with no escrowed bids can still hold VIRT/PHY legs, LqProfileRegistry.sol:1484)
```

**The first version was refuted and fixed.** The initial active-bit definition (`bids.length > 0` only) rested on "`totalBidAmount > 0 ⇒ bids.length > 0`". A separate refuter broke it in four calls: bid principal is materialised with a floor (`_calculateRemainingBid` `mulDiv`), so after a partial draw, fully retracting the last bid leaves wei-scale dust in `totalBidAmount` with an empty `bids[]`; the old naive sum counted that dust, the masked sum did not (wei-level change to `wantTotal`, and the engine's `consumeCdt == 0` branch on a dust-only queue). The shipped definition keeps the bit set while *either* is nonzero and never zeroes `totalBidAmount` anywhere new, so the masked `_totalBidSupply` equals the naive sum in every reachable state by construction, and a dust-only tier is still visited (and is still a no-op) exactly as before. Pinned by `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply` and fuzzed (the handler now also does full retracts and queue shrinks, with a deterministic `test_handler_actions_land` proving those actions are not swallowed). A second refuter pass could not break the three equivalence claims.

**Runtime guarantees preserved** (measured, not argued): fill order, per-tier amounts, promotion, views, reverts are unchanged — every existing queue test passes unmodified (`test/LiqQueue.t.sol` 92/0 incl. the 1k/10k-iteration stress regimes and the ≤600k O(1)-in-bid-count assertion; `test/invariants/LiqQueueInvariants.t.sol` 30/0; `LqVirtualBidInvariants` 8/0; `LqProfile/*` 39/0; `LiquidationQueueWiring` 3/0; `N1CdpThresholdToDelay` 3/0; `regression/*` 37/0; `LiquidationEngine.t.sol` 57/0; `Hp50SharedPrincipal` 17/0; `W6Stage3LqVirtualBid` 13/0; `gas-audit/*` 26/0 both modes; both deploy-conformance sims run successfully). New: three fuzz invariants (`invariant_active_mask_matches_bids`, `invariant_waiting_mask_matches_waiting_bids`, `invariant_escrowed_supply_matches_naive_sum`), five unit tests (set/clear on submit/retract, promotion moves the bit, drain clears / partial draw keeps, `updateQueue` shrink excludes but keeps the bit and grow re-includes, dust after last retract keeps bit and supply) and a differential walk-equivalence test against a naive ascending-fill reference (incl. retracts after a partial draw and a bid at tier 50). Specs: `specs/verbose/01-credit-core.md` LiqQueue section + two `SPEC_MAP.md` rows. Size: LiqQueue 21,399 → **21,815 B** (+416, 2,761 B under EIP-170; `audit/size-baseline.txt` updated from 21,163, which also absorbs 236 B of earlier unbaselined drift); storage layout append-only. Bookkeeping cost outside liquidation: `submitBid`/`retractBid` +1–2 SLOADs and an SSTORE only when a tier changes emptiness; waiting-bid promotion ≈ +200 gas per promoted bid.

**Out of scope, found on the way (pre-existing on master):** `updateQueue`'s grow loop re-initialises `productSnapshot` for every tier in `(oldMax, newMax]` even when a prior shrink left live, partially-drawn bids there, which would over-state those bids' remaining principal. Owner-only path; not touched by R1 (the fuzz handler is shrink-only for that reason) and tracked as its own bug-to-hardening task.

**Gas, `--isolate`, same harness as §1** (`gas-audit/results/membrane-isolate-R1.json`):

| Scenario | Before | After R1 | Δ |
|---|---:|---:|---:|
| **S2 band breach, 1 tier, steady (headline)** | 929,960 | **775,517** | **−154,443 (−16.6%)** |
| S2 virgin | 1,251,244 | 1,096,801 | −154,443 |
| S1 timer expiry, steady | 1,020,662 | 866,219 | −154,443 |
| S3 3 tiers, virgin | 1,462,091 | 1,318,155 | −143,936 |
| S3b bid at tier 30, virgin | 1,337,243 | 1,114,033 | −223,210 (−16.7%) |
| S1r registry wired, steady | 1,007,211 | 855,126 | −152,085 |
| S5 small position, steady | 898,628 | 744,185 | −154,443 |
| S6 batch N1 / N5 / N20 | 954,472 / 2,713,716 / 9,310,824 | 800,029 / 2,421,501 / 8,501,964 | −154,443 / −292,215 / −808,860 |
| S7b / S7c / S7d oracle shapes | 938,500 / 951,047 / 989,982 | 784,057 / 796,604 / 835,539 | −154,443 each |
| C0 / C1 controls | 21,191 / 4,057 | unchanged | 0 |

Where it went (S2 steady, trace frames): `LiqQueue::liquidate` 243,752 → 159,042 (−84,710) and the engine's external `LiqQueue::totalBidSupply` 82,806 → 13,073 (−69,733); every other frame is byte-identical. Batch marginal per extra position 439,807 → 405,462. The §4 estimate was −148k; measured −154k. The remaining queue cost (159k) is the consume path itself (escrow `move` ×2 47.7k, per-tier fill bookkeeping, events) plus, when the registry is wired, the unchanged full consume walk — a registry-side occupancy mask (R1b, needs a `LqProfileRegistry` change) would let registry-wired fills skip empty tiers there too.

New Membrane/Morpho ratio after R1: 775,517 / 107,433 = **7.2×** (6.7× vs the real-IRM 116,528).

---

## 9. Behaviour-neutral reduction program — results (2026-09-16/17, branch `feat/liquidation-gas-neutral`)

Owner rule in force: no functional behaviour change without sign-off; decisions batched in [`GAS_DECISIONS.md`](GAS_DECISIONS.md). Everything below is shipped as one revertible commit per item, each proven by identical `-vvvv` traces (calls, args, emits, returns), set-identical ABIs, unmodified suites, both deploy-conformance sims, and a separate adversarial refuter that read only the committed diff.

| Commit | Change | Steady cold liquidation |
|---|---|--:|
| — | audit baseline (§1) | 929,960 |
| `5dd3ed9c` | R1 tier-occupancy bitmap (§8) | 775,517 |
| `076fbce7` | N1 transient reentrancy guards on engine / queue / escrow; queue walk bound read once; invariant config read once | 765,664 |
| `b71bf811` | C4 `LqProfileRegistry` draw session in EIP-1153 transient storage | registry-wired 845,269 → 814,613 |
| `1bc4d5f4` | C6 `liqFee` packed beside `feeExtractor` (ABI-identical getter); fee-0 scenarios added | 763,599 |
| `d09c0000` | N3 Debt hot config packed behind ABI-identical getters; escrow read-after-write removed | **759,286** |

| Shape | Start | Now | Δ |
|---|--:|--:|--:|
| Plain queue, fixture protocol fee 1% | 929,960 | 759,286 | −170,674 (−18.4%) |
| Registry-wired (production shape), fee 1% | 1,007,211 | 808,235 | −198,976 (−19.8%) |
| Plain, owner-ruled protocol fee 0 | — | **742,495** | |
| Registry-wired, protocol fee 0 (**production config**) | — | **791,444** | |
| Batch of 20, per tx | 9,310,824 | 8,405,344 | −905,480 |

Against Morpho's `liquidate` (107,433 cold; 116,528 with the real AdaptiveCurveIrm): plain fee-0 is 6.9× / 6.4×, down from 8.7× / 8.0×.

**What the slot-level sweep changed about §4.** `gas-audit/results/SLOT-MAP-S2-steady.md` names every storage slot the liquidation touches (456 of 467 accesses attributed; its EIP-2929/2200/3529 model reproduces the measured refund exactly). Storage is ~70% of the transaction. Corrections to §4's estimates: transient guards are worth ≈ 2,000 net each, not 8,000 (the persistent guard's restore-to-original refund makes it cheap net; R5(a) was −45k, measured −8k for all four); the engine's `_stats` ring costs **96,000 per liquidation for a deployment's first 500 liquidations** and ≈ 26,000 after it wraps (R6 said 30k) and `lastLiquidationTimestampForAsset` must NOT be dropped (LtvDisco reads it); R8's Debt round-trip merge is worth ≈ 1.5k, not 20k; the `_lastResult` handoff is confirmed at 30.7k.

**Why the neutral lane stops here.** Everything left either changes something observable (the big items: stats ring 96k, result handoff 31k, write-only `repayPropagation` 17k, price memoisation ~50k on real adapters, Debt invariant check 13k, event diet ~20k — decisions D1–D14) or needs bytes on `Cdp`, which measures 54,518 B and is size-gated (three proven Cdp items worth ≈ 8k are parked behind policy question P1). Candidates measured and rejected on bytes-per-gas: LiqQueue config re-reads (≤ 700 gas for the last 95 B of headroom), escrow no-op guard (+11 B for ~200 gas), three of four engine config pairs (their setters have no upper bound, so narrowing would change accepted inputs → D14).

**Measurement lessons added to the harness notes** (`gas-audit/N1-PROGRESS.md`…`N3-PROGRESS.md`): the `--isolate` snapshot is already net of refunds (subtracting the recorded refund again flips signs); under via-IR at `runs = 200` size deltas are not additive (one hoisted local alone cost +385 B, inside a configuration +66 B) — select and measure configurations; `out/` and `cache/` are tracked here, and restoring them forces a full 13-minute rebuild and makes artifact-derived sizes stale (`audit/size-baseline.txt` matches those stale committed artifacts, not master's source).

**Found on the way, not gas** (details in `GAS_DECISIONS.md`): the `updateQueue` grow re-init defect (fixed on the isolated branch `fix/liqqueue-updatequeue-grow-reinit`, `fb1b778d`); the LiqQueue invariant suite was vacuous for liquidations because `setUp` never initialised the queue (fixed test-only, `b7bac6fd`, and the R1 invariants now hold under real fuzzed liquidations at depth 400); the spec's bid-sum tightness bound is not a true invariant — measured drift ≤ 1 wei per accrual, replaced test-side by a ghost-bounded bound (`30cc223d`).

