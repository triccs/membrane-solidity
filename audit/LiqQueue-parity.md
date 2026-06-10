# LiqQueue — Rust ↔ Solidity Parity Audit

**Date**: 2026-05-10
**Rust source**: `/Users/EBmic/membrane-core/contracts/liq-queue/src/{bid.rs, contract.rs}` (~1700 lines combined)
**Solidity port**: `/Users/EBmic/membrane-solidity/contracts/LiqQueue.sol` (819 lines)
**Reference**: SOLIDITY_PORT_GUIDE.md §"CDP / Liquidation Engine / Liq Queue (Phase B)" (lines 175-180), Quint `liq_queue.qnt`, Liquity scale-product paper.

## Summary

| Severity | Count |
|---|---|
| Critical | 3 |
| Major | 4 |
| Minor | 5 |
| Informational | 3 |
| **Total** | **15** |

The Liquity-style premium-walk math (`productSnapshot`, `epochScaleSum`, `currentEpoch`) is **largely faithful**: same lowest-premium-first walk, same `S += P × E/D` accumulator, same `P *= (1 - Q/D)` decay. The `_drainSlot` path correctly bumps epoch and resets product. HOWEVER:

1. **Scale-bump path is elided** (Solidity skips the Liquity `< 1e9` truncation that prevents product underflow). The skip is *justified by* the constants `MIN_PREMIUM = 1` / `MAX_BID_THRESHOLD = 10_000_000` — but at 18-decimal CDT scale, the threshold is meaningless (1e-12 CDT). The justification is unsound; see LQ-D-06.
2. **`_drainSlot` deletes `bidIndex` entries without iterating per-bid accrual**. The Rust path consults `read_epoch_scale_sum` to RECOVER bidder claims after a drain — Solidity writes `epochScaleSum` but never reads it. Bidders lose pending collateral.
3. **`liquidate()` does not pull collateral; bidders pay CDT for an IOU**.
4. The `set_slot_total` waiting-bid activation routine is missing from the port.

---

## Divergences

### LQ-D-01 — `_drainSlot` deletes `bidIndex` entries; bidder claim recovery is unbuilt (CRITICAL)

**Rust** (`bid.rs:478-589 claim_liquidations`, helpers `bid.rs:779-833 calculate_liquidated_collateral`):

- After a drain bumps `slot.current_epoch += 1`, bidders' bids stay in storage; `calculate_remaining_bid` recognizes the `epoch_diff != 0` case and returns `Decimal256::zero()` for `remaining_bid` (the bid principal is gone).
- For COLLATERAL accrual after a drain, `calculate_liquidated_collateral` calls `read_epoch_scale_sum(bid_for, bid.liq_premium, bid.epoch_snapshot, bid.scale_snapshot)`. This RECONSTRUCTS the bid's pre-drain accrual from the `epoch_scale_sum` snapshot.
- Critically, in `claim_liquidations`, the bid is NOT removed by `_drainSlot` — Rust drain does NOT iterate bids; it just bumps `current_epoch`. The bid lookup remains intact in `read_bid` (`bid.rs:1085-1116`).

**Solidity** (`LiqQueue.sol:700-725 _drainSlot`):

```solidity
uint256 n = s.bids.length;
for (uint256 i = 0; i < n; ++i) {
    delete bidIndex[asset][s.bids[i].id];  // ← removes lookup
}
delete s.bids;
```

The port DELETES every `bidIndex` entry and wipes the `bids` array on drain. Subsequent `claimLiquidations(asset, [bidId])` calls revert with `BidNotFound`.

**Impact (Critical)**: Bidders in a fully-drained slot permanently lose their pending liquidated collateral. The `epochScaleSum` write at line 709 IS the recovery state, but no function ever reads it — search `LiqQueue.sol` for `epochScaleSum` shows zero READ sites. Already in `LiqQueue-findings.md` Finding #1.

**Recommendation**: Match Rust — do NOT delete bids on drain. Let bidders call `claimLiquidations` after a drain; their `epochSnapshot` differs from `s.currentEpoch`, so `_accrualDelta` returns 0, and pending_liquidated_collateral pays out. OR fully implement the Liquity claim-after-drain path (read `epochScaleSum` for `(b.epoch, b.scale)` and `(b.epoch, b.scale+1)`).

---

### LQ-D-02 — Engine never sends collateral to LiqQueue; `liquidate()` burns CDT regardless (CRITICAL)

**Rust** (`bid.rs:439-450`): Burns `repay_amount` of `bid_asset` via `osmosis_proxy.BurnTokens`. The collateral that the queue is "selling" was sent BY THE CALLER (positions contract) as `info.funds` — Cosmos-side `info.funds` push.

**Solidity** (`LiqQueue.sol:496-553`): No `safeTransferFrom(msg.sender, address(this), sentAmount)`. The queue burns CDT but never receives the collateral.

**Impact (Critical)**: Bidders pay CDT (burned), accrue pending collateral, then `claimLiquidations` finds `collateralToken[asset].balanceOf(this) == 0` and the payout reverts. Already in `LiqQueue-findings.md` Finding #2. Translation Rule 1 violation per `SOLIDITY_PORT_GUIDE.md`.

**Recommendation**: At top of `liquidate()`, before any state mutation: `IERC20 token = collateralToken[asset]; if (address(token) != address(0)) token.pull(msg.sender, address(this), sentAmount);`. Pair with `nonReentrant` per `evm-defi-audit` debug-find #4.

---

### LQ-D-03 — `set_slot_total` activation routine missing from port (MAJOR)

**Rust** (`bid.rs:687-752 set_slot_total`):

- Called from `execute_liquidation` at the head of every per-premium walk.
- Iterates `slot.waiting_bids`:
  - If `bid.wait_end <= block_time` → activate (move to `slot.bids`).
  - Else, if `slot.total_bid_amount <= queue.bid_threshold` → activate (capacity available).
- Lazily promotes waiting → active during liquidation.

**Solidity** (`LiqQueue.sol:496-553`): No equivalent. `liquidate()` walks slots in ascending premium and only consumes `s.bids` / `s.totalBidAmount`. Waiting bids are NEVER auto-promoted in the EVM port.

**Impact (Major)**:
- Bids that should be active per the time/threshold check are stuck waiting indefinitely.
- Bidders must call something manually to activate — but there is no such function in `LiqQueue.sol`. (No `processWaitingBids`, no setter.)
- Capital efficiency: capital sitting in waiting bids is dead until a fresh `submitBid` happens (and even then only if the new bid is itself "fits-active").

**Recommendation**: Port `set_slot_total` as `_processWaitingBids(asset, premium, slot)` called at the head of `liquidate()`'s per-slot loop. Mirror Rust's two-branch promotion logic.

---

### LQ-D-04 — Retract bid: Rust restricts withdraw `< minimum_bid` (MAJOR)

**Rust** (`bid.rs:1062-1082 assert_withdraw_amount`):

```rust
if withdrawable_amount - withdraw_amount < minimum_bid && withdrawable_amount - withdraw_amount > Uint256::zero(){
    return Err(ContractError::InvalidWithdrawal { minimum: minimum_bid });
}
```

Rejects partial withdrawals that would leave less than `minimum_bid` as residual.

**Solidity** (`LiqQueue.sol:424-475 retractBid`): No such check. A user can partial-retract leaving any residual amount, including dust.

**Impact (Major)**: Slots accumulate dust bids (1 wei principal). Combined with the lack of minimum-bid floor on `submitBid` (see `LiqQueue-findings.md` Finding #16), the port has no defense against dust-bid spam DoS on `_partialDraw` / `_drainSlot` loops.

**Recommendation**: Add the residual check to `retractBid`:
```solidity
uint256 residue = b.amount > retracted ? b.amount - retracted : 0;
if (residue > 0 && residue < config.minimumBid) revert InvalidWithdrawal();
```

---

### LQ-D-05 — `claim_bid_residue` / `claim_col_residue` residue mechanic missing (MAJOR)

**Rust** (`bid.rs:755-776`):

```rust
fn claim_bid_residue(slot: &mut PremiumSlot) -> Uint256 {
    let claimable = slot.residue_bid * Uint256::one();
    if slot.residue_bid < Decimal256::from_uint256(claimable) { return Uint256::zero(); }
    if !claimable.is_zero() { slot.residue_bid -= Decimal256::from_uint256(claimable); }
    claimable
}
fn claim_col_residue(slot: &mut PremiumSlot) -> Uint256 {
    let claimable = slot.residue_collateral * Uint256::one();
    if !claimable.is_zero() { slot.residue_collateral -= Decimal256::from_uint256(claimable); }
    claimable
}
```

When a claimer gets enough rounded-down fractional accrual to round up to a whole unit, the residue is paid out. Bidder share of dust is preserved.

**Solidity** (`LiqQueue.sol:84-96, 670-692`): The `residueCollateral` and `residueBid` fields are declared in `PremiumSlot` but NEVER WRITTEN OR READ anywhere in the port. The whole-unit residue claim is unimplemented.

**Impact (Major)**: Long-running slots accumulate floor-rounding dust that bidders cannot recover. Liquity dust-handling guarantee violated.

**Recommendation**: Implement `claim_col_residue`/`claim_bid_residue` and wire to `_accrueBid` /  `retractBid` per Rust.

---

### LQ-D-06 — Scale-bump path elided; justification unsound at production scale (MAJOR)

**Rust** (`bid.rs:660-681 execute_pool_liquidation`):

```rust
let product = Decimal256::one() - expense_per_bid;
let new_product = slot.product_snapshot * product;
slot.product_snapshot = if new_product < Decimal256(U256::from(1_000_000_000u64)) {
    slot.current_scale += Uint128::from(1u128);
    Decimal256(slot.product_snapshot.0 * U256::from(1_000_000_000u64)) * product
} else {
    new_product
};
```

When `product` drops below `1e-9` (in DECIMAL_256 scaling), Rust bumps `currentScale` and rescales `product` UP by 1e9. This is the Liquity scale-bump that prevents underflow over long histories.

**Solidity** (`LiqQueue.sol:752-761`):

```solidity
uint256 newProduct = OZMath.mulDiv(s.productSnapshot, remaining, total);
if (newProduct == 0) newProduct = 1; // floor-on-floor safety
// NOTE: Liquity-style scale-bump (1e9 truncation) is NOT modelled
// here because the spec's hard cap MAX_BID_THRESHOLD = 10_000_000
// and MIN_PREMIUM = 1 make remaining/total < 1e-9 unreachable.
```

The justification: `MAX_BID_THRESHOLD = 10_000_000` and `MIN_PREMIUM = 1` bound `remaining/total` away from underflow.

**Problem**: `MAX_BID_THRESHOLD = 10_000_000` (10M raw wei) is the threshold for ACTIVATION (whether bids fit active). It does NOT cap `totalBidAmount`, which can grow unbounded via repeated submissions. Also at 18-decimal CDT scale, 10M wei = 1e-11 CDT — an absurd cap. The constants are either misscaled (1e18 missing) or semantically irrelevant. Either way, the "remaining/total < 1e-9 unreachable" claim does not hold; see `LiqQueue-findings.md` Finding #7 + #8.

**Impact (Major)**: Long-lived slots with many partial draws will see `productSnapshot` shrink to 1 (the floor), at which point `_accrualDelta = b.amount * sumDelta / 1` becomes massively over-rated. Combined with the `newProduct == 0 → 1` clamp, this is a precision-failure-into-precision-explosion path.

**Recommendation**: Implement the scale-bump per Rust:
```solidity
if (newProduct < 1e9) {
    s.currentScale += 1;
    s.productSnapshot = OZMath.mulDiv(s.productSnapshot * 1e9, remaining, total);
} else {
    s.productSnapshot = newProduct;
}
```
Then re-key `epochScaleSum` on `(epoch, scale)` for cross-scale lookups. Note this requires LQ-D-01 to be fixed first (so bidders can actually consume the snapshots).

---

### LQ-D-07 — `submit_bid`: Rust splits active+waiting at threshold; Solidity all-or-nothing (MAJOR)

**Rust** (`bid.rs:71-143`):

- If `slot.total_bid_amount <= queue.bid_threshold`:
  - If `slot.total + bid < threshold + minimum_bid` → activate WHOLE bid (matches port `fitsActive`).
  - **ELSE** → split: activate the under-threshold portion (`threshold - slot.total`) AS A SEPARATE bid (with a new `bid_id`), send the remainder TO WAITING. **Two bids result.**

**Solidity** (`LiqQueue.sol:381-410`):

- If `fitsActive` (entire bid fits) → activate.
- ELSE → entire bid goes to waiting.

The "split a partially-fitting bid" path is missing. The port creates only one bid per call.

**Impact (Major)**: Capital efficiency loss. A bid that would partially-activate in Rust spends `waitingPeriod` in the waiting list in the port. With wide-open thresholds at scale, most bids land in waiting.

**Recommendation**: Port the split logic. Increment `currentBidId` twice when splitting; record both bids in `bidIndex` with appropriate `waiting` flags.

---

### LQ-D-08 — Bid-amount cap `< minimum_bid`: Rust enforces on submit (MAJOR)

**Rust** (`bid.rs:185-223 assert_bid_asset_from_sent_funds`):

```rust
if info.funds[0].amount < minimum_bid {
    return Err(StdError::generic_err(
        format!("Bid amount too small, minimum is {}", minimum_bid)
    ))
}
```

Rust REJECTS any bid below `config.minimum_bid`. This is the dust-bid floor that prevents `_partialDraw` spam DoS.

**Solidity** (`LiqQueue.sol:355-356`): `if (bidAmount == 0) revert ZeroAmount();` — only checks zero, NOT `minimumBid`.

**Impact (Major)**: Already covered in `LiqQueue-findings.md` Finding #16 — dust-bid spam → `_partialDraw` gas-DoS. Translation Rule 1 indirect — Rust enforces it via Cosmos `info.funds` validation; the port preserved the validation point in `_assertBidAssetFromSentFunds` semantics but dropped the floor.

**Recommendation**: `if (bidAmount < config.minimumBid) revert BidTooSmall();` (define error) immediately after the zero check.

---

### LQ-D-09 — `retract_bid` waiting/active branch divergence (MINOR)

**Rust** (`bid.rs:246-307`):

- Waiting bid: caller can retract `waiting_withdraw_amount` UP TO `bid.amount`.
- Active bid: caller pre-accrues `calculate_remaining_bid` + `calculate_liquidated_collateral`, sums residues, then partial-retracts.

**Solidity** (`LiqQueue.sol:436-475`): Same structure — `_accrueBid` is only called when `!loc.waiting`. ✓ Mostly matches.

Difference: when fully retracting an active bid with pending_liquidated_collateral > 0, Rust calls `remove_bid` ONLY IF `withdraw_amount == bid.amount && bid.pending_liquidated_collateral.is_zero()`. So a fully-withdrawn active bid with collateral pending stays in storage so the user can later claim. Solidity removes the bid as soon as `b.amount == 0`, paying out the collateral in the same call. Different but functionally equivalent (the port pays out atomically; Rust requires a second call to `claim_liquidations`).

**Impact (Minor)**: UX/semantics difference. The port's behavior is arguably cleaner.

---

### LQ-D-10 — `_partialDraw` newProduct = 1 floor (MINOR)

**Rust** (`bid.rs:674`): `if new_product < Decimal256(U256::from(1_000_000_000u64))` triggers scale-bump (LQ-D-06).

**Solidity** (`LiqQueue.sol:754`): `if (newProduct == 0) newProduct = 1; // floor-on-floor safety`.

**Impact (Minor)**: The port's floor-at-1 is a numerical hazard (LQ-D-06 covers the real fix). The clamp prevents divide-by-zero in `_accrualDelta` but allows precision rot.

---

### LQ-D-11 — `execute_pool_liquidation` filled flag vs Solidity break (INFORMATIONAL)

**Rust** (`bid.rs:621-631`): `filled` flag set when `pool_required_stable <= slot.total_bid_amount`. Outer loop in `execute_liquidation` uses `if filled { break; }`.

**Solidity** (`LiqQueue.sol:517-542`): Loop condition `cdtBudget > 0`; when slot fully consumed and `cdtBudget == 0`, the next iteration's `cdtBudget > 0` check breaks. Effectively equivalent.

---

### LQ-D-12 — `epoch_scale_sum` second-portion logic (`second_scale_sum_snapshot - reference / 1e9`) (CRITICAL — companion to LQ-D-01 + LQ-D-06)

**Rust** (`bid.rs:779-834 calculate_liquidated_collateral`):

```rust
let second_portion = if let Ok(second_scale_sum_snapshot) = read_epoch_scale_sum(
    deps, &bid_for, bid.liq_premium,
    bid.epoch_snapshot,
    bid.scale_snapshot + Uint128::from(1u128),  // ← next scale
) {
    if second_scale_sum_snapshot.0 < reference_sum_snapshot.0 {
        Decimal256::zero()
    } else {
        Decimal256(
            (second_scale_sum_snapshot.0 - reference_sum_snapshot.0) / U256::from(1_000_000_000u64),
        )
    }
} else { Decimal256::zero() };

let liquidated_collateral_dec = Decimal256::from_uint256(bid.amount)
    * (first_portion + second_portion)
    / bid.product_snapshot;
```

When a bid's scale was bumped during liquidation, the bid's accrual spans TWO scales: `bid.scale_snapshot` (first portion) and `bid.scale_snapshot + 1` (second portion, divided by `1e9` to account for the bump). This is the Liquity recovery path.

**Solidity** (`LiqQueue.sol:680-692 _accrualDelta`):

```solidity
if (b.epochSnapshot != s.currentEpoch) return 0;
if (b.productSnapshot == 0) return 0;
if (s.sumSnapshot <= b.sumSnapshot) return 0;
uint256 sumDelta = s.sumSnapshot - b.sumSnapshot;
return OZMath.mulDiv(b.amount, sumDelta, b.productSnapshot);
```

ONLY computes the live `s.sumSnapshot - b.sumSnapshot` delta. No `epochScaleSum` read. No second-portion handling. When epochs differ, returns 0 — but Rust's `epoch_diff != 0` returns 0 for the bid principal while STILL allowing collateral accrual via the snapshot reads.

**Impact (Critical)**: After a drain, Rust bidders recover their accrued collateral via the epoch-scale-sum lookup. Port bidders cannot. Same bug surface as LQ-D-01 — twin findings. Once LQ-D-01 is fixed by keeping bids in storage post-drain, LQ-D-12 must be wired so `_accrualDelta` consults `epochScaleSum` when `b.epochSnapshot != s.currentEpoch`.

**Recommendation**: After fixing LQ-D-01, rewrite `_accrualDelta`:
```solidity
if (b.epochSnapshot != s.currentEpoch) {
    // Read closed-epoch sum for bid's scale and scale+1.
    uint256 closed = epochScaleSum[_epochScaleKey(asset, premium, b.epochSnapshot, b.scaleSnapshot)];
    uint256 next   = epochScaleSum[_epochScaleKey(asset, premium, b.epochSnapshot, b.scaleSnapshot + 1)];
    uint256 first  = closed > b.sumSnapshot ? closed - b.sumSnapshot : 0;
    uint256 second = next > closed ? (next - closed) / 1e9 : 0;
    return OZMath.mulDiv(b.amount, first + second, b.productSnapshot);
}
// ... live-epoch path
```

---

### LQ-D-13 — `addQueue` premium-to-decimal-multiplier conversion (INFORMATIONAL)

**Rust** (`bid.rs:48-53` + `contract.rs initial_slots`): `liq_premium = Decimal256::percent(1) * Decimal256::from_uint256(premium)`. So premium index 0 → 0%, premium index 1 → 1%, etc. (Hard-coded 1% per slot.)

**Solidity** (`LiqQueue.sol:283-290`): `s.liqPremium = p * 1e16;`. Equivalent: 1e16 / 1e18 = 0.01 = 1%. ✓

---

### LQ-D-14 — `validate_position_owner` not ported (`bid_owner` defaults to `msg.sender`) (INFORMATIONAL)

**Rust** (`bid.rs:29`): `valid_owner_addr = validate_position_owner(deps.api, info, bid_owner)?`.

**Solidity** (`LiqQueue.sol:362`): `address ownerAddr = bidOwner == address(0) ? msg.sender : bidOwner;`. Equivalent — the port simplifies the validation to a zero-check.

---

### LQ-D-15 — `addQueue` accepts `IERC20 collateral`; Rust derives from positions contract (INFORMATIONAL)

**Rust** (`contract.rs add_queue`): The queue is keyed by `bid_for_denom` (a String). Collateral token resolution happens implicitly via the Cosmos denom system.

**Solidity** (`LiqQueue.sol:264-293`): Takes `IERC20 collateral` explicitly — necessary because EVM `bytes32` denoms don't auto-map to ERC20 addresses. ✓ Translation rule satisfied.

---

## Confirmation of port-plan items

- **Liquity-style premium-walk math**: largely faithful (modulo LQ-D-06 / LQ-D-12).
- **Bid retraction CEI**: ✓ Rust orders state writes before payouts; port matches.
- **`_drainSlot` semantics — audit found this loses bidder collateral**: ✓ confirmed. **Rust has a DIFFERENT DESIGN** — Rust drain does NOT delete bids; it relies on `epoch_scale_sum` snapshots being CONSULTED at claim time. The port writes the snapshot but never reads it (debug-find #19).

## Most consequential

1. **LQ-D-01 + LQ-D-12**: Combined, these mean any drained slot's bidders permanently lose their accrued collateral. The "recovery via epochScaleSum" path that Rust uses is half-built in the port (write side only).
2. **LQ-D-02**: Collateral never reaches the queue → bidders pay CDT for an unbacked IOU.
3. **LQ-D-06**: Scale-bump elided with an unsound justification → long-lived slots underflow `productSnapshot` to 1, then divisions by 1 over-pay massively.

## Cross-reference

Existing findings in `LiqQueue-findings.md`:
- Finding #1 ← LQ-D-01
- Finding #2 ← LQ-D-02
- Finding #8 ← LQ-D-06
- Finding #11 (residue mechanic) ← LQ-D-05
- Finding #16 (minimum-bid floor) ← LQ-D-08

New in this parity audit: LQ-D-03 (set_slot_total missing), LQ-D-04 (retract minimum_bid check), LQ-D-05 (residue claim mechanic), LQ-D-07 (active+waiting split missing), LQ-D-12 (second-scale claim path missing).
