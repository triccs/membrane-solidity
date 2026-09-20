# Morpho Blue Liquidation — Step-2 Gas Attribution

Companion to `ATTRIBUTION-membrane.md` (not present in this tree at generation time; no existing column layout to mirror, so the format below follows the Step-2 task spec directly). Inputs: `attr-morpho-<scenario>-isolate.json` (per-account cold/warm SLOAD + SSTORE-transition counts, via `vm.record()`), `trace-morpho-<scenario>-isolate.txt` parsed with `gas-audit/tools/trace_items.py` (unmodified; imported as a library here, not edited), and `gas-audit/morpho/results-isolate.json` (snapshot net gas + refund per scenario, via `vm.snapshotGasLastCall`/`vm.snapshotValue`).

## Method notes / schema surprises

1. **No `attr-morpho-*-isolate.json` exists for `M5_fullClose_noBadDebt` or `M7b_oracleChainlinkShape`.**
   Only their trace files were produced. Their rows in the cross-scenario summary below carry `N/A`
   for the per-contract SLOAD/SSTORE columns (no `vm.record()` capture available); `ext calls`,
   `transfers`, `logs`, `reverted calls` are instead derived directly from `trace_items.py`'s parse of
   their trace files (frame count, `emit` counts). This also means the `M7b−M1_cold` and `M5b−M5`
   deltas below are storage-column-incomplete (marked accordingly).
2. **`ERC20Mock` is the type name for *both* `loanToken` and `collateralToken`** (same bytecode,
   different deployed address) — forge's trace renderer never annotates a call frame's own callee
   address, only argument addresses, and neither token address is `vm.label`'d. Per-contract-instance
   attribution of `ERC20Mock` trace frames (used for the "trace frames into it / trace total_gas /
   self_gas" columns below) was resolved by matching each `transfer`/`transferFrom` call's transferred
   amount against the nearest-ancestor `Liquidate` event's `seizedAssets` (→ `collateralToken`) or
   `repaidAssets` (→ `loanToken`) fields — this reproduces every `attr-*.json` account's `callsIn`
   count **exactly**, across all 6 fully-attributed scenarios (0 unresolved frames), including inside
   the M7 callback/StubSwap subtree and all 5 iterations of the M6 batch, so it is taken as validated
   rather than a guess.
3. **The per-contract row for the scenario's own root contract (`morpho` for M1/M5b/M7c, `batch` for
   M6, `callback` for M7) intentionally excludes the root frame itself** from "trace frames into it /
   trace total_gas / self_gas" (consistent with `attr-*.json`'s own `callsIn` convention — e.g. `morpho`
   always shows `callsIn:0` for a directly-invoked `Morpho::liquidate`). The root call's own gas/self_gas
   is instead reported once, in the scenario header.
4. **The reconciliation's flat per-occurrence SSTORE pricing (as specified — 22100 / 5000 / 5000 /
   100 per zero→nonzero / nonzero→nonzero / nonzero→zero / noop *occurrence*) does not model EIP-2200's
   same-slot-same-tx "dirty slot" discount**: a second SSTORE to an *already-dirtied* slot within the
   same call (e.g. `_accrueInterest` and `liquidate` both touching `totalBorrowAssets`/`totalSupplyShares`)
   costs only 100 gas in the real EVM, not another full 5000/22100. `attr-*.json` doesn't expose a
   per-slot dirty flag to correct for this, so `storage_est` measurably overshoots the real component
   cost in write-heavy scenarios. Symptom: for `M1_partial_cold`, `storage_est(morpho)=45300` fits
   comfortably under `morpho`'s own self_gas (73467); for `M5b_fullClose_badDebt`,
   `storage_est(morpho)=66000` **exceeds** `morpho`'s own self_gas (62150) — impossible if it were a
   pure subset, so the flat pricing is provably over-attributing there. Net effect on the reconciliation
   residual below: strongly negative and roughly -17% of snapshot net for the three non-write-heavy
   scenarios (M1_cold, M1_adaptiveIrm, M7c) but -57% to -67% for the three write-heavier ones (M5b, M6,
   M7 — extra bad-debt zeroing / batched iterations / callback repayment all add repeat writes to
   already-touched slots).
5. **`snapshot net` (`vm.snapshotGasLastCall`) is the call's own *gross* reported gas**, not net-of-refund
   — the refund is a separately-tracked memo value (`vm.snapshotValue(..., "__refund", ...)`) that is
   only ever applied at the very end of a real top-level transaction, capped at 1/5 of gas used. The
   spec's reconciliation formula adds `refund` back in on the modeled side for exactly this reason (gross
   = refund-inclusive); read it as "what this call's real EVM-charged components summed to", not as
   "snapshot net minus refund equals X".
6. **Adding the spec's `21,000 intrinsic` + calldata-gas terms to the model is a genuine overshoot for an
   *internal* call** (intrinsic and calldata costs are only ever charged once, at the outer transaction
   boundary — they cannot literally be part of an internal `Morpho::liquidate()` call's own gas
   consumption). Dropping those two terms tightens the residual to +4.8% to +5.7% of snapshot net for
   the three non-write-heavy scenarios (a plausible "everything else: dispatch, ABI decode, arithmetic"
   remainder) — see the `tight_residual_excl_intrinsic_calldata` field alongside each scenario's
   reconciliation line and in the JSON companion file. This is reported as a diagnostic, not a
   substitute: the file still reports the literal spec'd formula as the primary reconciliation line
   per scenario.
7. `MorphoBatchLiquidator::liquidateMany` and `MorphoCallbackLiquidator::liquidate` do not share
   `Morpho::liquidate`'s 5-field-`MarketParams` + `borrower` + `seizedAssets` + `repaidShares` + `data`
   calldata shape (batch takes an `address[]` of borrowers instead of one `borrower`+`repaidShares`+
   `data`; the callback wrapper takes only `MarketParams` + `borrower` + `seizedAssets`, no
   `repaidShares`/`data` at all) — the spec's own "4 + 9×32 bytes" worked example is for plain
   `liquidate` only. Their calldata estimates below were derived the same way (byte-exact from the
   actual argument values forge printed for that scenario's root call) but word-count differs from 9;
   see each scenario's reconciliation `calldata_bytes`/notes.

## Scenario: `M1_partial_cold`

Root frame: `Morpho::liquidate`  —  gas=107433  self_gas=73467

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho *(root; see header)* | 0 | 4 | 19 | 0 | 7 | 0 | 0 | 45300 | 0 | 0 | 0 | 0 |
| loanToken | 1 | 3 | 2 | 0 | 3 | 0 | 0 | 21500 | 0 | 1 | 18068 | 18068 |
| collateralToken | 1 | 2 | 1 | 0 | 2 | 0 | 0 | 14300 | 0 | 1 | 12588 | 12588 |
| oracle | 1 (static:1) | 1 | 0 | 0 | 0 | 0 | 0 | 2100 | 0 | 1 | 2266 | 2266 |
| irm | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 1044 | 1044 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 107433 | 73467 | 0 | Morpho::liquidate | 1 |
| 18068 | 18068 | 1 | ERC20Mock::transferFrom | 1 |
| 12588 | 12588 | 1 | ERC20Mock::transfer | 1 |
| 2266 | 2266 | 1 | OracleMock::price | 1 |
| 1044 | 1044 | 1 | IrmMock::borrowRate | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 2 |
| AccrueInterest | 1 |
| Liquidate | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 1 |
| loanToken | 1 |


log-gas estimate = 375×logs(4) + 375×topics(12) + 8×dataBytes(320) = **8560 gas**  (attr totals: `erc20TransferLogs`=2, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M1_partial_cold`) = **107433** = refund(0) + intrinsic(21000) + calldata_est(2596, 292B: 173z/119nz) + Σstorage_est(83200) + Σlog_est(8560) + call_overhead(10400; 4 cold callee(s) × 2600 + 0 warm call(s) × 100) + **residual(-18323)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **5273** (4.9% of snapshot net)._

calldata notes: empty bytes data (collapsed to 1 word per spec)


## Scenario: `M1_partial_adaptiveIrm`

Root frame: `Morpho::liquidate`  —  gas=116528  self_gas=73467

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho *(root; see header)* | 0 | 4 | 19 | 0 | 7 | 0 | 0 | 45300 | 0 | 0 | 0 | 0 |
| loanToken | 1 | 3 | 2 | 0 | 3 | 0 | 0 | 21500 | 0 | 1 | 18068 | 18068 |
| collateralToken | 1 | 2 | 1 | 0 | 2 | 0 | 0 | 14300 | 0 | 1 | 12588 | 12588 |
| oracle | 1 (static:1) | 1 | 0 | 0 | 0 | 0 | 0 | 2100 | 0 | 1 | 2266 | 2266 |
| irm | 1 | 1 | 0 | 0 | 1 | 0 | 0 | 7100 | 0 | 1 | 10139 | 10139 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 116528 | 73467 | 0 | Morpho::liquidate | 1 |
| 18068 | 18068 | 1 | ERC20Mock::transferFrom | 1 |
| 12588 | 12588 | 1 | ERC20Mock::transfer | 1 |
| 10139 | 10139 | 1 | AdaptiveCurveIrm::borrowRate | 1 |
| 2266 | 2266 | 1 | OracleMock::price | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 2 |
| AccrueInterest | 1 |
| Liquidate | 1 |
| BorrowRateUpdate | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 1 |
| loanToken | 1 |


log-gas estimate = 375×logs(5) + 375×topics(14) + 8×dataBytes(384) = **10197 gas**  (attr totals: `erc20TransferLogs`=2, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M1_partial_adaptiveIrm`) = **116528** = refund(0) + intrinsic(21000) + calldata_est(2596, 292B: 173z/119nz) + Σstorage_est(90300) + Σlog_est(10197) + call_overhead(10400; 4 cold callee(s) × 2600 + 0 warm call(s) × 100) + **residual(-17965)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **5631** (4.8% of snapshot net)._

calldata notes: empty bytes data (collapsed to 1 word per spec)


## Scenario: `M5b_fullClose_badDebt`

Root frame: `Morpho::liquidate`  —  gas=96116  self_gas=62150

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho *(root; see header)* | 0 | 4 | 26 | 0 | 9 | 2 | 0 | 66000 | 9600 | 0 | 0 | 0 |
| loanToken | 1 | 3 | 2 | 0 | 3 | 0 | 0 | 21500 | 0 | 1 | 18068 | 18068 |
| collateralToken | 1 | 2 | 1 | 0 | 1 | 1 | 0 | 14300 | 4800 | 1 | 12588 | 12588 |
| oracle | 1 (static:1) | 1 | 0 | 0 | 0 | 0 | 0 | 2100 | 0 | 1 | 2266 | 2266 |
| irm | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 1044 | 1044 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 96116 | 62150 | 0 | Morpho::liquidate | 1 |
| 18068 | 18068 | 1 | ERC20Mock::transferFrom | 1 |
| 12588 | 12588 | 1 | ERC20Mock::transfer | 1 |
| 2266 | 2266 | 1 | OracleMock::price | 1 |
| 1044 | 1044 | 1 | IrmMock::borrowRate | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 2 |
| AccrueInterest | 1 |
| Liquidate | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 1 |
| loanToken | 1 |


log-gas estimate = 375×logs(4) + 375×topics(12) + 8×dataBytes(320) = **8560 gas**  (attr totals: `erc20TransferLogs`=2, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M5b_fullClose_badDebt`) = **96116** = refund(14400) + intrinsic(21000) + calldata_est(2572, 292B: 175z/117nz) + Σstorage_est(103900) + Σlog_est(8560) + call_overhead(10400; 4 cold callee(s) × 2600 + 0 warm call(s) × 100) + **residual(-64716)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **-41144** (-42.8% of snapshot net)._

calldata notes: empty bytes data (collapsed to 1 word per spec)


## Scenario: `M6_batch_N5`

Root frame: `MorphoBatchLiquidator::liquidateMany`  —  gas=222562  self_gas=31933

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho | 5 | 8 | 75 | 0 | 23 | 0 | 0 | 139300 | 0 | 5 | 190629 | 128975 |
| loanToken | 5 | 3 | 22 | 0 | 15 | 0 | 0 | 83500 | 0 | 5 | 32740 | 32740 |
| collateralToken | 5 | 2 | 13 | 0 | 10 | 0 | 0 | 55500 | 0 | 5 | 24540 | 24540 |
| oracle | 5 (static:5) | 1 | 4 | 0 | 0 | 0 | 0 | 2500 | 0 | 5 | 3330 | 3330 |
| irm | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 1044 | 1044 |
| batch *(root; see header)* | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 222562 | 31933 | 0 | MorphoBatchLiquidator::liquidateMany | 1 |
| 83685 | 49719 | 1 | Morpho::liquidate | 5 |
| 26736 | 19814 | 1 | Morpho::liquidate | 5 |
| 26736 | 19814 | 1 | Morpho::liquidate | 5 |
| 26736 | 19814 | 1 | Morpho::liquidate | 5 |
| 26736 | 19814 | 1 | Morpho::liquidate | 5 |
| 18068 | 18068 | 2 | ERC20Mock::transferFrom | 5 |
| 12588 | 12588 | 2 | ERC20Mock::transfer | 5 |
| 3668 | 3668 | 2 | ERC20Mock::transferFrom | 5 |
| 3668 | 3668 | 2 | ERC20Mock::transferFrom | 5 |
| 3668 | 3668 | 2 | ERC20Mock::transferFrom | 5 |
| 3668 | 3668 | 2 | ERC20Mock::transferFrom | 5 |
| 2988 | 2988 | 2 | ERC20Mock::transfer | 5 |
| 2988 | 2988 | 2 | ERC20Mock::transfer | 5 |
| 2988 | 2988 | 2 | ERC20Mock::transfer | 5 |
| 2988 | 2988 | 2 | ERC20Mock::transfer | 5 |
| 2266 | 2266 | 2 | OracleMock::price | 5 |
| 1044 | 1044 | 2 | IrmMock::borrowRate | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 10 |
| Liquidate | 5 |
| AccrueInterest | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 5 |
| loanToken | 5 |


log-gas estimate = 375×logs(16) + 375×topics(52) + 8×dataBytes(1216) = **35228 gas**  (attr totals: `erc20TransferLogs`=10, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M6_batch_N5`) = **222562** = refund(0) + intrinsic(21000) + calldata_est(4092, 420B: 219z/201nz) + Σstorage_est(280800) + Σlog_est(35228) + call_overhead(11600; 4 cold callee(s) × 2600 + 12 warm call(s) × 100) + **residual(-130158)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **-105066** (-47.2% of snapshot net)._

calldata notes: address[5] dynamic array


## Scenario: `M7_callbackLiquidator`

Root frame: `MorphoCallbackLiquidator::liquidate`  —  gas=131177  self_gas=4375

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho | 1 | 4 | 19 | 0 | 7 | 0 | 0 | 45300 | 0 | 1 | 126802 | 47770 |
| loanToken | 2 | 4 | 4 | 1 | 3 | 1 | 0 | 50900 | 4800 | 2 | 42956 | 42956 |
| collateralToken | 2 | 4 | 4 | 0 | 5 | 0 | 0 | 33800 | 0 | 2 | 25856 | 25856 |
| oracle | 1 (static:1) | 1 | 0 | 0 | 0 | 0 | 0 | 2100 | 0 | 1 | 2266 | 2266 |
| irm | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 1044 | 1044 |
| callback *(root; see header)* | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 49866 | 3306 |
| stubSwap | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 46560 | 3604 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 131177 | 4375 | 0 | MorphoCallbackLiquidator::liquidate | 1 |
| 126802 | 47770 | 1 | Morpho::liquidate | 1 |
| 49866 | 3306 | 2 | MorphoCallbackLiquidator::onMorphoLiquidate | 1 |
| 46560 | 3604 | 3 | StubSwap::swap | 1 |
| 29688 | 29688 | 4 | ERC20Mock::transfer | 2 |
| 13268 | 13268 | 4 | ERC20Mock::transferFrom | 2 |
| 13268 | 13268 | 2 | ERC20Mock::transferFrom | 2 |
| 12588 | 12588 | 2 | ERC20Mock::transfer | 2 |
| 2266 | 2266 | 2 | OracleMock::price | 1 |
| 1044 | 1044 | 2 | IrmMock::borrowRate | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 4 |
| AccrueInterest | 1 |
| Liquidate | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 2 |
| loanToken | 2 |


log-gas estimate = 375×logs(6) + 375×topics(18) + 8×dataBytes(384) = **12072 gas**  (attr totals: `erc20TransferLogs`=4, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M7_callbackLiquidator`) = **131177** = refund(22700) + intrinsic(21000) + calldata_est(2340, 228B: 109z/119nz) + Σstorage_est(132100) + Σlog_est(12072) + call_overhead(15800; 6 cold callee(s) × 2600 + 2 warm call(s) × 100) + **residual(-74835)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **-51495** (-39.3% of snapshot net)._


## Scenario: `M7c_oracleTwapShape`

Root frame: `Morpho::liquidate`  —  gas=122697  self_gas=73455

### (a) Per-contract table

| contract | calls-in (static, delegate) | SLOAD cold | SLOAD warm | SSTORE 0→x | x→y | x→0 | noop | est. storage gas | refund (x→0×4800) | trace frames into it | trace total_gas | self_gas |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| morpho *(root; see header)* | 0 | 4 | 19 | 0 | 7 | 0 | 0 | 45300 | 0 | 0 | 0 | 0 |
| loanToken | 1 | 3 | 2 | 0 | 3 | 0 | 0 | 21500 | 0 | 1 | 18068 | 18068 |
| collateralToken | 1 | 2 | 1 | 0 | 2 | 0 | 0 | 14300 | 0 | 1 | 12588 | 12588 |
| oracle | 1 (static:1) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 17542 | 6292 |
| irm | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 1044 | 1044 |
| feed | 1 (static:1) | 1 | 0 | 0 | 0 | 0 | 0 | 2100 | 0 | 1 | 2372 | 2372 |
| ptOracle | 1 (static:1) | 4 | 0 | 0 | 0 | 0 | 0 | 8400 | 0 | 1 | 8878 | 8878 |

### (b) Line items ≥ 1,000 gas (supersedes the standard ≥10,000 cut — Morpho frames are few)

| gas | self_gas | depth | Contract::function | count |
|---|---|---|---|---|
| 122697 | 73455 | 0 | Morpho::liquidate | 1 |
| 18068 | 18068 | 1 | ERC20Mock::transferFrom | 1 |
| 17542 | 6292 | 1 | TwapShapedOracle::price | 1 |
| 12588 | 12588 | 1 | ERC20Mock::transfer | 1 |
| 8878 | 8878 | 2 | PtOracleMock::getPtToAssetRate | 1 |
| 2372 | 2372 | 2 | AggregatorV3Mock::latestRoundData | 1 |
| 1044 | 1044 | 1 | IrmMock::borrowRate | 1 |

### (c) Events + ERC20 Transfer count by token + log-gas estimate

Events by name:

| event | count |
|---|---|
| Transfer | 2 |
| AccrueInterest | 1 |
| Liquidate | 1 |


ERC20 `Transfer` count by token (resolved instance):

| token | transfer_count |
|---|---|
| collateralToken | 1 |
| loanToken | 1 |


log-gas estimate = 375×logs(4) + 375×topics(12) + 8×dataBytes(320) = **8560 gas**  (attr totals: `erc20TransferLogs`=2, `revertedCalls`=0)

### (d) Reconciliation

snapshot net (`M7c_oracleTwapShape`) = **122697** = refund(0) + intrinsic(21000) + calldata_est(2584, 292B: 174z/118nz) + Σstorage_est(91600) + Σlog_est(8560) + call_overhead(15600; 6 cold callee(s) × 2600 + 0 warm call(s) × 100) + **residual(-16647)**

_diagnostic: excluding the transaction-level intrinsic+calldata terms (see method note 6), residual tightens to **6937** (5.7% of snapshot net)._

calldata notes: empty bytes data (collapsed to 1 word per spec)


## Cross-scenario summary

| scenario | snapshot net | refund | cold SLOAD | warm SLOAD | SSTORE 0→x | x→y | x→0 | ext calls | transfers | logs | reverted calls |
|---|---|---|---|---|---|---|---|---|---|---|---|
| M1_partial_cold | 107433 | 0 | 10 | 22 | 0 | 12 | 0 | 4 | 2 | 4 | 0 |
| M1_partial_adaptiveIrm | 116528 | 0 | 11 | 22 | 0 | 13 | 0 | 4 | 2 | 5 | 0 |
| M5_fullClose_noBadDebt | 102341 | 4800 | N/A | N/A | N/A | N/A | N/A | 4 | 2 | 4 | 0 |
| M5b_fullClose_badDebt | 96116 | 14400 | 10 | 29 | 0 | 13 | 3 | 4 | 2 | 4 | 0 |
| M6_batch_N5 | 222562 | 0 | 14 | 114 | 0 | 48 | 0 | 16 | 10 | 16 | 0 |
| M7_callbackLiquidator | 131177 | 22700 | 13 | 27 | 1 | 15 | 1 | 8 | 4 | 6 | 0 |
| M7b_oracleChainlinkShape | 112877 | 0 | N/A | N/A | N/A | N/A | N/A | 5 | 2 | 4 | 0 |
| M7c_oracleTwapShape | 122697 | 0 | 14 | 22 | 0 | 12 | 0 | 6 | 2 | 4 | 0 |

## Deltas

- **M1_adaptiveIrm − M1_cold** = +9095 gas
- **M7b − M1_cold** = +5444 gas
- **M7c − M1_cold** = +15264 gas
- **M7 − M1_cold** = +23744 gas
- **M5b − M5** = -6225 gas
- **batch marginal (N5−N1)/4** = (222562 − 110989) / 4 = **27893.25 gas/extra liquidation**
- **batch marginal (N20−N5)/15** = (640949 − 222562) / 15 = **27892.47 gas/extra liquidation**

Note: `M7b−M1_cold` and `M5b−M5` are net-gas-only deltas — `M7b_oracleChainlinkShape` and `M5_fullClose_noBadDebt` have no `attr-morpho-*-isolate.json`, so no SLOAD/SSTORE-column delta is available for those two rows (method note 1).
