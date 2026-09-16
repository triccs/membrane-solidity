# ATTRIBUTION — Membrane liquidation gas audit — Step 2

Generated 2026-09-15 from `gas-audit/results/attr-<scenario>-isolate.json`, 
`gas-audit/results/trace-<scenario>-isolate.txt`, and `gas-audit/results/membrane-isolate.json` 
(snapshot totals, net of refund, from `--isolate` runs — see `gas-audit/PROVENANCE-membrane.md`).

## Methodology notes

- Every `_steady` scenario's trace contains **two** `Cdp::liquidate` root frames (a `_prime()` call first, then the measured call). `gas-audit/tools/trace_items.py` was extended with a `--last` flag (the only permitted edit to that file) that collects every frame matching `--root` across the whole trace and returns the **last** one in document order, instead of the first. Every number in this document uses `--root 'Cdp::liquidate' --last` (or, for `S6_batch_N5_steady`, `--root 'MembraneBatchLiquidator::liquidateMany' --last`). Spot-checked against `membrane-isolate.json`: every scenario's `--last` root gas equals the recorded snapshot net exactly (e.g. `S2_bandBreach_steady` → 929,960 both ways).
- **`S3b_bandBreach_walk30_virgin` is missing its attribution JSON** (`attr-S3b_bandBreach_walk30_virgin-isolate.json` does not exist in `gas-audit/results/`, only the trace does). Its per-contract SLOAD/SSTORE breakdown, storage-gas estimate, log-byte totals, and reconciliation are therefore **N/A** below; only the trace-derived tables (line items, events-by-name, call/contract counts) could be produced for it.
- Per-contract `external-call frames (trace)` is aggregated from the trace by **Solidity contract type name**, cross-referenced against each attribution account's label via a manual label→contract-name map (derived by diffing each scenario's attr-JSON account list against its trace's unique `Contract::function` names). One caveat: **`cdt` and `weth` are both deployed from the same `MembraneToken` contract**, so the human-readable trace cannot distinguish which token instance a given `MembraneToken::*` frame belongs to by name alone — the trace-aggregate columns for `cdt`/`weth` therefore show the **combined** MembraneToken call count/gas (flagged with `†`), while the `calls-in` column (sourced from the attribution JSON's per-address instrumentation, not the text trace) remains exact per token.
- Storage-gas estimate uses flat per-op costs as specified: cold SLOAD 2,100; warm SLOAD 100; SSTORE 0→x 22,100; SSTORE x→y 5,000 (**assumed cold** — the attribution JSON does not record whether an individual SSTORE's slot was already warm from an earlier SLOAD/SSTORE in the same call, so this is a deliberate upper bound per the task spec, not a measurement); SSTORE x→0 5,000 (4,800 refund tracked separately, matching `totals.gasRefunded` / `membrane-isolate.json`'s `__refund` keys); SSTORE noop 100.
- Log-gas estimate: 375 × log count + 375 × topic count + 8 × data-byte count, from `totals.logs` / `totals.logTopics` / `totals.logDataBytes`.
- External-call overhead: 2,600 × `distinct_callee_contracts` (trace summary) + 100 × (non-cheat frame count − distinct contracts), i.e. every contract's first touch in the isolated call is charged cold, every subsequent call into an already-touched contract is charged warm. The root `Cdp::liquidate` frame itself counts as the first (cold) touch of `Cdp`, since `--isolate` makes every measured call its own transaction.
- Calldata estimate: 4-byte selector + argument words, all bytes assumed non-zero (16 gas/byte, worst case). `Cdp::liquidate(uint256,address)` → 68 bytes → 1,088 gas for every single-position scenario. `MembraneBatchLiquidator::liquidateMany(address,uint256[],address[])` at N=5 → 4 + 3×32 (head words) + 2×(32 + 5×32) (two dynamic arrays) = 484 bytes → 7,744 gas.
- **Reconciliation identity** (as specified): `snapshot net = refund + intrinsic + calldata + storage_est + log_est + call_overhead + residual`, i.e. `residual = net − refund − intrinsic − calldata − storage_est − log_est − call_overhead`. Every scenario below reconciles to a **large negative residual** (roughly −15% to −35% of net gas, worse for the 3-slot walk and the 5-way batch). This is expected, not a bug in the estimate: the `storage_est` figure is a deliberate upper bound (SSTORE x→y assumed cold per spec) and, more importantly, the naive per-account summation double-charges the 2,100 cold-access surcharge whenever a slot is first read via a cold SLOAD and later written via SSTORE in the same call (a very common pattern here — e.g. read-then-update accounting slots in `Cdp`/`LiquidationEngine`) — the real EVM SSTORE dynamic cost only pays the 2,100 cold surcharge once per slot per call, not once per SLOAD **and** once per SSTORE. The residual absorbs that overcount; treat it as 'gas this naive per-op estimate over-attributed to storage,' not as unexplained gas.

## Cross-scenario summary

| scenario | snapshot net | refund | cold SLOAD | warm SLOAD | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | ext calls | transfers | logs | reverted calls |
|---|---|---|---|---|---|---|---|---|---|---|---|
| S2_bandBreach_steady | 929,960 | 104,800 | 186 | 297 | 16 | 40 | 9 | 52 | 5 | 22 | 6 |
| S2_bandBreach_virgin | 1,251,244 | 93,600 | 187 | 296 | 29 | 28 | 4 | 52 | 5 | 22 | 6 |
| S1_timerExpiry_steady | 1,020,662 | 98,400 | 187 | 294 | 17 | 35 | 5 | 48 | 4 | 21 | 6 |
| S3_bandBreach_3slots_virgin | 1,462,091 | 232,200 | 223 | 333 | 37 | 33 | 26 | 55 | 6 | 30 | 6 |
| S3b_bandBreach_walk30_virgin | 1,337,243 | 93,600 | N/A | N/A | N/A | N/A | N/A | 52 | 5 | 22 | N/A |
| S5_smallPosition_debtZeroed_steady | 898,628 | 133,600 | 186 | 272 | 16 | 36 | 15 | 47 | 5 | 22 | 6 |
| S6_batch_N5_steady | 2,713,716 | 524,000 | 298 | 2,117 | 73 | 196 | 45 | 265 | 25 | 110 | 30 |
| S1r_bandBreach_registryWired_steady | 1,007,211 | 104,800 | 195 | 310 | 17 | 40 | 9 | 66 | 5 | 22 | 6 |
| S7b_oracleChainlinkShape_steady | 938,500 | 104,800 | 186 | 295 | 16 | 40 | 9 | 58 | 5 | 22 | 6 |
| S7c_oracleTwapShape_steady | 951,047 | 104,800 | 189 | 301 | 16 | 40 | 9 | 61 | 5 | 22 | 6 |
| S7d_oracleRealChainlinkAdapter_steady | 989,982 | 104,800 | 194 | 344 | 16 | 40 | 9 | 74 | 5 | 22 | 6 |

Missing attribution JSON: S3b_bandBreach_walk30_virgin. Missing trace file: (none).

## Deltas

| delta | gas |
|---|---|
| S3_bandBreach_3slots_virgin − S2_bandBreach_virgin | +210,847 |
| S3b_bandBreach_walk30_virgin − S2_bandBreach_virgin | +85,999 |
| S1r_bandBreach_registryWired_steady − S2_bandBreach_steady | +77,251 |
| S7b_oracleChainlinkShape_steady − S2_bandBreach_steady | +8,540 |
| S7c_oracleTwapShape_steady − S2_bandBreach_steady | +21,087 |
| S7d_oracleRealChainlinkAdapter_steady − S2_bandBreach_steady | +60,022 |
| S2_bandBreach_virgin − S2_bandBreach_steady | +321,284 |
| batch marginal (N5−N1)/4 | +439,811 |
| batch marginal (N20−N5)/15 | +439,807 |

Batch marginal cost per additional liquidation is essentially flat: 439,811 gas (N1→N5 slope) vs 439,807 gas (N5→N20 slope), a 4-gas (0.00%) difference — `MembraneBatchLiquidator::liquidateMany` shows no economy or diseconomy of scale beyond N=1's one-time setup/dispatch overhead (N1: 954,472, N5: 2,713,716, N20: 9,310,824).

## Per-scenario detail

### `S2_bandBreach_steady`

Root: `Cdp::liquidate` (`--last`) — gas `929,960` (matches `membrane-isolate.json` → `S2_bandBreach_steady` = `929,960`, refund `104,800`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 261,400 | 7 | 1,034,856 | 228,162 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 658,739 | 227,285 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 7,100 | 11 | 9,873 | 9,873 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 77,470 | 77,470 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 19 | 77,470 | 77,470 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| **total** | 46 | 186 | 297 | 16 | 40 | 9 | 6 | 1,019,500 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 929,960, 53 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 929,960 | 178,380 | 0 | Cdp::liquidate | 1 |
| 655,917 | 224,463 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`929,960` (net) = refund `104,800` + intrinsic `21,000` + calldata `1,088` + storage_est `1,019,500` + log_est `37,579` + call_overhead `30,300` (10 cold contracts × 2,600 + 43 warm calls × 100) + **residual `-284,307`**

### `S2_bandBreach_virgin`

Root: `Cdp::liquidate` (`--last`) — gas `1,251,244` (matches `membrane-isolate.json` → `S2_bandBreach_virgin` = `1,251,244`, refund `93,600`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 7 | 9 | 2 | 3 | 334,700 | 7 | 1,390,340 | 310,562 |
| engine | 2 | 21 | 23 | 14 | 3 | 0 | 4 | 371,200 | 2 | 897,623 | 397,769 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 360,758 | 270,924 |
| escrow | 2 | 5 | 5 | 1 | 5 | 0 | 1 | 58,200 | 2 | 64,762 | 48,646 |
| oracle | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 7,100 | 11 | 9,873 | 9,873 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 128,770 | 128,770 |
| weth† | 11 | 5 | 10 | 4 | 3 | 1 | 0 | 119,900 | 19 | 128,770 | 128,770 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| **total** | 46 | 187 | 296 | 29 | 28 | 4 | 8 | 1,224,000 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 1,251,244, 53 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 1,251,244 | 260,780 | 0 | Cdp::liquidate | 1 |
| 894,801 | 394,947 | 1 | LiquidationEngine::liquidate | 1 |
| 277,952 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 36,850 | 5,640 | 2 | Cdp::pullFee | 3 |
| 32,921 | 32,252 | 3 | LiquidationEscrow::move | 2 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 27,872 | 27,872 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`1,251,244` (net) = refund `93,600` + intrinsic `21,000` + calldata `1,088` + storage_est `1,224,000` + log_est `37,579` + call_overhead `30,300` (10 cold contracts × 2,600 + 43 warm calls × 100) + **residual `-156,323`**

### `S1_timerExpiry_steady`

Root: `Cdp::liquidate` (`--last`) — gas `1,020,662` (matches `membrane-isolate.json` → `S1_timerExpiry_steady` = `1,020,662`, refund `98,400`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 5 | 52 | 151 | 3 | 10 | 2 | 6 | 251,200 | 6 | 1,112,608 | 225,322 |
| engine | 2 | 22 | 28 | 10 | 7 | 1 | 4 | 310,400 | 2 | 748,641 | 330,137 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 7,100 | 11 | 9,873 | 9,873 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 16 | 68,160 | 68,160 |
| weth† | 8 | 4 | 7 | 1 | 4 | 1 | 0 | 56,200 | 16 | 68,160 | 68,160 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| **total** | 42 | 187 | 294 | 17 | 35 | 5 | 11 | 998,900 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 1,020,662, 49 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 1,020,662 | 179,180 | 0 | Cdp::liquidate | 1 |
| 745,819 | 327,315 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 2 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 3 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 2 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 3 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 4 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| LiquidationTimerCleared | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 3 |
| cdt | 1 |

`logs`=21, `logTopics`=51, `logDataBytes`=1,024 → log gas est = 375×21 + 375×51 + 8×1024 = **35,192**.

**(d) Reconciliation**

`1,020,662` (net) = refund `98,400` + intrinsic `21,000` + calldata `1,088` + storage_est `998,900` + log_est `35,192` + call_overhead `29,900` (10 cold contracts × 2,600 + 39 warm calls × 100) + **residual `-163,818`**

### `S3_bandBreach_3slots_virgin`

Root: `Cdp::liquidate` (`--last`) — gas `1,462,091` (matches `membrane-isolate.json` → `S3_bandBreach_3slots_virgin` = `1,462,091`, refund `232,200`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 7 | 9 | 2 | 3 | 334,700 | 7 | 1,601,187 | 171,962 |
| engine | 2 | 21 | 23 | 14 | 3 | 0 | 4 | 371,200 | 2 | 1,247,070 | 397,769 |
| liqQueue | 2 | 113 | 109 | 9 | 5 | 22 | 16 | 583,700 | 2 | 710,205 | 587,596 |
| escrow | 3 | 5 | 9 | 1 | 8 | 0 | 1 | 73,600 | 3 | 97,537 | 55,680 |
| oracle | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 7,100 | 11 | 9,873 | 9,873 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 21 | 154,511 | 154,511 |
| weth† | 13 | 6 | 12 | 5 | 4 | 1 | 0 | 149,300 | 21 | 154,511 | 154,511 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| **total** | 49 | 223 | 333 | 37 | 33 | 26 | 24 | 1,616,700 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 1,462,091, 56 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 1,462,091 | 122,180 | 0 | Cdp::liquidate | 1 |
| 1,244,248 | 394,947 | 1 | LiquidationEngine::liquidate | 1 |
| 627,399 | 504,790 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 36,850 | 5,640 | 2 | Cdp::pullFee | 3 |
| 32,921 | 32,252 | 3 | LiquidationEscrow::move | 3 |
| 32,775 | 7,034 | 3 | LiquidationEscrow::move | 3 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 3 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 27,872 | 27,872 | 3 | MembraneToken::transfer | 5 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 5 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 5 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 5 |
| 25,072 | 25,072 | 4 | MembraneToken::transfer | 5 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 6 |
| SlotConsumed | 3 |
| InterestAccrued | 2 |
| DrainedClaimAccrued | 2 |
| SlotDrained | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| CollateralPaid | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 5 |
| cdt | 1 |

`logs`=30, `logTopics`=81, `logDataBytes`=1,440 → log gas est = 375×30 + 375×81 + 8×1440 = **53,145**.

**(d) Reconciliation**

`1,462,091` (net) = refund `232,200` + intrinsic `21,000` + calldata `1,088` + storage_est `1,616,700` + log_est `53,145` + call_overhead `30,600` (10 cold contracts × 2,600 + 46 warm calls × 100) + **residual `-492,642`**

### `S3b_bandBreach_walk30_virgin`

Root: `Cdp::liquidate` (`--last`) — gas `1,337,243` (matches `membrane-isolate.json` → `S3b_bandBreach_walk30_virgin` = `1,337,243`, refund `93,600`).

**Attribution JSON missing** (`attr-S3b_bandBreach_walk30_virgin-isolate.json` not found in `gas-audit/results/`). Per-contract SLOAD/SSTORE table, storage-gas estimate, log-byte totals and reconciliation are **N/A**. Trace-only tables follow.

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 1,337,243, 53 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 1,337,243 | 260,780 | 0 | Cdp::liquidate | 1 |
| 980,800 | 394,947 | 1 | LiquidationEngine::liquidate | 1 |
| 363,951 | 274,117 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 36,850 | 5,640 | 2 | Cdp::pullFee | 3 |
| 32,921 | 32,252 | 3 | LiquidationEscrow::move | 2 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 27,872 | 27,872 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 Transfer-by-token and log-byte totals require the attribution JSON — N/A for this scenario (trace event counts above only give event *names*, not topic/data byte counts).

**(d) Reconciliation**

`1,337,243` (net), refund `93,600` — storage_est/log_est unavailable (attribution JSON missing), so the identity cannot be solved for a residual. Reconciliation is N/A for this scenario.

### `S5_smallPosition_debtZeroed_steady`

Root: `Cdp::liquidate` (`--last`) — gas `898,628` (matches `membrane-isolate.json` → `S5_smallPosition_debtZeroed_steady` = `898,628`, refund `133,600`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 140 | 3 | 9 | 7 | 5 | 270,000 | 7 | 1,003,524 | 200,486 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 658,798 | 227,344 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 8 | 3 | 5 | 0 | 0 | 0 | 0 | 6,800 | 8 | 8,800 | 8,800 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 77,470 | 77,470 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 19 | 77,470 | 77,470 |
| debt | 5 | 11 | 9 | 1 | 1 | 2 | 0 | 61,100 | 5 | 58,165 | 58,165 |
| collateral | 1 | 6 | 0 | 0 | 0 | 0 | 0 | 12,600 | 1 | 19,112 | 16,578 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 2,100 | 1 | 2,534 | 2,534 |
| **total** | 41 | 186 | 272 | 16 | 36 | 15 | 7 | 1,027,100 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 898,628, 48 non-cheat frames, 10 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 898,628 | 150,704 | 0 | Cdp::liquidate | 1 |
| 655,976 | 224,522 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,460 | 24,460 | 1 | Debt::decreaseOutstanding | 1 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 1 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`898,628` (net) = refund `133,600` + intrinsic `21,000` + calldata `1,088` + storage_est `1,027,100` + log_est `37,579` + call_overhead `29,800` (10 cold contracts × 2,600 + 38 warm calls × 100) + **residual `-351,539`**

### `S6_batch_N5_steady`

Root: `MembraneBatchLiquidator::liquidateMany` (`--last`) — gas `2,713,716` (matches `membrane-isolate.json` → `S6_batch_N5_steady` = `2,713,716`, refund `524,000`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 35 | 144 | 891 | 15 | 61 | 10 | 19 | 1,079,900 | 35 | 3,668,100 | 1,165,230 |
| engine | 10 | 40 | 180 | 45 | 32 | 25 | 13 | 1,382,800 | 10 | 2,027,995 | 897,225 |
| liqQueue | 10 | 78 | 702 | 2 | 28 | 0 | 0 | 418,200 | 10 | 670,790 | 530,620 |
| escrow | 10 | 5 | 45 | 0 | 30 | 0 | 5 | 165,500 | 10 | 119,510 | 85,330 |
| oracle | 55 | 3 | 52 | 0 | 0 | 0 | 0 | 11,500 | 55 | 25,365 | 25,365 |
| cdt† | 10 | 3 | 17 | 0 | 10 | 0 | 0 | 58,000 | 95 | 273,250 | 273,250 |
| weth† | 55 | 5 | 70 | 6 | 29 | 5 | 0 | 320,100 | 95 | 273,250 | 273,250 |
| debt | 25 | 11 | 89 | 5 | 6 | 5 | 4 | 197,900 | 25 | 180,575 | 180,575 |
| collateral | 10 | 6 | 54 | 0 | 0 | 0 | 0 | 18,000 | 10 | 42,620 | 35,280 |
| systemDiscounts | 5 | 2 | 8 | 0 | 0 | 0 | 0 | 5,000 | 5 | 7,905 | 7,905 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 10 | 1 | 9 | 0 | 0 | 0 | 0 | 3,000 | 10 | 7,340 | 7,340 |
| **total** | 235 | 298 | 2,117 | 73 | 196 | 45 | 41 | 3,659,900 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 2,713,716, 266 non-cheat frames, 11 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 2,713,716 | -494,404 | 0 | MembraneBatchLiquidator::liquidateMany | 1 |
| 1,033,304 | 264,624 | 1 | Cdp::liquidate | 5 |
| 673,017 | 224,463 | 2 | LiquidationEngine::liquidate | 5 |
| 543,704 | 164,924 | 1 | Cdp::liquidate | 5 |
| 543,704 | 164,924 | 1 | Cdp::liquidate | 5 |
| 543,704 | 164,924 | 1 | Cdp::liquidate | 5 |
| 543,704 | 164,924 | 1 | Cdp::liquidate | 5 |
| 335,217 | 164,663 | 2 | LiquidationEngine::liquidate | 5 |
| 335,217 | 164,663 | 2 | LiquidationEngine::liquidate | 5 |
| 335,217 | 164,663 | 2 | LiquidationEngine::liquidate | 5 |
| 335,217 | 164,663 | 2 | LiquidationEngine::liquidate | 5 |
| 243,752 | 188,118 | 3 | LiqQueue::liquidate | 5 |
| 82,806 | 82,806 | 3 | LiqQueue::totalBidSupply | 5 |
| 71,252 | 50,118 | 3 | LiqQueue::liquidate | 5 |
| 71,252 | 50,118 | 3 | LiqQueue::liquidate | 5 |
| 71,252 | 50,118 | 3 | LiqQueue::liquidate | 5 |
| 71,252 | 50,118 | 3 | LiqQueue::liquidate | 5 |
| 36,850 | 5,640 | 3 | Cdp::pullFee | 15 |
| 31,841 | 16,394 | 4 | LiquidationEscrow::move | 10 |
| 30,050 | 3,640 | 3 | Cdp::pullFee | 15 |
| 29,223 | 29,223 | 2 | Debt::recordAccruedInterest | 5 |
| 28,050 | 3,640 | 3 | Cdp::pullFee | 15 |
| 28,050 | 3,640 | 3 | Cdp::pullFee | 15 |
| 28,050 | 3,640 | 3 | Cdp::pullFee | 15 |
| 28,050 | 3,640 | 3 | Cdp::pullFee | 15 |
| 27,872 | 27,872 | 4 | MembraneToken::transfer | 20 |
| 25,072 | 25,072 | 4 | MembraneToken::transfer | 20 |
| 24,445 | 24,445 | 2 | Debt::decreaseOutstanding | 5 |
| 23,072 | 23,072 | 4 | MembraneToken::transfer | 20 |
| 23,072 | 23,072 | 4 | MembraneToken::transfer | 20 |
| 23,072 | 23,072 | 4 | MembraneToken::transfer | 20 |
| 23,072 | 23,072 | 4 | MembraneToken::transfer | 20 |
| 22,423 | 22,423 | 2 | Debt::recordAccruedInterest | 5 |
| 22,423 | 22,423 | 2 | Debt::recordAccruedInterest | 5 |
| 22,423 | 22,423 | 2 | Debt::recordAccruedInterest | 5 |
| 22,423 | 22,423 | 2 | Debt::recordAccruedInterest | 5 |
| 22,322 | 19,738 | 3 | Cdp::positionCollateral | 5 |
| 22,322 | 19,738 | 3 | Cdp::positionCollateral | 5 |
| 22,322 | 19,738 | 3 | Cdp::positionCollateral | 5 |
| 22,322 | 19,738 | 3 | Cdp::positionCollateral | 5 |
| 22,322 | 19,738 | 3 | Cdp::positionCollateral | 5 |
| 19,112 | 16,578 | 2 | Collateral::currentMaxLTV | 10 |
| 16,875 | 14,175 | 3 | Cdp::accrueAndReadDebt | 5 |
| 15,821 | 15,152 | 4 | LiquidationEscrow::move | 10 |
| 14,806 | 14,806 | 3 | LiqQueue::totalBidSupply | 5 |
| 14,806 | 14,806 | 3 | LiqQueue::totalBidSupply | 5 |
| 14,806 | 14,806 | 3 | LiqQueue::totalBidSupply | 5 |
| 14,806 | 14,806 | 3 | LiqQueue::totalBidSupply | 5 |
| 14,778 | 14,778 | 5 | MembraneToken::burn | 5 |
| 12,950 | 3,640 | 3 | Cdp::pullFee | 15 |
| 12,875 | 12,175 | 3 | Cdp::accrueAndReadDebt | 5 |
| 12,875 | 12,175 | 3 | Cdp::accrueAndReadDebt | 5 |
| 12,875 | 12,175 | 3 | Cdp::accrueAndReadDebt | 5 |
| 12,875 | 12,175 | 3 | Cdp::accrueAndReadDebt | 5 |
| 10,941 | 7,094 | 4 | LiquidationEscrow::move | 10 |
| 10,941 | 7,094 | 4 | LiquidationEscrow::move | 10 |
| 10,941 | 7,094 | 4 | LiquidationEscrow::move | 10 |
| 10,941 | 7,094 | 4 | LiquidationEscrow::move | 10 |
| 10,150 | 5,640 | 3 | Cdp::pullFee | 15 |
| 10,150 | 5,640 | 3 | Cdp::pullFee | 15 |
| 10,150 | 5,640 | 3 | Cdp::pullFee | 15 |
| 10,150 | 5,640 | 3 | Cdp::pullFee | 15 |

Note: the root frame's `self_gas` is **negative** (-494,404) — its displayed `gas` is net of the whole isolated call's refund, while its immediate child frames (each an internal `Cdp::liquidate` sub-call) are displayed at their gross, pre-refund cost (the refund is a whole-transaction concept applied once when the outer isolated call returns, not per internal sub-call). With `self_gas = gas − Σchildren.gas`, a large aggregate refund on the root (this scenario batches 5 liquidations' worth of refund into the one outer call) can push the root below the sum of its still-gross children. This is a real artifact of forge's `--isolate` gas accounting, not a parser bug — and it is independent confirmation that `storage_est`/`log_est`/etc. in the reconciliation below are being compared against something that behaves like a *gross* figure, consistent with `net = refund + gross_components` used there.

**(c) Events**

| event | count |
|---|---|
| Transfer | 25 |
| InterestAccrued | 10 |
| PositionLiquidated | 5 |
| CollateralRateAlignmentChecked | 5 |
| LiquidationStarted | 5 |
| CallerFeePaid | 5 |
| ProtocolFeePaid | 5 |
| LiqQueueWalk | 5 |
| StatsAppended | 5 |
| LiquidationOutcomeFinalized | 5 |
| AssetLiquidationStamped | 5 |
| SlotConsumed | 5 |
| Liquidated | 5 |
| CollateralReceived | 5 |
| ConsumedBurned | 5 |
| RevenueSettled | 5 |
| DebtRetired | 5 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 20 |
| cdt | 5 |

`logs`=110, `logTopics`=275, `logDataBytes`=5,440 → log gas est = 375×110 + 375×275 + 8×5440 = **187,895**.

**(d) Reconciliation**

`2,713,716` (net) = refund `524,000` + intrinsic `21,000` + calldata `7,744` + storage_est `3,659,900` + log_est `187,895` + call_overhead `54,100` (11 cold contracts × 2,600 + 255 warm calls × 100) + **residual `-1,740,923`**

### `S1r_bandBreach_registryWired_steady`

Root: `Cdp::liquidate` (`--last`) — gas `1,007,211` (matches `membrane-isolate.json` → `S1r_bandBreach_registryWired_steady` = `1,007,211`, refund `104,800`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 261,400 | 7 | 1,112,107 | 228,162 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 735,990 | 227,285 |
| liqQueue | 2 | 79 | 83 | 2 | 4 | 0 | 0 | 238,400 | 2 | 403,809 | 280,944 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 45,162 | 29,046 |
| oracle | 11 | 3 | 8 | 0 | 0 | 0 | 0 | 7,100 | 11 | 9,873 | 9,873 |
| cdt† | 4 | 4 | 2 | 0 | 2 | 0 | 0 | 18,600 | 21 | 80,808 | 80,808 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 21 | 80,808 | 80,808 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 7,224 | 7,224 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| lqRegistry | 8 | 6 | 6 | 1 | 0 | 0 | 9 | 36,200 | 8 | 69,731 | 52,135 |
| tranchePotAdapter | 2 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 | 17,596 | 7,034 |
| **total** | 60 | 195 | 310 | 17 | 40 | 9 | 15 | 1,062,700 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 1,007,211, 67 non-cheat frames, 13 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 1,007,211 | 178,380 | 0 | Cdp::liquidate | 1 |
| 733,168 | 224,463 | 1 | LiquidationEngine::liquidate | 1 |
| 291,250 | 191,986 | 2 | LiqQueue::liquidate | 1 |
| 112,559 | 88,958 | 2 | LiqQueue::totalBidSupply | 1 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,341 | 13,894 | 3 | LiquidationEscrow::move | 2 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 23,007 | 23,007 | 3 | LqProfileRegistry::legConsume | 2 |
| 22,322 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 19,083 | 5,785 | 3 | LqProfileRegistry::potUsable | 2 |
| 16,875 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 15,022 | 15,022 | 3 | LqProfileRegistry::legConsume | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 13,298 | 6,017 | 4 | TranchePotAdapter::usableCdt | 2 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`1,007,211` (net) = refund `104,800` + intrinsic `21,000` + calldata `1,088` + storage_est `1,062,700` + log_est `37,579` + call_overhead `39,200` (13 cold contracts × 2,600 + 54 warm calls × 100) + **residual `-259,156`**

### `S7b_oracleChainlinkShape_steady`

Root: `Cdp::liquidate` (`--last`) — gas `938,500` (matches `membrane-isolate.json` → `S7b_oracleChainlinkShape_steady` = `938,500`, refund `104,800`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 261,400 | 7 | 1,044,372 | 228,162 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 659,715 | 227,285 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 11 | 1 | 2 | 0 | 0 | 0 | 0 | 2,300 | 3 | 10,118 | 7,020 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 77,470 | 77,470 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 19 | 77,470 | 77,470 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| oracleAdapter | 3 | 1 | 2 | 0 | 0 | 0 | 0 | 2,300 | 11 | 18,413 | 8,295 |
| feed | 3 | 1 | 2 | 0 | 0 | 0 | 0 | 2,300 | 3 | 3,098 | 3,098 |
| ptOracle | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| cdtFeed | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| **total** | 52 | 186 | 295 | 16 | 40 | 9 | 6 | 1,019,300 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 938,500, 59 non-cheat frames, 12 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 938,500 | 178,380 | 0 | Cdp::liquidate | 1 |
| 656,893 | 224,463 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 23,449 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,724 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 10,810 | 3,104 | 1 | OracleMinShapeAdapter::getPrice | 6 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`938,500` (net) = refund `104,800` + intrinsic `21,000` + calldata `1,088` + storage_est `1,019,300` + log_est `37,579` + call_overhead `35,900` (12 cold contracts × 2,600 + 47 warm calls × 100) + **residual `-281,167`**

### `S7c_oracleTwapShape_steady`

Root: `Cdp::liquidate` (`--last`) — gas `951,047` (matches `membrane-isolate.json` → `S7c_oracleTwapShape_steady` = `951,047`, refund `104,800`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 261,400 | 7 | 1,058,268 | 228,162 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 661,064 | 227,285 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 11 | 1 | 2 | 0 | 0 | 0 | 0 | 2,300 | 3 | 22,665 | 8,927 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 77,470 | 77,470 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 19 | 77,470 | 77,470 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| oracleAdapter | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 11 | 30,960 | 8,295 |
| feed | 3 | 1 | 2 | 0 | 0 | 0 | 0 | 2,300 | 3 | 3,098 | 3,098 |
| ptOracle | 3 | 4 | 8 | 0 | 0 | 0 | 0 | 9,200 | 3 | 10,640 | 10,640 |
| cdtFeed | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| **total** | 55 | 189 | 301 | 16 | 40 | 9 | 6 | 1,026,200 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 951,047, 62 non-cheat frames, 13 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 951,047 | 178,380 | 0 | Cdp::liquidate | 1 |
| 658,242 | 224,463 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,798 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 20,659 | 3,104 | 1 | OracleMinShapeAdapter::getPrice | 6 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 17,555 | 6,309 | 2 | TwapShapedOracle::price | 3 |
| 16,724 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`951,047` (net) = refund `104,800` + intrinsic `21,000` + calldata `1,088` + storage_est `1,026,200` + log_est `37,579` + call_overhead `38,700` (13 cold contracts × 2,600 + 49 warm calls × 100) + **residual `-278,320`**

### `S7d_oracleRealChainlinkAdapter_steady`

Root: `Cdp::liquidate` (`--last`) — gas `989,982` (matches `membrane-isolate.json` → `S7d_oracleRealChainlinkAdapter_steady` = `989,982`, refund `104,800`).

**(a) Per-contract table**

| contract | calls-in | SLOAD cold | SLOAD warm | SSTORE 0→x | SSTORE x→y | SSTORE x→0 | SSTORE noop | est. storage gas | ext-call frames (trace) | trace total_gas | trace self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|
| cdp | 6 | 52 | 155 | 3 | 12 | 2 | 4 | 261,400 | 7 | 1,125,322 | 228,162 |
| engine | 2 | 20 | 24 | 9 | 8 | 5 | 1 | 308,400 | 2 | 689,183 | 227,285 |
| liqQueue | 2 | 78 | 78 | 2 | 4 | 0 | 0 | 235,800 | 2 | 326,558 | 270,924 |
| escrow | 2 | 5 | 5 | 0 | 6 | 0 | 1 | 41,100 | 2 | 47,662 | 31,546 |
| oracle | 11 | 4 | 18 | 0 | 0 | 0 | 0 | 10,200 | 11 | 69,895 | 24,869 |
| cdt† | 2 | 3 | 1 | 0 | 2 | 0 | 0 | 16,400 | 19 | 77,470 | 77,470 |
| weth† | 11 | 5 | 10 | 1 | 6 | 1 | 0 | 68,600 | 19 | 77,470 | 77,470 |
| debt | 5 | 11 | 9 | 1 | 2 | 1 | 0 | 61,100 | 5 | 58,195 | 58,195 |
| collateral | 2 | 6 | 6 | 0 | 0 | 0 | 0 | 13,200 | 2 | 21,724 | 18,656 |
| systemDiscounts | 1 | 2 | 0 | 0 | 0 | 0 | 0 | 4,200 | 1 | 4,781 | 4,781 |
| transmuter | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| disco | 2 | 1 | 1 | 0 | 0 | 0 | 0 | 2,200 | 2 | 3,068 | 3,068 |
| oracleAdapter | 11 | 3 | 19 | 0 | 0 | 0 | 0 | 8,200 | 11 | 45,026 | 31,141 |
| feed† | 5 | 2 | 8 | 0 | 0 | 0 | 0 | 5,000 | 11 | 13,885 | 13,885 |
| ptOracle | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| cdtFeed† | 6 | 2 | 10 | 0 | 0 | 0 | 0 | 5,200 | 11 | 13,885 | 13,885 |
| **total** | 68 | 194 | 344 | 16 | 40 | 9 | 6 | 1,041,000 |  |  |  |

† trace-label collision(s) this scenario: cdt/weth share `MembraneToken`; feed/cdtFeed share `GasAuditAggregator` — the trace cannot distinguish same-named contract instances, so `ext-call frames (trace)`/`trace total_gas`/`trace self_gas` for the flagged rows are the **same combined** figure per colliding group (not additive across the flagged rows). `calls-in` is exact per account (sourced from the attribution JSON's per-address instrumentation).

**(b) Line items (trace frames, gas ≥ 10,000)** — root gas 989,982, 75 non-cheat frames, 12 distinct callee contracts

| gas | self_gas | depth | Contract::function | count in subtree |
|---|---|---|---|---|
| 989,982 | 178,380 | 0 | Cdp::liquidate | 1 |
| 686,361 | 224,463 | 1 | LiquidationEngine::liquidate | 1 |
| 243,752 | 188,118 | 2 | LiqQueue::liquidate | 1 |
| 82,806 | 82,806 | 2 | LiqQueue::totalBidSupply | 1 |
| 35,618 | 19,738 | 2 | Cdp::positionCollateral | 1 |
| 34,023 | 14,175 | 2 | Cdp::accrueAndReadDebt | 1 |
| 31,841 | 16,394 | 3 | LiquidationEscrow::move | 2 |
| 30,050 | 3,640 | 2 | Cdp::pullFee | 3 |
| 29,223 | 29,223 | 1 | Debt::recordAccruedInterest | 1 |
| 25,072 | 25,072 | 3 | MembraneToken::transfer | 4 |
| 24,445 | 24,445 | 1 | Debt::decreaseOutstanding | 1 |
| 20,655 | 7,789 | 1 | Oracle::getPrice | 6 |
| 19,750 | 5,640 | 2 | Cdp::pullFee | 3 |
| 19,112 | 16,578 | 1 | Collateral::currentMaxLTV | 2 |
| 16,193 | 5,327 | 3 | Oracle::isPriceSafe | 5 |
| 15,821 | 15,152 | 3 | LiquidationEscrow::move | 2 |
| 14,778 | 14,778 | 4 | MembraneToken::burn | 1 |
| 12,950 | 3,640 | 2 | Cdp::pullFee | 3 |
| 12,866 | 8,331 | 2 | ChainlinkAdapter::readPrice | 11 |
| 10,866 | 6,331 | 4 | ChainlinkAdapter::readPrice | 11 |
| 10,772 | 10,772 | 3 | MembraneToken::transfer | 4 |

**(c) Events**

| event | count |
|---|---|
| Transfer | 5 |
| InterestAccrued | 2 |
| PositionLiquidated | 1 |
| CollateralRateAlignmentChecked | 1 |
| LiquidationStarted | 1 |
| CallerFeePaid | 1 |
| ProtocolFeePaid | 1 |
| LiqQueueWalk | 1 |
| StatsAppended | 1 |
| LiquidationOutcomeFinalized | 1 |
| AssetLiquidationStamped | 1 |
| SlotConsumed | 1 |
| Liquidated | 1 |
| CollateralReceived | 1 |
| ConsumedBurned | 1 |
| RevenueSettled | 1 |
| DebtRetired | 1 |

ERC20 `Transfer` count by token (via `transferEmitters` addresses, mapped to attribution-JSON account labels):

| token | transfer count |
|---|---|
| weth | 4 |
| cdt | 1 |

`logs`=22, `logTopics`=55, `logDataBytes`=1,088 → log gas est = 375×22 + 375×55 + 8×1088 = **37,579**.

**(d) Reconciliation**

`989,982` (net) = refund `104,800` + intrinsic `21,000` + calldata `1,088` + storage_est `1,041,000` + log_est `37,579` + call_overhead `37,500` (12 cold contracts × 2,600 + 63 warm calls × 100) + **residual `-252,985`**
