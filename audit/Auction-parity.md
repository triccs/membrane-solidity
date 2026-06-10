# Auction — Rust ↔ Solidity Parity Audit

**Date**: 2026-05-10
**Rust source**: `/Users/EBmic/membrane-core/contracts/auction/src/{contracts.rs,state.rs}` (~1306 lines)
**Solidity port**: `/Users/EBmic/membrane-solidity/contracts/Auction.sol` (679 lines)
**Reference**: BAD_DEBT_WATERFALL.md §2 (depositor-funded MBRN sale), SOLIDITY_PORT_GUIDE.md "Auction" notes (lines 218-224), Quint `auction.qnt`.

## Summary

| Severity | Count |
|---|---|
| Critical | 3 |
| Major | 4 |
| Minor | 4 |
| Informational | 3 |
| **Total** | **14** |

The Solidity port faithfully reproduces the two-auction shape (FeeAuction map + singleton MBRNSale), and the discount-curve math (initial + ticks * increase, capped at 99%) is a 1:1 transcription with one important divergence: the Rust contract pulls `desired_asset` (not CDT) on `swap_for_fee` and uses TWAP oracles to value both sides; the port collapses that to a flat `cdtIn → payout = (1-d) * cdtIn` computation with NO ORACLE READ and NO PULL/PAY. The MBRN-sale path has the right control-flow shape (`buySuppliedMBRN` recursion bounded at depth 3, even-split-then-leftover) but the per-asset distribution algorithm has been simplified to a "lowest-active-first" walk rather than the Rust even-split with proportional clamping. The `DebtAuction` storage IS cleanly removed per the port plan.

---

## Divergences

### A-D-01 — `swapForFee` body is *completely* mechanically different (CRITICAL)

**Rust** (`contracts.rs:437-628 swap_with_the_contracts_desired_asset`):

- Caller sends ONE coin of `config.desired_asset` (oracle-priced; default `uosmo`). The function:
  1. Calls oracle TWICE — once for `desired_asset` price, once for the fee-auction's asset price.
  2. Applies discount to the auction-asset value.
  3. Computes overpay/under-pay branches with a proper exchange-rate math.
  4. Routes proceeds via three branches:
     - `desired_asset == mbrn_denom` → forwards MBRN to `ltv_disco.AddDepositTokenRevenue` with `per_asset_distribution`.
     - `desired_asset == cdt_denom` → forwards CDT to `revenue_distributor.SetPromises`.
     - Else and `send_to_stakers` → `staking.DepositFee`.
     - Else → BankSend to `governance_contract`.
  5. Sends `successful_swap_amount` of the fee asset to caller.
  6. Refunds overpay.

**Solidity** (`Auction.sol:243-269 swapForFee`):

```solidity
function swapForFee(bytes32 denom, uint256 paid) external returns (uint256 payout) {
    ...
    uint256 grossPayout = MembraneMath.mulRatio(paid, effFactor, DECIMAL_FRACTIONAL);
    payout = grossPayout > a.auctionAssetAmount ? a.auctionAssetAmount : grossPayout;
    ...
    emit FeeSwap(...);
}
```

No oracle. No pull. No payout transfer. No proceeds routing. No overpay refund. The function is an accounting-decrement-only stub.

**Impact (Critical)**:
- Rust contract is fully wired with oracle pricing and 4-way proceeds routing.
- Solidity does NONE of that — combined with the previously-flagged `swapForFee` wiring gap (see `Auction-findings.md` AUC-C-01), the function still does not move tokens.
- Disco-MBRN proceeds path (`mbrn_denom` branch) does not exist in the port — the LtvDisco-style fee distribution is silently lost.
- The desired-asset → proceeds → governance/stakers/revenue routing surface is unimplemented.

**Recommendation**: Implement the full Rust flow with two oracle reads, the proceeds router, the pull/payout/refund triad, and the per-asset-distribution forwarding to RevDist/Disco.

---

### A-D-02 — `_buy` per-asset distribution differs from Rust `buy_supplied_mbrn` (CRITICAL)

**Rust** (`contracts.rs:1043-1237 buy_supplied_mbrn`):

- Identifies ALL `active_indices` (active = `mbrn_allocated > mbrn_used && cdt_bad_debt > cdt_fulfilled`).
- Computes `mbrn_per_asset = total_mbrn / N`, `cdt_per_asset = effective_cdt / N`.
- For EACH active asset, applies a 5-branch limiter that proportionally adjusts whichever side (MBRN or CDT) is binding (qnt:1109-1139). Net: each asset gets its proportional share, with proportional shrinkage when one side runs out.
- Sums `total_mbrn_used`, `total_cdt_used`, completes assets, sends a SINGLE Debt.FulfillBadDebt for the totals, queues separate `ClearBadDebtFreeze` per completed asset.
- Recursive redistribution on leftover CDT, bounded at `MAX_BUY_MBRN_DEPTH = 3` — only when allocations remain.

**Solidity** (`Auction.sol:412-486 _buy`):

- Calls `_firstActiveAsset()` and only operates on the SINGLE lowest-index active allocation. Loops via outer `buySuppliedMBRN` recursion.
- Computes `priceFactor = 1 - d` directly (no MBRN oracle!) and translates `cdtUsed` into `mbrnPaid` via `mbrnPaid = floor(cdtUsed / priceFactor)`.
- Hard-cap defense-in-depth revert on `newUsed > alloc.mbrnAllocated`.

**Impact (Critical)**:
- **No oracle dependency** in port vs Rust's `calculate_mbrn_for_cdt` (which queries the MBRN TWAP, then applies discount). This is *intended* per BAD_DEBT_WATERFALL §2.4 ("No TWAP. The auction is driven solely by its discount curve"). However it means the port treats `1 MBRN = 1 CDT` at parity, then applies discount. Rust prices MBRN via oracle (TWAP) first.
- **Per-asset distribution policy diverges**: Rust spreads CDT EVENLY across active assets; Solidity drains the lowest-index asset first and recurses. With 3+ allocations, the Rust policy gives a clean even distribution; the Solidity policy concentrates fills.
- The recursion bound IS preserved (`MAX_BUY_RECURSION_DEPTH = 3`), and the port adds a `ltvDiscoSink.sendMBRNForSale(asset, mbrnPaid, buyer)` external call for actual MBRN delivery (Rust uses `LtvDiscoExecuteMsg::SendMBRNForSale`).

**Recommendation**: Confirm the parity-vs-oracle question with stakeholder. If BAD_DEBT_WATERFALL.md §2.4 is canonical (no oracle), the per-asset distribution policy still needs to match Rust's even-split for fair allocation across assets. Replace `_firstActiveAsset()` with an even-walk over `saleAssets`.

---

### A-D-03 — MBRN-exhaustion termination path missing `clearBadDebtFreeze` (CRITICAL — re-confirmed)

**Rust** (`contracts.rs:1180-1189`): Loop `for (asset, cdt_amount) in &completed_assets` — completed assets are added on **either** `alloc.mbrn_used >= alloc.mbrn_allocated || alloc.cdt_fulfilled >= alloc.cdt_bad_debt` (line 1160). Every termination triggers `ClearBadDebtFreeze`.

**Solidity** (`Auction.sol:479-485`): `if (cdtCovered && address(ltvDiscoSink) != address(0))` — **only the `cdtCovered` branch** clears the freeze. MBRN-exhausted (case (a)) does NOT.

**Impact (Critical)**: Disco freeze permanently stuck for any asset whose MBRN is drained at high discount before CDT is covered. Already reported as `Auction-findings.md` AUC-C-02; reaffirmed by Rust source — Rust does NOT have this bug.

**Recommendation**: Unconditionally call `clearBadDebtFreeze` on the termination edge. Pass `alloc.cdtFulfilled` for case (a) and `alloc.cdtBadDebt` for case (b) consistently.

---

### A-D-04 — `_clearMBRNSale` does not call `clearBadDebtFreeze` per asset (MAJOR)

**Rust** (`contracts.rs:398-417 remove_auction`): Rust's `remove_auction` removes the DEPRECATED DebtAuction (not the MBRN sale). The port has hijacked the function name to wipe MBRN sale state.

**Solidity** (`Auction.sol:273-277, 662-678`): `removeAuction` clears the singleton MBRN sale without notifying Disco. Per `Auction-findings.md` AUC-M-01, this orphans the freeze on every asset in the sale.

**Impact (Major)**: Owner/positions can permanently DoS Disco deposits for affected assets via one call.

**Recommendation**: In `_clearMBRNSale`, before deleting each allocation, call `ltvDiscoSink.clearBadDebtFreeze(asset, alloc.cdtFulfilled)`.

---

### A-D-05 — `startAuction` does not pull the fee asset (MAJOR — pre-existing)

**Rust** (`contracts.rs:257-262`): Validates `info.funds.len() == 1`, then `auction_asset.amount = info.funds[0].amount` — the asset is PUSHED INTO THE CONTRACT via Cosmos-side `info.funds` (the standard "asset attached" model).

**Solidity** (`Auction.sol:217-236`): No pull. Caller is trusted to have pre-pushed the asset out-of-band.

**Impact (Major)**: Documented in `Auction-findings.md` AUC-M-03. Per Cosmos→EVM Translation Rule 1, the `info.funds` push translates to a `safeTransferFrom` in the EVM port.

**Recommendation**: `IERC20(_resolveToken(denom)).safeTransferFrom(msg.sender, address(this), amount)` — requires a `denom -> IERC20` registry (admin-managed).

---

### A-D-06 — `swap_for_mbrn` (DebtAuction path) — Rust returns early; Solidity drops entirely (INFORMATIONAL/correct)

**Rust** (`contracts.rs:728-732`): The function exists but unconditionally returns `Err(...)` with "Debt auctions deprecated".

**Solidity** (entirely absent): Port plan (SOLIDITY_PORT_GUIDE.md line 223) calls for omitting `DebtAuction` struct. The port correctly drops the function. ✓

**Impact**: None — port plan satisfied.

---

### A-D-07 — `start_auction` Rust handles per_asset_distribution accumulation; Solidity drops it (MAJOR)

**Rust** (`contracts.rs:269-296`): On adding to an existing FeeAuction, the function MERGES `per_asset_distribution` — for each new entry, either accumulates amount into the matching denom OR appends. This is how the FeeAuction's revenue gets split downstream.

**Solidity** (`Auction.sol:217-236`): `startAuction` takes only `(denom, amount)`. No `per_asset_distribution` parameter; no accumulation logic. The downstream `swap_with_the_contracts_desired_asset` proceeds-routing branch (which consumes `per_asset_distribution` for the `mbrn_denom` and `cdt_denom` paths) cannot function.

**Impact (Major)**: The downstream MBRN/CDT proceeds routing in Rust requires `per_asset_distribution` to know how to split fees among DiscoStakers / RevDist / Affiliates. The Solidity port has structurally removed this surface — any future wiring of `swapForFee` proceeds routing will face a missing data source.

**Recommendation**: Add `Asset[] perAssetDistribution` to the FeeAuction struct, plumb through `startAuction` + accumulation, expose via getter for `swapForFee`'s downstream calls.

---

### A-D-08 — `start_mbrn_sale` aggregation behavior subtly diverges (MAJOR)

**Rust** (`contracts.rs:855-932 start_mbrn_sale`):
- If sale exists and asset allocation EXISTS, **increments `mbrn_allocated += mbrn_allocation` and `cdt_bad_debt += max_cdt`** (qnt:891-905).
- If sale exists and asset allocation does NOT exist, appends.
- If sale does not exist, creates a new sale with one allocation.

**Solidity** (`Auction.sol:289-317 startMBRNSale`):
- `if (saleAssetActive[asset]) revert MBRNSaleAlreadyActive();` — REJECTS top-up of an existing allocation.
- Otherwise creates a fresh allocation.
- `mbrnSale.maxCdt += maxCdt;` — only the running total is summed.

**Impact (Major)**: Rust permits re-arming an asset's allocation with more debt during an active sale (e.g., a subsequent CDP liquidation adds to the existing bad-debt pile for the same asset). Solidity rejects this — any cascade-time call from CDP for an already-active asset will revert, leaving downstream bad debt unrecorded. The CDP's `_absorbBadDebt` cascade per BAD_DEBT_WATERFALL.md §2.1 is at risk.

**Recommendation**: Replicate Rust's accumulation: if `saleAssetActive[asset]`, increment `mbrnAllocated += mbrnAllocation` and `cdtBadDebt += maxCdt`. Reserve the revert path for true duplicate-init errors.

---

### A-D-09 — `fulfill_bad_debt` Rust forwards CDT to debt contract; Solidity keeps in-contract (MAJOR)

**Rust** (`contracts.rs:981-1000`): On `applied > 0`, builds a `WasmMsg::Execute` to `debt_contract.FulfillBadDebt` and sends `applied` CDT as `info.funds`. This actually BURNS the CDT through the debt contract.

**Solidity** (`Auction.sol:340-348`):

```solidity
// The applied CDT is logically burned against pending_bad_debt — the
// CDP organ owns the burn-against-debt accounting in Phase D.
Tokenfactory.pull(cdt, msg.sender, address(this), applied);
alloc.cdtFulfilled += applied;
mbrnSale.cdtFulfilled += applied;
```

The CDT is pulled into the Auction contract but never forwarded for burning. The accounting counters advance.

**Impact (Major)**: CDT accumulates in the Auction contract; the CDP's `pending_bad_debt` accounting is bypassed. Bad-debt conservation invariant (BAD_DEBT_WATERFALL conservation §) breaks: `amount_recorded_at_T0` != `reserve_drained + disco_cdt_fulfilled + ...` because the CDT never reaches the burn site.

**Recommendation**: After `Tokenfactory.pull`, forward to the debt/CDP contract. Either via an `IDebtContract.fulfillBadDebt(amount)` interface or via `cdt.burn(address(this), applied)` if Auction holds burn role. Match Rust's downstream.

---

### A-D-10 — Refund flow on `fulfill_bad_debt` overpay (MINOR)

**Rust** (`contracts.rs:991-1000`): Constructs an explicit refund BankSend for `coin.amount - applied`.

**Solidity** (`Auction.sol:325-348`): Computes `refund = sentCdt - applied` but only pulls `applied`. The user retains the un-pulled CDT in their wallet (functionally equivalent).

**Impact (Minor)**: UX-only. The Solidity approach is correct net-of-pull (only `applied` leaves the user). Documented in `Auction-findings.md` AUC-Mn-03.

**Recommendation**: Rename `sentCdt` → `maxCdt` and document the over-approve/under-pull semantics. No behavioral change needed.

---

### A-D-11 — Delay window math: Rust uses `delay_window_minutes`; Solidity uses `delayWindowM` (INFORMATIONAL)

**Rust** (`contracts.rs:456-462, 638-650`): `delay_window_seconds = config.delay_window_minutes * 60` BUT — critically — `delay_window_seconds = 0u64 if config.desired_asset == config.mbrn_denom`. The MBRN proceeds path skips the delay.

**Solidity** (`Auction.sol:602-616`): `delayS = config.delayWindowM * 60` — no MBRN-bypass branch. The same delay applies to the FeeAuction discount curve regardless of desired_asset.

**Impact (Informational)**: Since `swapForFee` in the port doesn't actually swap, the discount curve's delay-zero-for-MBRN behavior doesn't kick in. After A-D-01 is fixed (oracle pull/transfer wired), the MBRN-bypass branch will be needed. Currently dormant.

**Recommendation**: When wiring A-D-01, replicate the `desired_asset == mbrn_denom ? 0 : delay_window_minutes * 60` branch.

---

### A-D-12 — Discount-curve cap divergence: Rust `max(0.01)`; Solidity `min(99e16)` (INFORMATIONAL, equivalent)

**Rust** (`contracts.rs:669-672`): `discount_ratio = (1 - current_discount).max(Decimal::percent(1))` — clamps the *price ratio* at 1%, equivalent to capping the discount at 99%.

**Solidity** (`Auction.sol:614`): `if (total > DISCOUNT_CAP) return DISCOUNT_CAP;` where `DISCOUNT_CAP = 99e16`. The port returns the discount; the price factor is computed elsewhere as `1e18 - discount`.

**Impact**: Mathematically equivalent. Different representation only.

---

### A-D-13 — Buyer auth on recursive `BuySuppliedMBRN` (INFORMATIONAL)

**Rust** (`contracts.rs:1050-1059`): When `buyer.is_some()`, requires `info.sender == env.contract.address`. This permits the contract to set the buyer on recursive calls.

**Solidity** (`Auction.sol:376-377`): `if (recursiveCall && msg.sender != address(this)) revert SelfCallRequired();` — matches Rust exactly. ✓

**Impact**: None — parity.

---

### A-D-14 — Even-split: Rust truncates per-asset CDT/MBRN; Solidity processes sequentially (covered in A-D-02)

Already in A-D-02. Listed here for completeness against `auction.qnt:BuySuppliedMBRN` semantic.

---

## Confirmation of port-plan items

- **Two-auction model (FeeAuction + MBRNSale singleton)**: ✓ same shape.
- **Discount-curve math (initial + ticks * increase, capped 99%)**: ✓ ported correctly.
- **`MAX_BUY_RECURSION_DEPTH = 3`**: ✓ preserved.
- **DROPPED legacy `DebtAuction` storage**: ✓ cleanly removed (struct, state, function body all gone; only the deprecated `swap_for_mbrn` returns an early error in Rust). Port plan satisfied.

## Cross-reference

Existing findings already documented in `Auction-findings.md` (lines 23-263). This parity audit confirms:
- AUC-C-01 (swapForFee no pull/transfer) — **also covers oracle reads + proceeds routing missing**.
- AUC-C-02 (MBRN-exhaustion freeze) — **Rust does NOT have this bug; Solidity introduced the divergence**.
- AUC-M-01 (removeAuction missing clearBadDebtFreeze) — Rust path doesn't apply because Rust's `remove_auction` only clears the deprecated DebtAuction. The port's MBRN-wipe behavior is novel.
- AUC-M-03 (startAuction no pull) — **Translation Rule 1 violation per SOLIDITY_PORT_GUIDE.md §"Rule 1"**.

The most consequential gap: the entire `swap_with_the_contracts_desired_asset` proceeds-routing infrastructure (oracle reads, 4-way routing, per_asset_distribution accumulation) is absent in the port.
