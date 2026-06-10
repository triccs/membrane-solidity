# Auction.sol — Security Audit

**Auditor**: evm-defi-audit skill scan  
**Target**: `/Users/EBmic/membrane-solidity/contracts/Auction.sol` (679 lines)  
**Date**: 2026-05-10  
**Methodology**: 8-scan rapid pass (A–H) + 109-pattern Solodit checklist; cross-referenced with BAD_DEBT_WATERFALL.md §2 and the Quint `auction.qnt` spec.

## Summary

| Severity | Count |
|---|---|
| Critical | 2 |
| Major    | 3 |
| Minor    | 3 |
| Informational | 3 |

The Auction's MBRN-sale path is the depositor-funded auction surface; it threads CDT through `buySuppliedMBRN` (with bounded recursion) and slashes Disco's depositors via `sendMBRNForSale`. The two critical findings are (1) the pre-existing `swapForFee` accounting drift that doesn't pull or transfer (confirmed still present), and (2) the missing `clearBadDebtFreeze` callback on the MBRN-exhausted termination path — coupled with the symmetric LtvDisco finding, this leaves Disco permanently frozen for any asset whose MBRN is drained at high discount.

---

## Detailed findings

### AUC-C-01 — `swapForFee` never pulls `paid` nor transfers `payout` (CRITICAL — pre-existing)

**Location**: `swapForFee` line 243–269.

**Description**: The function decrements `feeAuctions[denom].auctionAssetAmount` by `payout` but does NOT pull CDT (`paid`) from the caller and does NOT transfer the `payout` denom to the caller:

```solidity
function swapForFee(bytes32 denom, uint256 paid) external returns (uint256 payout) {
    FeeAuction memory a = feeAuctions[denom];
    if (!a.exists) revert AuctionNotFound(denom);
    if (paid == 0) revert ZeroAmount();
    // ... discount math; computes `payout` from `paid` and discount ...
    payout = grossPayout > a.auctionAssetAmount ? a.auctionAssetAmount : grossPayout;
    uint256 remaining = a.auctionAssetAmount - payout;
    if (remaining <= 1) {
        delete feeAuctions[denom];
    } else {
        feeAuctions[denom].auctionAssetAmount = remaining;
    }
    emit FeeSwap(msg.sender, denom, paid, payout, remaining);
}
```

The function is purely an accounting decrement. If the contract is funded with fee-auction tokens (via `startAuction` paired with an out-of-band push), anyone can call `swapForFee(denom, 1)` repeatedly with `paid = 1` and `payout = effFactor / 1e18 ≈ 0`. Floor mulRatio rounds `payout` to 0 in many calls, but with sufficiently many calls and the discount climbing, `payout` will eventually consume the full `auctionAssetAmount`. The state shows the auction drained while the tokens remain stuck in the contract.

Worse — if any future patch wires the transfer side without wiring the pull side first, attackers can drain the contract's full balance of the fee asset by submitting `paid = 1` calls that yield arbitrary payouts after the discount fully accumulates.

**Impact**: 
- Today (no transfer): permanent accounting drift; fee auctions appear drained but tokens stuck. Stakers/positions never receive the auction proceeds.
- After the transfer side is partially wired: full drain of fee-auction holdings.

This was flagged in a prior audit as a "Phase D wiring gap" (SKILL.md debug-find #2) and remains unfixed.

**Recommendation**: Implement both sides:

```solidity
function swapForFee(bytes32 denom, uint256 paid) external returns (uint256 payout) {
    // ... existing checks + math ...
    
    // Pull CDT from buyer (assuming `paid` is in CDT or another known quote asset).
    cdt.safeTransferFrom(msg.sender, address(this), paid);
    
    // Route paid CDT per `config.sendToStakers` flag.
    if (config.sendToStakers && config.stakingContract != address(0)) {
        cdt.safeTransfer(config.stakingContract, paid);
    }
    
    // Transfer payout to buyer (requires `denom` mapped to an IERC20 lookup).
    IERC20(_resolveToken(denom)).safeTransfer(msg.sender, payout);
    
    // ... state updates as before ...
}
```

The `_resolveToken(denom)` registry must be admin-managed. Without it, `denom` is a bytes32 label only.

**Pattern matched**: SOL-Defi-AS-3, SOL-Defi-AS-6 (broken AMM/swap mechanics); SOL-Basics-AC-2 (state mutation without asset movement); pre-existing finding from prior audit.

---

### AUC-C-02 — MBRN-exhaustion termination path doesn't call `clearBadDebtFreeze` (CRITICAL)

**Location**: `_buy` line 479–485.

**Description**: When `_buy` finishes an allocation, it calls `_terminateAsset` and then conditionally calls `clearBadDebtFreeze`:

```solidity
bool mbrnExhausted = alloc.mbrnUsed >= alloc.mbrnAllocated;
bool cdtCovered = alloc.cdtFulfilled >= alloc.cdtBadDebt;
if (mbrnExhausted || cdtCovered) {
    uint256 cdtBadDebt = alloc.cdtBadDebt;
    _terminateAsset(firstActive, alloc.mbrnAllocated, alloc.mbrnUsed, alloc.cdtFulfilled);
    if (cdtCovered && address(ltvDiscoSink) != address(0)) {
        ltvDiscoSink.clearBadDebtFreeze(firstActive, cdtBadDebt);
    }
}
```

`clearBadDebtFreeze` is **only** called when `cdtCovered` — not when `mbrnExhausted && !cdtCovered`. The Disco organ uses `clearBadDebtFreeze` as the ONLY path that lifts its per-asset freeze (see LtvDisco.sol line 861: `a.active = false`). When the discount curve runs to near-99% and a buyer drains the MBRN allocation at a fraction of the bad-debt CDT, the freeze persists indefinitely.

Per `BAD_DEBT_WATERFALL.md` §2.3 and §6, the freeze MUST lift on EITHER termination condition. The Solidity implementation handles only one.

**Impact**: Permanent denial-of-service on every Disco deposit/withdraw operation for the affected asset. See cross-referenced `LtvDisco-findings.md` LTV-C-01 for the depositor-side impact.

**Recommendation**: Always call `clearBadDebtFreeze` on the termination edge:

```solidity
if (mbrnExhausted || cdtCovered) {
    uint256 cdtFulfilledLocal = alloc.cdtFulfilled;
    _terminateAsset(firstActive, alloc.mbrnAllocated, alloc.mbrnUsed, cdtFulfilledLocal);
    if (address(ltvDiscoSink) != address(0)) {
        ltvDiscoSink.clearBadDebtFreeze(firstActive, cdtFulfilledLocal);
    }
}
```

Update LtvDisco.clearBadDebtFreeze to accept the actual `cdtFulfilled` and compute the shortfall on its side (matching the Auction's `_terminateAsset` semantics).

Also apply the same fix inside `fulfillBadDebt` at line 354–360 — that path already passes `cdtBadDebt` which is correct because `assetDone == true` implies `cdtFulfilled >= cdtBadDebt`. But for symmetry, pass `alloc.cdtFulfilled` consistently.

**Pattern matched**: SOL-Defi-Lending-12 (perpetual debt — user cannot exit), cross-organ wiring gap.

---

### AUC-M-01 — `removeAuction` (owner / positions) wipes sale state without lifting Disco freezes (MAJOR)

**Location**: `removeAuction` line 273–277; `_clearMBRNSale` line 662–678.

**Description**: `owner` or `config.positionsContract` may force-close the MBRN sale. `_clearMBRNSale` deletes per-asset allocations and clears `mbrnSaleActive`, but never calls `ltvDiscoSink.clearBadDebtFreeze` for the assets it's wiping. Disco's freeze stays active, and there's no path to re-arm via CDP because Disco rejects with `AuctionAlreadyActive(asset)`.

**Impact**: A single admin/positions call permanently freezes every asset in the in-flight sale. While owner trust is assumed, there is no recovery — the Auction has no allocation state to drive `clearBadDebtFreeze` after `_clearMBRNSale` has wiped it. The freeze is permanent.

**Recommendation**: In `_clearMBRNSale`, BEFORE deleting each allocation, call `ltvDiscoSink.clearBadDebtFreeze(asset, alloc.cdtFulfilled)`. Also consider gating `removeAuction` behind a 2-step admin pattern given its DoS surface.

**Pattern matched**: SOL-Basics-AC-2 (admin paths without state-symmetry callbacks).

---

### AUC-M-02 — Buyers (via `buySuppliedMBRN`) can sandwich the discount tick (MAJOR — economic)

**Location**: `_getDiscountRatio` line 602–616 used by `_buy` line 420; mempool exposure.

**Description**: The discount curve advances at `discountIncreaseTimeframeS` ticks. Once the discount rises by `discountIncrease`, the buyer's CDT-per-MBRN cost drops. A patient buyer can:

1. Watch for `nowTs == ticks * timeframeS + delayWindow` boundaries.
2. Submit `buySuppliedMBRN` in the same block the discount ticks higher.
3. Drain the allocation at the new (lower) price.

This is the **canonical sandwich pattern** (SOL-AM-SandwichAttack-1, SOL-Defi-AS-2). There is no `minMbrnOut` or `maxCdtIn` parameter; buyers cannot opt out of accepting whatever discount the tick gives. Conversely, the protocol cannot enforce a minimum CDT recovery per fill — the buyer always wins on the discount-up race.

Note: this is partially a design feature (depositor-funded auctions are intended to settle at high discount when MBRN supply is large vs CDT debt). But the lack of any slippage knob makes the design **strict** rather than negotiated.

**Impact**: Predictable economic loss to depositors during cascade-induced auctions. Patient buyers extract maximum discount. Depositors lose proportionally more MBRN per CDT recovered.

**Recommendation**: 
- Add `minMbrnOut` and `maxCdtIn` parameters to `buySuppliedMBRN`. Buyers who specify tight bounds may revert if a sandwich attempt races them, protecting their own slippage. Depositors still lose under the discount curve, but the auction's worst-case predictability improves.
- Or: cap `discountIncrease * ticks` to a per-call ceiling (e.g., 1% per buy). The buyer is then forced to spread fills, allowing more buyers to participate at intermediate ticks.
- Document the depositor-as-counterparty risk explicitly.

**Pattern matched**: SOL-AM-SandwichAttack-1, SOL-Defi-AS-2 (no deadline), SOL-Defi-AS-7 (no slippage protection), SOL-Defi-AS-11 (minAmountOut).

---

### AUC-M-03 — `startAuction` never pulls the fee-auction asset (MAJOR — wiring gap)

**Location**: `startAuction` line 217–236.

**Description**: The function takes `(denom, amount)` and records `feeAuctions[denom].auctionAssetAmount += amount`, but never pulls `amount` of `denom` from the caller. The assumption is that the caller (owner / positions / staking) pre-sent the tokens via an out-of-band push. There is no balance check; the state advances regardless.

If a caller forgets the push, `swapForFee` later "drains" the auction but no tokens move (per AUC-C-01). If a malicious owner advances the state by `amount = MAX_uint256`, `swapForFee` would compute oversized payouts when the transfer side is implemented.

**Impact**: Accounting drift; same root cause as AUC-C-01 — the contract treats `auctionAssetAmount` as authoritative without backing.

**Recommendation**: Pull the asset using a token registry (admin-set per denom):

```solidity
IERC20 token = _resolveToken(denom);
token.safeTransferFrom(msg.sender, address(this), amount);
```

If the design intent is that the caller pre-pushes, at least sanity-check `token.balanceOf(address(this)) >= feeAuctions[denom].auctionAssetAmount` post-update.

**Pattern matched**: SOL-AM-DA-1 (accumulator inflated without asset transfer), companion to AUC-C-01.

---

### AUC-Mn-01 — `_firstActiveAsset` / `_activeAssetCount` / `_clearMBRNSale` scale O(N) with asset count (MINOR)

**Location**: `_firstActiveAsset` line 620–631; `_activeAssetCount` line 633–638; `_clearMBRNSale` line 662–678.

**Description**: All three loops iterate `saleAssets.length`. Each `buySuppliedMBRN` (and its recursion up to depth 3) calls `_firstActiveAsset`. With `N` allocations, the cost is `O(N²)` (recursive walk; each walk is O(N)). The CDP queues one allocation per asset; if a multi-asset cascade triggers, `N` could grow to the number of distinct collateral assets (~few dozen).

`_clearMBRNSale` is also O(N) — bounded by the same dozen.

**Impact**: Practical gas use is manageable today (small N). The risk grows with the asset universe. Not exploitable as DoS at current scale; flagged for future-proofing.

**Recommendation**: Track an `_activeAssetHead` cursor that points to the lowest-index active asset. Update on insert/remove. `_firstActiveAsset` becomes O(1). `_activeAssetCount` is rarely needed in hot paths — recompute lazily or cache.

**Pattern matched**: SOL-Basics-AL-9, SOL-Basics-AL-10.

---

### AUC-Mn-02 — `buySuppliedMBRN` external self-recursion via `this.buySuppliedMBRN` (MINOR — gas / external-call surface)

**Location**: `buySuppliedMBRN` line 398.

**Description**: The function recurses via `this.buySuppliedMBRN(depth + 1, buyer, carry)` — an external CALL to its own address. The `recursiveCall` flag is set via `buyerOverride != address(0)`, and the function guards `if (recursiveCall && msg.sender != address(this)) revert SelfCallRequired();`.

The external self-call adds ~2300 gas per recursion (CALL overhead) and exposes a re-entry surface — although the `SelfCallRequired` guard closes it. A future patch that loosens the guard (e.g., to allow Auction-to-Auction proxy calls) would expose a critical reentrancy vector.

**Impact**: Minor today (guard is tight). Forward-looking concern.

**Recommendation**: Refactor `_buy` to accept the `(depth, buyer, sentCdt)` tuple directly and loop internally for up to `MAX_BUY_RECURSION_DEPTH` iterations, avoiding the external self-call. Cheaper and removes the re-entry surface entirely:

```solidity
function _buyLoop(uint256 depth, address buyer, uint256 sentCdt) internal returns (uint256 mbrnPaid, uint256 cdtUsed) {
    for (uint256 i = 0; i <= MAX_BUY_RECURSION_DEPTH && sentCdt > 0; ++i) {
        if (!mbrnSaleActive || _firstActiveAsset() == bytes32(0)) break;
        (uint256 step_mbrn, uint256 step_cdt) = _buy(depth + i, buyer, sentCdt);
        mbrnPaid += step_mbrn;
        cdtUsed += step_cdt;
        sentCdt -= step_cdt;
    }
}
```

**Pattern matched**: SOL-AM-ReentrancyAttack-2 (untrusted external call — though here it's self-call, the pattern principle applies).

---

### AUC-Mn-03 — `fulfillBadDebt`'s "applied vs sentCdt" interface is confusing (MINOR / UX)

**Location**: `fulfillBadDebt` line 325–362.

**Description**: The caller passes `sentCdt`, but only `applied = min(sentCdt, outstanding)` is pulled. The `refund` (returned) is informational — the user keeps their non-pulled CDT in their wallet. The function emits `BadDebtFulfilled(payer, asset, applied, refund, assetClosed)` which suggests a refund flow.

If front-end devs (or downstream contracts) compute their required approval based on `applied`, they may approve less than `sentCdt` and the `safeTransferFrom` reverts. The function's interface signature implies an over-pay-and-refund pattern that does NOT exist on-chain.

**Impact**: UX/integration trap. No funds at risk; the revert is the only failure.

**Recommendation**: Rename `sentCdt` to `maxCdt` and the event field `refund` to `unspent`. NatSpec the actual semantics: "Only `applied` CDT is pulled; caller approves at least `applied`. `maxCdt` is the upper bound."

**Pattern matched**: SOL-Basics-AC-1 (naming clarity).

---

### AUC-Inf-01 — `mbrnSale.supplier` stored as `msg.sender` (i.e., `ltvDiscoContract`), never consulted (INFORMATIONAL)

**Location**: `startMBRNSale` line 299; `MBRNSale` struct.

**Description**: The `supplier` field captures the LtvDisco address but is never read elsewhere in the contract. Dead field.

**Recommendation**: Remove or use it (e.g., as the second-leg sanity check on `sendMBRNForSale` callbacks).

---

### AUC-Inf-02 — `_terminateAsset` unreachable branch (already documented) (INFORMATIONAL)

**Location**: `_buy` line 459–465 NatSpec.

**Description**: The defense-in-depth revert on `newUsed > alloc.mbrnAllocated` is structurally unreachable per the on-path math. Already NatSpec'd ("This branch is therefore unreachable under non-adversarial inputs and leaves a single uncovered branch in `forge coverage`"). Aligned with SKILL.md debug-find #9 — coupled-threshold dead branches.

---

### AUC-Inf-03 — No `ReentrancyGuard` on any external function (INFORMATIONAL)

**Location**: All external functions.

**Description**: Consistent with the port-wide pattern (SKILL.md debug-find #4). The CEI ordering inside `_buy` and `fulfillBadDebt` is correct, and the involved tokens (CDT, MBRN) are protocol-owned standard ERC20s without callbacks. Practical exploit surface is bounded. Add `nonReentrant` on `swapForFee`, `buySuppliedMBRN`, `fulfillBadDebt` once `swapForFee` accepts arbitrary fee-asset ERC20s (per AUC-C-01 fix), since fee assets may be ERC777 / hook-enabled tokens.

---

## Positive observations

1. **Hard-cap defense-in-depth** — `_buy` reverts on `newUsed > alloc.mbrnAllocated`; LtvDisco.sendMBRNForSale also reverts on the same bound AND on `mbrnUnderAssetSnapshot`. Dual check across two contracts.
2. **CEI ordering in `_buy`** — state (`alloc.mbrnUsed`, `alloc.cdtFulfilled`, `mbrnSale.cdtFulfilled`) is mutated BEFORE the external `ltvDiscoSink.sendMBRNForSale` call. SOL-AM-ReentrancyAttack-2 mitigated.
3. **Recursion depth bounded** — `MAX_BUY_RECURSION_DEPTH = 3` plus the runtime check eliminates unbounded recursion. SOL-Basics-AL-9 mitigated.
4. **`paid == 0` and `mbrnAllocation == 0` rejected** — zero-amount guards on every entry path.
5. **CDT explicitly forbidden as fee-asset denom** (`startAuction` line 221) — prevents the obvious self-referential loop on `swapForFee`. Lines up with `inv_no_cdt_in_fee_auctions`.
6. **Discount ratio capped at 99%** — `DISCOUNT_CAP = 99e16` ensures `priceFactor >= 1e16`; division by zero in `mulRatio(cdtUsed, 1e18, priceFactor)` is impossible.
7. **Floor-rounding on `mbrnPaid`** — protocol never overpays MBRN; the exact-cap branch at line 449–453 restores `outstandingMbrn` when the cdt clamp was the binding constraint, preventing dust-stranded allocations.
8. **Discount auth gates tight** — `startAuction` requires owner/positions/staking; `startMBRNSale` requires `ltvDiscoContract`; `removeAuction` requires owner/positions; admin setters all `onlyOwner`.
9. **Config field hard caps validated at construction and config-change** — `_validateConfig` + per-field `_applyConfigChange` checks.

## Cross-organ scope notes

The Auction depends on Disco's `clearBadDebtFreeze` to lift the freeze. Today only the CDT-covered path triggers this (AUC-C-02). Both organs need symmetric fixes:

1. Auction always calls `clearBadDebtFreeze` on termination (both paths) AND on `removeAuction`.
2. Disco's `clearBadDebtFreeze` is updated to compute shortfall from the passed `cdtFulfilled` (rather than overwriting `a.cdtFulfilled` with a value that may equal `cdtBadDebt` on the covered path but not on the exhausted path).

`ReentrancyGuard` absence (SKILL.md debug-find #4) applies here. Once `swapForFee` pulls arbitrary ERC20 fee assets (per AUC-C-01 fix), `nonReentrant` becomes mandatory on `swapForFee`, `startAuction`, `buySuppliedMBRN`, `fulfillBadDebt`.
