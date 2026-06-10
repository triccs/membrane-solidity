# LiquidationEngine — Rust ↔ Solidity Parity Audit

**Date**: 2026-05-10
**Rust source**: `/Users/EBmic/membrane-core/contracts/liquidation-engine/src/{contract.rs, liquidations.rs, reply.rs}` (~1860 lines combined)
**Solidity port**: `/Users/EBmic/membrane-solidity/contracts/LiquidationEngine.sol` (872 lines)
**Reference**: SOLIDITY_PORT_GUIDE.md §"CDP / Liquidation Engine / Liq Queue (Phase B)" (lines 175-180), Quint `liquidation_engine.qnt`.

## Summary

| Severity | Count |
|---|---|
| Critical | 4 |
| Major | 5 |
| Minor | 3 |
| Informational | 2 |
| **Total** | **14** |

The 9-step ordering (1→2→9→3→4→5→6→7→8) is **structurally correct** — the port collapses Rust's SubMsg-reply chain into a single synchronous `liquidate()` entry that calls nine private `_stepN_*` functions in the right sequence. The `LiquidationPropagation` struct lives in memory (correct per Translation Rule 4). However, every step that PERFORMS A VALUE TRANSFER in Rust performs an ACCOUNTING ASSIGNMENT in the port. Steps 2, 4, 5, and 9 all diverge on transfers, oracle queries, or pricing; the LiqQueue invocation has a unit-mismatch bug that Rust doesn't (Rust passes a single `collateral_amount`, port passes `(collAmount, collAmount)` — the second is a CDT-units argument).

---

## Divergences

### LE-D-01 — Step 9 fee transfer: Rust extracts via `AuthorizedTransfer`, then sends; Solidity stamps & drops (CRITICAL)

**Rust** (`reply.rs:182-557 handle_collateral_assess_reply`, `reply.rs:565-633 handle_fee_transfer_reply`):

- Step 2 (`handle_collateral_assess_reply`) computes per-asset caller/protocol fee amounts (matches Quint `build_fee_lists`).
- Step 2 then submits a SubMsg to `Collateral.AuthorizedTransfer` to move those fee tokens from the position's collateral into the LiqEngine contract.
- Step 9 (`handle_fee_transfer_reply`) executes after the transfer succeeds; it then sends `caller_fee_assets` to `prop.caller` via `BankMsg::Send`.
- The actual on-chain settlement: caller receives ERC20 fees pulled from the position's collateral lockbox.

**Solidity** (`LiquidationEngine.sol:552-607 _step9_feeTransfer`):

```solidity
function _step9_feeTransfer(LiquidationPropagation memory p) internal view returns (...) {
    // ... compute callerDenoms/callerAmts/protoDenoms/protoAmts ...
    p.callerFeeDenoms = cd;
    p.callerFeeAmounts = ca;
    p.protocolFeeDenoms = pd;
    p.protocolFeeAmounts = pa;
    return p;
}
```

The `view` modifier is the smoking gun — Step 9 does NOT mutate any external state. The fee arrays are stamped onto the propagation struct, no `AuthorizedTransfer` call, no `safeTransfer`, no caller payout.

**Impact (Critical)**: Liquidator caller receives zero compensation. Same root cause as `LiquidationEngine-findings.md` Finding #1. Translation Rule 1 violation per `SOLIDITY_PORT_GUIDE.md`. Rust contract works; port does not.

**Recommendation**: Two external calls needed — (a) call CDP/Collateral organ to extract fee tokens from position, (b) call `safeTransfer(caller, callerFeeAmounts[i])` per denom. Remove `view` modifier.

---

### LE-D-02 — Step 4 LiqQueue arguments: Rust passes single `collateral_amount`; Solidity passes `(collAmount, collAmount)` (CRITICAL)

**Rust** (`reply.rs:672-686`):

```rust
let liq_msg = LQ_ExecuteMsg::Liquidate {
    credit_price: prop.credit_price.clone(),
    collateral_price: prop.cAsset_prices[i].clone(),
    collateral_amount: Uint256::from(capped.u128()),  // ← single collateral arg
    bid_for: ca.asset.info.clone(),
};
```

Rust LiqQueue (`bid.rs:345-474 execute_liquidation`) signature: `(collateral_amount, bid_for, collateral_price, credit_price)`. It computes pricing INTERNALLY from the price responses.

**Solidity** (`LiquidationEngine.sol:653-658`):

```solidity
(amountSold, amountReceived) = q.liquidate(
    p.collateralAssets[i],
    collAmount,        // maxAmount — should be CDT-equivalent
    collAmount,        // sentAmount — collateral
    p.positionOwner
);
```

The port's `ILiqQueueLiquidate.liquidate(asset, maxAmount, sentAmount, owner)` interface (defined in `IPhaseD.sol`) has FOUR args. `maxAmount` is documented as CDT-equivalent of the offered collateral; `sentAmount` is the collateral itself. The port passes `collAmount` for both.

**Impact (Critical)**:
- When `collateral_price != credit_price`, the queue under-/over-fills.
- Rust LiqQueue computes `pool_required_stable = credit_price.get_amount(pool_collateral_value_to_liquidate)` internally — it does the math the port wants to do externally.
- Already in `LiquidationEngine-findings.md` Finding #2.

**Recommendation**: Either (a) replicate Rust's pure-collateral signature and let LiqQueue compute CDT-equivalent internally, OR (b) compute `maxAmount = mulRatio(collAmount, p.cAssetPrices[i], p.creditPrice)` in the engine before calling.

---

### LE-D-03 — Engine does not transfer collateral to LiqQueue (CRITICAL)

**Rust** (`reply.rs:1132-1147`): Before triggering `LIQ_QUEUE_REPLY_ID`, the Rust engine submits a `Collateral.AuthorizedTransfer` SubMsg with `recipient: liq_queue.to_string()` to physically move the collateral. THEN it calls LiqQueue.

**Solidity** (`LiquidationEngine.sol:617-625 _step3_lqQueueTransfer`):

```solidity
function _step3_lqQueueTransfer(LiquidationPropagation memory p) internal pure returns (...) {
    return p;  // identity
}
```

Step 3 is an identity function. Step 4 calls `q.liquidate(...)` without any prior collateral movement.

**Impact (Critical)**: Bidders pay CDT (burned) for an unbacked IOU. Already in `LiquidationEngine-findings.md` Finding #3 and `LiqQueue-findings.md` Finding #2 — Rust has the proper AuthorizedTransfer flow that the port elided.

**Recommendation**: Add the collateral transfer to LiqQueue before the call, OR have LiqQueue.liquidate pull from `msg.sender` via `safeTransferFrom`.

---

### LE-D-04 — Step 1 debt accrue: Rust calls `Debt.AccrueAndReturnDebt`; Solidity reads view (CRITICAL for accrual)

**Rust** (`liquidations.rs:60-78` + `reply.rs:125-173`):

- The Rust engine sends a `WasmMsg::Execute` to `debt_contract.AccrueAndReturnDebt`. This **MUTATES** the debt state — `pending_revenue` accrues, `last_accrued` bumps.
- The reply handler then loads `AccrueDebtResponse` from the attribute and stamps it on the propagation.

**Solidity** (`LiquidationEngine.sol:441-453 _step1_debtAccrue`):

```solidity
ILiquidationPositionView v = positionView;
if (address(v) == address(0)) return p;
(uint256 td, uint256 cp, uint256 vra) = v.positionDebt(p.positionId, p.positionOwner);
```

The Solidity port uses a `view` interface call (`ILiquidationPositionView.positionDebt`). NO accrual is triggered. The marked-as-`view` interface guarantees the call cannot mutate state.

**Impact (Critical)**: Position debt is read at the LAST accrued state. If accrual was due (interest accumulating), the liquidation uses STALE debt. Position may be classified as solvent or with less debt than reality, and the protocol under-liquidates. Conversely, when the position view's implementor proxies through to the CDP, the CDP must internally re-accrue debt before answering — but `view` semantics forbid that.

**Recommendation**: The interface MUST be non-view if accrual is required. Re-spec `ILiquidationPositionView` with a `triggerAccrual` modifier or split into `accrueAndReadDebt(...)` (non-view) and `readCollateral(...)` (view).

---

### LE-D-05 — Step 2 "SavedByDelay" outcome path missing (MAJOR)

**Rust** (`reply.rs:228-266`):

- After accruing & re-checking solvency, if `is_solvent && existing_timer.is_some()`:
  - Records a `LiquidationOutcome::SavedByDelay` event.
  - Cleans up the stale timer.
  - Returns `Err(ContractError::PositionSolvent {})`.

**Solidity** (`LiquidationEngine.sol:463-543 _step2_collateralAssess`):

- No "saved-by-delay" branch.
- The `LiquidationOutcome` enum DOES include `SavedByDelay` (`LiquidationEngine.sol:109`) but no code path assigns it.

**Impact (Major)**: Off-chain analytics cannot distinguish "user paid down the position before the timer expired" from a generic revert. The `SavedByDelay` event the Rust spec emits is silently lost. The Quint `inv_liquidation_events_complete` invariant cannot hold.

**Recommendation**: Add the equivalent branch:
```solidity
if (current_ltv <= avg_max_ltv && hasTimer) {
    _appendStat(LiquidationEvent({...outcome: SavedByDelay...}));
    delete _timers[key];
    return (p, true);  // earlyExit
}
```

---

### LE-D-06 — `caller_fee_rate` formula: Rust dynamic `current_LTV - avg_max_LTV`; Solidity static `liqFee` (MAJOR)

**Rust** (`liquidations.rs:134-138`):

```rust
let caller_fee_rate = current_ltv
    .checked_sub(avg_max_ltv)
    .unwrap_or(Decimal::zero());
let protocol_fee_rate = liq_fee;
```

The caller fee rate is `current_LTV - avg_max_LTV` — DYNAMIC, scaling with insolvency depth. This is the CDP parity formula. Protocol fee is the static `liq_fee` config.

**Solidity** (`LiquidationEngine.sol:562-564`):

```solidity
uint256 callerRate = liqFee;
uint256 protocolRate = liqFee;
(callerRate, protocolRate) = _applyFeeCap(callerRate, protocolRate, repayValue, collateralValue);
```

Both rates are seeded to `liqFee` — STATIC. The Quint spec's `apply_fee_cap` math operates over them, but the per-LTV scaling that Rust applies is absent.

**Impact (Major)**: Liquidator incentives mis-aligned. In deeply insolvent positions (high `current_LTV`), Rust pays liquidator more (the "depth premium"); the port pays only the flat fee. Liquidation throughput drops in the cases where it matters most.

**Recommendation**: In `_step9_feeTransfer`, before applying the cap, compute `callerRate = max(0, currentLtv - avgMaxLtv)`. Match Rust formula.

---

### LE-D-07 — Step 6 `Outcome_Immediate` overwrite preserves provenance in Rust (MAJOR)

**Rust** (`reply.rs:967-975`):

```rust
let outcome = match prop.liquidation_outcome.as_deref() {
    Some("BrokeWindow") => LiquidationOutcome::BrokeWindow,
    Some("DelayExpired") => LiquidationOutcome::DelayExpired,
    Some("Immediate") => LiquidationOutcome::Immediate,
    _ => LiquidationOutcome::Immediate, // fallback
};
```

Rust READS the outcome assigned in Step 2 (BrokeWindow / DelayExpired / Immediate) without overwriting.

**Solidity** (`LiquidationEngine.sol:725-734`):

```solidity
function _step6_debtUpdate(LiquidationPropagation memory p) internal pure returns (...) {
    if (p.totalRepaid >= p.totalDebt) {
        p.outcome = LiquidationOutcome.Immediate;
    }
    return p;
}
```

Unconditionally stamps `Immediate` if debt covered, OVERWRITING `BrokeWindow` or `DelayExpired`.

**Impact (Major)**: Stat provenance lost in port. Rust preserves the Step-2 classification. Already in `LiquidationEngine-findings.md` Finding #5.

**Recommendation**: `if (p.outcome == LiquidationOutcome.Pending && p.totalRepaid >= p.totalDebt) p.outcome = LiquidationOutcome.Immediate;`

---

### LE-D-08 — `_feeAmountForAsset` unit mismatch (MAJOR)

**Rust** (`reply.rs:411-417`):

```rust
let collateral_repay_amount = repay_value
    .checked_mul(assessment.ratios[i]).ok()
    .and_then(|v| assessment.prices[i].get_amount(v).ok())  // ← debt-value → collateral units via price
    .unwrap_or(Uint128::MAX);
```

The Rust `collateral_repay_amount` is in COLLATERAL UNITS (it converted debt-value via per-asset price). Then `caller_fee_amount = collateral_repay_amount * caller_fee_rate` is in COLLATERAL UNITS. The `posAmount` cap is in collateral units. Math is unit-consistent.

**Solidity** (`LiquidationEngine.sol:827-838`):

```solidity
uint256 ratio = p.cAssetRatios[i];
uint256 collateralRepay = MembraneMath.mulRatio(ratio, p.totalDebt, DECIMAL_FRACTIONAL);
uint256 rawFee = MembraneMath.mulRatio(rate, collateralRepay, DECIMAL_FRACTIONAL);
uint256 posAmount = p.collateralAmounts[i];
if (rawFee >= posAmount) return 0;
```

`collateralRepay = ratio * totalDebt` — DEBT UNITS. `rawFee` — DEBT UNITS. `posAmount` — COLLATERAL UNITS. `rawFee >= posAmount` compares apples-to-oranges. Already in `LiquidationEngine-findings.md` Finding #6.

**Impact (Major)**: Wrong fee amount when debt/collateral decimals differ or prices differ.

**Recommendation**: Apply the per-asset price oracle as Rust does: `collateralRepayInColl = mulRatio(repayValue, ratio, prices[i])`, then `fee = mulRatio(rate, collateralRepayInColl, DECIMAL_FRACTIONAL)`.

---

### LE-D-09 — Caller fee cap formula divergence (MAJOR)

**Rust** (`reply.rs:380-388`):

```rust
if total_fee_value_est > collateral_value {
    let max_rate = collateral_value
        .checked_div(repay_value)
        .unwrap_or(Decimal::zero());
    caller_fee_rate = std::cmp::min(Decimal::percent(1), max_rate);
    protocol_fee_rate = Decimal::zero();
}
```

The cap is conditional on `total_fee_value_est > collateral_value`. When cap hits, caller_fee is `min(1%, maxRate)`, protocol_fee zero.

**Solidity** (`LiquidationEngine.sol:810-824`):

```solidity
function _applyFeeCap(...) internal pure returns (...) {
    uint256 totalRate = callerFee + protocolFee;
    uint256 totalEst = mulRatio(totalRate, repayValue, DECIMAL_FRACTIONAL);
    if (totalEst > collateralValue && repayValue > 0) {
        uint256 maxRate = mulRatio(collateralValue, DECIMAL_FRACTIONAL, repayValue);
        uint256 capped = ONE_PERCENT_RAW <= maxRate ? ONE_PERCENT_RAW : maxRate;
        return (capped, 0);
    }
    return (callerFee, protocolFee);
}
```

Same formula. ✓ — but adds the `repayValue > 0` guard. Rust does NOT guard `repay_value > 0`. If `repay_value == 0`, Rust's `total_fee_value_est = repay_value * total_rate = 0` so the cap branch never triggers. Effectively equivalent.

**Impact**: None — equivalent.

---

### LE-D-10 — `creditPrice == 0` short-circuits fee cap in port (MINOR)

**Rust**: `repay_value = credit_price.get_value(total_debt)` — if `credit_price = 0`, then `repay_value = 0`, and `total_fee_value_est > collateral_value` requires `collateral_value < 0`. Cap doesn't fire. But neither does the position get liquidated for non-zero debt — the outer `get_repay_quantities` errors on solvent positions.

**Solidity**: Same numeric behavior. Already in `LiquidationEngine-findings.md` Finding #8 — annotated as theoretical only.

**Impact**: Minor. Not exploitable.

---

### LE-D-11 — Sell-wall provenance collapsed under `bytes32(0)` (MINOR)

**Rust** (`reply.rs:1163-1224 build_sell_wall_submsg`): Builds a list `Vec<Asset>` of `(denom, amount)` per collateral, stamps onto `prop.sell_wall_amounts`. The Quint spec records the list.

**Solidity** (`LiquidationEngine.sol:702-715`):

```solidity
sd[0] = bytes32(0);
sa[0] = additional;
p.sellWallDenoms = sd;
p.sellWallAmounts = sa;
```

Aggregates under sentinel `bytes32(0)`. Already in `LiquidationEngine-findings.md` Finding #9.

**Impact (Minor)**: Off-chain consumers lose per-denom granularity. Documented in findings.

---

### LE-D-12 — Step 8 BadDebtCheck does not query collateral/debt; just routes (MAJOR)

**Rust** (`liquidations.rs:149-232 bad_debt_check`):

- Queries `Collateral.GetPositionValue` to get remaining collateral USD value.
- Queries `Debt.GetDebtPositions` to get remaining debt.
- If `position_value.total_value < $1 && remaining_debt > 0`, routes to `auction.StartAuction` (debt auction, now deprecated → MBRN sale).

**Solidity** (`LiquidationEngine.sol:784-795 _step8_badDebtCheck`):

```solidity
function _step8_badDebtCheck(LiquidationPropagation memory p) internal {
    if (p.timerStartOnly) return;
    uint256 badDebt = p.totalRepaid >= p.totalDebt ? 0 : (p.totalDebt - p.totalRepaid);
    if (badDebt == 0) return;
    IDebtAuctionStarter da = debtAuction;
    if (address(da) == address(0)) return;
    bytes32 cd = creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom;
    da.startMBRNSale(cd, badDebt);
}
```

Computes bad debt from `(totalDebt - totalRepaid)` directly (using values already in propagation). Routes to `debtAuction.startMBRNSale`. Does NOT re-query collateral/debt views. Does NOT check the `< $1` collateral-residual threshold.

**Impact (Major)**: The port routes ALL residual bad debt to MBRN sale, regardless of whether the position has remaining collateral worth $0.99 (Rust threshold). Aggressive bad-debt cascading — every shortfall, however small, triggers the depositor-funded MBRN auction.

**Recommendation**: Either accept the simpler behavior and document it, OR re-query the residual collateral via `positionView.positionCollateral` and apply the `< $1` threshold.

---

### LE-D-13 — Step 7 emits CDP `recordPendingBadDebt`; Rust uses `Debt.RecordBadDebt` (INFORMATIONAL)

**Rust** (`reply.rs:924-942`): Uses `DebtExecuteMsg::RecordBadDebt`.

**Solidity** (`LiquidationEngine.sol:759-763`): Uses `ICdpBadDebtSink.recordPendingBadDebt`.

**Impact**: Cross-organ wiring difference (Rust routes through Debt organ; Solidity through CDP). Per `BAD_DEBT_WATERFALL.md`, the port intentionally consolidates this into the CDP's `_absorbBadDebt` cascade. ✓ Port plan satisfied.

---

### LE-D-14 — `timer_started_at` propagation: not used in Step 7 stat record (MINOR)

**Rust** (`reply.rs:992`): `timer_started_at: prop.timer_started_at` — propagated into the saved event.

**Solidity** (`LiquidationEngine.sol:747-755`): `LiquidationEvent` struct has no `timerStartedAt` field. The data exists in `p.timerStartedAt` but is not recorded in the stat.

**Impact (Minor)**: Off-chain analytics lose the timer-start metadata. The `LiquidationEvent` struct should include it for parity.

---

## Confirmation of port-plan items

- **9-step reply chain ordering (1→2→9→3→4→5→6→7→8 per Rust)**: ✓ matches `LiquidationEngine.sol:413-431` invocations.
- **`LiquidationPropagation` memory-only**: ✓ matches Translation Rule 4.
- **Sell-wall sentinel `bytes32(0)`**: documented divergence (LE-D-11). Provenance loss is intentional but suboptimal.

## Most consequential

1. **LE-D-01 + LE-D-03**: Fees + collateral never move on-chain → liquidator earns nothing AND bidders pay for unbacked IOUs.
2. **LE-D-04**: Step 1 is `view` — debt accrual cannot happen during liquidation. Stale state → wrong solvency decision.
3. **LE-D-06**: Caller fee rate is static `liqFee` not dynamic `currentLTV - maxLTV` — liquidator misalignment in deep insolvency.

## Cross-reference

Existing findings in `LiquidationEngine-findings.md`:
- Finding #1 ← LE-D-01
- Finding #2 ← LE-D-02
- Finding #3 ← LE-D-03
- Finding #5 ← LE-D-07
- Finding #6 ← LE-D-08
- Finding #8 ← LE-D-10
- Finding #9 ← LE-D-11

New in this parity audit: LE-D-04 (Step 1 view vs accrual), LE-D-05 (SavedByDelay missing), LE-D-06 (caller fee formula), LE-D-12 (Step 8 collateral check), LE-D-14 (timer_started_at).
