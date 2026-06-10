# LiquidationEngine — Security Audit Findings

**Target**: `contracts/LiquidationEngine.sol` (872 lines)
**Date**: 2026-05-10
**Scope**: 9-step reply-chain orchestration, fee math, timer logic, bad-debt routing
**Methodology**: `evm-defi-audit` skill — all 8 scans (A–H) + Solodit 109 checklist applied

## Executive summary

The engine collapses the Quint `SubMsg`-reply chain into nine private helpers threaded over a memory propagation struct. State surface is moderate (timers, ring buffer) but the chain's value transfers are NOT wired: caller/protocol fees are computed but never transferred, collateral is never delivered to the LiqQueue, and the LiqQueue is invoked with collateral units in a CDT-units argument slot. The implementation is structurally faithful to the Quint spec but the asset-movement layer is incomplete.

Combined with the absence of `ReentrancyGuard` on any port contract, the lqQueue call path is a future reentrancy risk once collateral routing is wired.

## Summary table

| # | Severity | Title |
|---|---|---|
| 1 | Critical | `_step9_feeTransfer` computes per-asset fees but never transfers them to caller or protocol |
| 2 | Critical | `_step4_lqQueue` passes `(collAmount, collAmount)` — collateral units in CDT-units slot; under-liquidates |
| 3 | Critical | Engine never transfers collateral to LiqQueue before / during `liquidate()`; queue payouts insolvent |
| 4 | Major | `liquidate()` external entrypoint has no `nonReentrant` and is fully permissionless |
| 5 | Major | `_step6_debtUpdate` overwrites BrokeWindow / DelayExpired outcome with Immediate; provenance lost |
| 6 | Major | `_feeAmountForAsset` compares debt-units `rawFee` to collateral-units `posAmount` — unit mismatch |
| 7 | Minor | `_applyFeeCap` zeroes protocolFee on cap-hit and caps caller at hard-coded 1% — split bias undocumented |
| 8 | Minor | `creditPrice == 0` test-mode path bypasses fee cap entirely (`repayValue > 0` short-circuits) |
| 9 | Minor | `_step5_sellWall` aggregates all sell-wall absorption under sentinel `bytes32(0)` denom — provenance lost |
| 10 | Informational | `_step3_lqQueueTransfer` is an identity pass-through; consider removing |
| 11 | Informational | `_appendStat` ring-buffer wrap formula correct but undocumented edge cases on `statsHead` overflow |
| 12 | Informational | `statAt()` revert message `"out of bounds"` should be a typed error |

---

## Detailed findings

### 1. [Critical] `_step9_feeTransfer` computes fees but never transfers value

**Location**: `LiquidationEngine.sol` L552-607

`_step9_feeTransfer` builds `callerFeeDenoms` / `callerFeeAmounts` / `protocolFeeDenoms` / `protocolFeeAmounts` arrays and stamps them on the propagation struct. There is **no** `safeTransfer` or `IERC20.transfer` call anywhere downstream that pays the caller. `p.callerFeeDenoms` / `p.protocolFeeDenoms` are only referenced from `_step9` itself; no Step 4-8 reads or transfers them.

**Impact**: The caller of `liquidate()` receives nothing. Liquidator incentive is zero — the only thing the caller gets is a `LiquidationOutcomeFinalized` event. Per the Solodit checklist this is `SOL-Defi-Lending-11` (discouraged liquidators → system instability).

This is the same pattern as Debug Find #2 in the SKILL (Auction `swapForFee` declared but doesn't transfer).

**Recommendation**: Wire actual ERC20 transfers in Step 9 (or in CDP's collateral-debit path the engine calls into). Reads of `collateralToken[denom]` must be added; transfers should pull from the position's collateral via CDP and forward to `p.caller` and the protocol fee destination.

---

### 2. [Critical] Engine calls `LiqQueue.liquidate(asset, collAmount, collAmount, owner)` — unit mismatch

**Location**: `LiquidationEngine.sol` L653-658

```solidity
(amountSold, amountReceived) = q.liquidate(
    p.collateralAssets[i],
    collAmount,        // maxAmount — should be CDT-equivalent
    collAmount,        // sentAmount — collateral
    p.positionOwner
);
```

`ILiqQueueLiquidate.liquidate` documents:
- `maxAmount` — CDT the engine wants the queue to absorb
- `sentAmount` — collateral physically sent

The engine passes the same raw `collAmount` for both. When collateral has a different scale than CDT (e.g. WBTC = 8 decimals, CDT = 18 decimals), `wantTotal = min(maxAmount, totalBidSupply)` is wildly off-scale relative to bidder CDT, and the queue under-fills.

When collateral and CDT happen to share decimals, the math only works if collateral price ≈ CDT price; otherwise the slot is under-consumed (low collateral price ⇒ engine over-burns CDT, vice versa).

**Impact**: Under-liquidation under almost all price points. Residual flows to sell-wall + bad-debt cascade unnecessarily.

**Recommendation**: Compute `cdtEquivalent = mulRatio(collAmount, p.cAssetPrices[i], p.creditPrice)` (with unit-checked decimals scaling) and pass that as `maxAmount`.

---

### 3. [Critical] Engine never transfers collateral to LiqQueue

**Location**: `LiquidationEngine.sol` L636-684 (entire `_step4_lqQueue`)

The engine calls `q.liquidate(...)`. LiqQueue computes `slotCollateral`, advances per-bid `pendingLiquidatedCollateral`, and burns CDT. But the engine **never** sends the actual collateral ERC20 to the LiqQueue contract before or during this call. The queue therefore acts as if it had received collateral while its `IERC20(collateralToken[asset]).balanceOf(address(this))` stays at zero (or whatever pre-existing dust).

When bidders later call `claimLiquidations`, the `token.send(msg.sender, total)` reverts (or, if `token == address(0)`, the function returns successfully having zeroed the bid's pending but sending nothing — silent loss).

**Impact**: Bidders pay CDT (it is burned) in exchange for an IOU credit against collateral the queue does not hold. Bidder funds are lost.

**Recommendation**: In `_step4`, before calling `q.liquidate(...)`, pull `collAmount` of the collateral ERC20 from the CDP (or the position owner) to the LiqQueue contract address. Or add a `pull` step inside LiqQueue.liquidate that uses `safeTransferFrom(msg.sender, address(this), sentAmount)` — but that requires the engine to hold/approve collateral first.

---

### 4. [Major] Permissionless `liquidate()` lacks `nonReentrant` + caller validation

**Location**: `LiquidationEngine.sol` L401

`liquidate(uint256 positionId, address owner_) external override` is intentionally permissionless (anyone may liquidate). It triggers external calls into:
- `positionView.positionDebt` / `positionCollateral` / `sellWallAbsorb` (external view, owner-set address — trusted)
- `liqQueue.liquidate` (external, owner-set address — trusted)
- `badDebtSink.recordPendingBadDebt` (external, owner-set — trusted)
- `debtAuction.startMBRNSale` (external, owner-set — trusted)
- `transmuterAssign.assignBadDebt` (external, owner-set — trusted)

While each callee is trusted (admin-set), the LiqQueue downstream eventually calls `IERC20(bidAsset).burn(...)` and (when Finding #3 is fixed) ERC20 transfers. Once Finding #3 is wired with collateral pulls / pushes, any ERC777 / ERC1363 collateral can reenter `liquidate(positionId, owner_)` for the **same** position before `_step8` returns. The chain is not idempotent: a re-entry would double-bump `_appendStat`, double-route `badDebtSink.recordPendingBadDebt`, and emit duplicate `LiquidationOutcomeFinalized`.

**Impact**: Cross-function reentrancy via hook-enabled collateral once asset routing lands. Bad-debt sink could be double-credited.

**Recommendation**: Add `ReentrancyGuard` and mark `liquidate` `nonReentrant`. Reaffirms SKILL Debug Find #4 (zero `ReentrancyGuard` across the port).

Also: there is no per-position "liquidation in progress" lock — concurrent calls for distinct positions are fine, but two callers racing for the SAME position pay duplicate gas; the first wins, the second's `_step2` either re-classifies or reverts on `TimerActive`. Not a vulnerability, but worth a per-position spin-lock for caller UX.

---

### 5. [Major] `_step6_debtUpdate` overwrites BrokeWindow / DelayExpired outcome

**Location**: `LiquidationEngine.sol` L725-734

```solidity
if (p.totalRepaid >= p.totalDebt) {
    p.outcome = LiquidationOutcome.Immediate;
}
```

After `_step2` correctly classifies the outcome as `BrokeWindow` (timer was active, position above threshold) or `DelayExpired` (timer expired), `_step6` overwrites it with `Immediate` whenever the LiqQueue + SellWall covered the debt. The stat appended in `_step7` then loses the "broke window" / "delay expired" provenance that the spec preserves.

**Impact**: Stats / event log inaccuracy. Off-chain analytics misclassify the population of liquidations. The Rust spec preserves the original outcome (qnt:379-403 only stamps Immediate when no prior outcome exists).

**Recommendation**: Only stamp `Immediate` when `p.outcome == Pending`. Otherwise preserve the Step 2 classification.

---

### 6. [Major] `_feeAmountForAsset` mixes debt-units and collateral-units

**Location**: `LiquidationEngine.sol` L827-838

```solidity
uint256 collateralRepay = MembraneMath.mulRatio(ratio, p.totalDebt, DECIMAL_FRACTIONAL);
uint256 rawFee = MembraneMath.mulRatio(rate, collateralRepay, DECIMAL_FRACTIONAL);
uint256 posAmount = p.collateralAmounts[i];
if (rawFee >= posAmount) return 0;
return rawFee;
```

`collateralRepay` is in debt units (totalDebt scale). `rawFee` is in debt units (rate × debt-units). `posAmount` is in collateral-token units. The `if (rawFee >= posAmount)` guard compares apples-to-oranges. The function then RETURNS `rawFee` (debt units) — yet downstream Step 9 stamps it as `callerFeeAmounts[i]` paired with the collateral denom in `callerFeeDenoms[i]`.

If we ever DO wire transfers (Finding #1), we would transfer `rawFee` debt-units of the collateral token — i.e., the wrong amount.

**Impact**:
- Wrong fee amount whenever debt-token and collateral-token decimals differ or prices differ.
- Guard `rawFee >= posAmount` is a weak/no protection — could erroneously trigger return-0 (fee silently lost) OR fail to trigger and over-fee.

**Recommendation**: Convert via the per-asset price oracle:
```
feeInCollUnits = mulRatio(rawFeeInDebtUnits, DECIMAL_FRACTIONAL, p.cAssetPrices[i])
```
or equivalently compute the fee directly in collateral units:
```
collateralRepayCollUnits = mulRatio(ratio, p.totalDebt, p.cAssetPrices[i]);  // debt → coll
feeCollUnits = mulRatio(rate, collateralRepayCollUnits, DECIMAL_FRACTIONAL);
```
then bound `feeCollUnits <= posAmount`.

---

### 7. [Minor] `_applyFeeCap` zeroes protocol fee and hard-caps caller at 1% on cap-hit

**Location**: `LiquidationEngine.sol` L810-824

```solidity
uint256 capped = ONE_PERCENT_RAW <= maxRate ? ONE_PERCENT_RAW : maxRate;
return (capped, 0);
```

When the requested rate exceeds collateral headroom, the function:
1. Drops `protocolFee` to zero (favors caller over protocol).
2. Caps caller at `min(1%, maxRate)`.

This is a load-bearing design choice (the protocol surrenders revenue when the position is underwater) but is undocumented in the inline comments. The Quint spec (`qnt:140-151`) likely encodes the same — verify against `apply_fee_cap`.

**Recommendation**: Document the split bias in a comment block; add an event `FeeCapHit(positionId, requestedRate, cappedRate)` so off-chain monitors can observe.

---

### 8. [Minor] `creditPrice == 0` bypasses fee cap

**Location**: `LiquidationEngine.sol` L817

```solidity
if (totalEst > collateralValue && repayValue > 0) {
```

When `creditPrice = 0` (test-mode or oracle failure path), `repayValue = creditPrice * totalDebt / 1e18 = 0`. The cap branch is skipped, returning the full `(callerFee, protocolFee)`. If somehow Step 9 ever DID transfer fees (Finding #1), the fee cap would not apply, and the caller could extract unbounded collateral relative to (zero) repay value.

Currently this is theoretical because Step 1 (`positionView`) returns zero in test mode (no view set) and downstream values are all zero — there is nothing to transfer. But once `positionView` is wired AND a price-feed glitch returns 0, the cap is dead.

**Recommendation**: Treat `creditPrice == 0` as an error: revert early in Step 1 (or before Step 9) when `p.creditPrice == 0 && p.totalDebt > 0`.

---

### 9. [Minor] Sell-wall aggregation collapses provenance under `bytes32(0)`

**Location**: `LiquidationEngine.sol` L702-715

```solidity
sd[0] = bytes32(0);
sa[0] = additional;
p.sellWallDenoms = sd;
p.sellWallAmounts = sa;
```

The Quint spec records sell-wall absorption as a list of `(denom, amount)` pairs. The port aggregates them under a single sentinel `bytes32(0)` slot, then stamps `(sd, sa)` onto the propagation. Downstream consumers (none currently — these are stamped and dropped) can't disambiguate which collateral was actually absorbed.

**Impact**: Off-chain consumers reading `p.sellWallDenoms` see a meaningless `0x0`.

**Recommendation**: Either (a) accept and document the loss of provenance, or (b) have `ILiquidationPositionView.sellWallAbsorb` return parallel arrays so the engine can preserve per-denom granularity.

---

### 10. [Informational] `_step3_lqQueueTransfer` is identity pass-through

The function literally `return p;`. The Quint spec encoded a routing decision that EVM resolves inline in Step 4. Consider deleting Step 3 entirely; keeping it adds confusion for readers expecting symmetry with the spec.

If keeping for parity, add a NatSpec marker `@dev IDENTITY` and inline the call site.

---

### 11. [Informational] `_appendStat` ring-buffer wrap

`_statsHead` is `uint256`, wraps at `LIQUIDATION_STATS_CAP = 500`. Even at 1 billion liquidations, `_statsHead` is bounded — no overflow risk. Document the wrap semantics with NatSpec on `statAt` (which IS documented; OK).

`statAt` uses `_statsHead + i` mod CAP — correct.

---

### 12. [Informational] `statAt()` should use typed error

Line 372: `require(i < n, "out of bounds");` — every other error in the contract is typed. Add `error StatOutOfBounds(uint256 idx, uint256 len);`.

---

## Positive observations

- **Memory-only propagation** (`LiquidationPropagation`) avoids storage-rent for chain state. Clean port of the Quint synchronous-reply collapse.
- **9-step ordering** matches `qnt:reply.rs:74` (1→2→9→3→4→5→6→7→8). Early-exit on timer-only path is correctly localized to Step 2 + Step 8 short-circuit.
- **Owner-only setters** for cross-organ wiring (`setLiqQueue`, `setBadDebtSink`, etc.) — Cat-A configuration. Timelock for `liqFee` / `liquidationDelay` / `creditDenom` via `_applyConfigChange`. Per the SKILL pattern this is correct.
- **Timer logic** in `_step2` has correct strict-inequality boundaries (`< / >=`) — no off-by-one. Owner / governance distinctness enforced via `MembraneAccessControl`.
- **`liqFee` cap** enforced at constructor and at `_applyConfigChange` (max 5e16, stricter than protocol-wide 10%). Documented as the invariant library's bound.
- **Ring-buffer stats** bounded at 500 — no unbounded-history DoS even after years of liquidations.
- **No assembly, no inline-low-level calls**. Pure Solidity + MembraneMath wrappers. Easy to reason about.

---

## Scan tracking (8 scans, applied)

- **A — Access control**: `liquidate()` intentionally permissionless. Setters owner-gated. `_applyConfigChange` gated via `executeConfigChange` (14d+2d timelock). PASS.
- **B — Reentrancy / CEI**: Engine doesn't transfer assets directly (Findings #1, #3). State mutations in `_step2` (timer) and `_step7` (stats) happen before external calls. No `ReentrancyGuard`. FLAG (Finding #4).
- **C — ERC20 quirks**: Engine doesn't touch ERC20s directly. Indirect via LiqQueue / badDebtSink. PASS at engine layer.
- **D — Unbounded iteration**: Loops bounded by `n = collateralAssets.length` (assumed bounded by CDP), `LIQUIDATION_STATS_CAP = 500`. PASS.
- **E — Math/precision**: `_feeAmountForAsset` unit mismatch (Finding #6); fee cap bypass at `creditPrice = 0` (Finding #8). Other math uses `MembraneMath.mulRatio` (Lean-proved). FLAG.
- **F — Oracle**: Engine consumes prices via `ILiquidationPositionView`. No direct Chainlink read. Staleness checks happen in the CDP/oracle layer. PASS at engine.
- **G — Donation / share inflation**: Engine holds no balances of its own. No share math. PASS.
- **H — Signature replay**: No signature paths. PASS.

## Solodit checklist hits

- **SOL-AM-ReentrancyAttack-2**: Finding #4 (cross-function reentry via hook-enabled collateral once Finding #3 wired).
- **SOL-AM-FrA-3**: `liquidate()` race — multiple callers, first wins; trivial. Documented above.
- **SOL-Defi-Lending-6**: Front-running of liquidation — mostly orchestrated by LiqQueue (separate report). Engine's `liquidate()` exposes the position-id in mempool; an attacker can frontrun with a LiqQueue `submitBid` to capture the slot.
- **SOL-Defi-Lending-11**: Finding #1 — zero caller fee discourages liquidators.
- **SOL-Basics-Math-3**: Finding #6 (unintended unit conversion).
- **SOL-Basics-AL-9 / -10**: Loops bounded by user-controlled `collateralAssets.length`. Currently expected to be tiny (assets per position).
