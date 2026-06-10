# LiqQueue — Security Audit Findings

**Target**: `contracts/LiqQueue.sol` (818 lines)
**Date**: 2026-05-10
**Scope**: Premium-tier bid auction; Liquity-style product/sum pro-rata; bid submission / retraction / claim
**Methodology**: `evm-defi-audit` skill — all 8 scans (A–H) + Solodit 109 checklist

## Executive summary

LiqQueue ports the Quint `liq_queue.qnt` faithfully but inherits two critical bugs from the Liquity scale-product approach as applied here:

1. **`_drainSlot` deletes all `bidIndex` entries without first crediting each bid's pending collateral.** The state needed to recover post-drain — `epochScaleSum` — is **write-only**: nothing in the contract reads it. Bidders in a fully-drained slot permanently lose their claim.
2. **The slot's CDT is burned in `liquidate()` even though the engine never delivers the collateral the queue is "selling".** Combined with the LiquidationEngine findings (engine never sends collateral, never passes a CDT-equivalent `maxAmount`), bidders pay CDT (burned) for collateral they can never claim.

In addition, the absence of `ReentrancyGuard` combined with `collateralToken[asset]` being an arbitrary ERC20 means a single ERC777-style collateral can reenter via the `claimLiquidations` / `retractBid` payout call. The premium-walk design exposes the bidder market to front-running which is partially mitigated by the `waitingPeriod` only when slots are above threshold.

## Summary table

| # | Severity | Title |
|---|---|---|
| 1 | Critical | `_drainSlot` deletes `bidIndex` for all bids without crediting `pendingLiquidatedCollateral`; `epochScaleSum` is write-only |
| 2 | Critical | `liquidate()` burns bidder CDT but no collateral is ever pulled — bidders pay for an unbacked IOU |
| 3 | Critical | No `ReentrancyGuard`; `collateralToken` payouts in `claimLiquidations` / `retractBid` are reentrant via ERC777 hook |
| 4 | Major | Same-block front-run: attacker submits active bid → `liquidate()` runs → `retractBid` claims discount in one tx |
| 5 | Major | `claimLiquidations` allows duplicate `bidId` in input array — wastes gas; minor griefing but no double-credit |
| 6 | Major | `updateQueue` lowering `maxPremium` orphans bids in slots above the new max — bids unliquidatable but still recallable |
| 7 | Major | `MIN_BID_THRESHOLD = 1_000_000` / `MAX_BID_THRESHOLD = 10_000_000` are raw wei, far too small for 18-decimal CDT |
| 8 | Minor | `_partialDraw` scale-bump elided (1e9 truncation skipped) — design relies on bid-threshold cap that the constants don't actually enforce at scale |
| 9 | Minor | `submitBid` allows `bidOwner != msg.sender` so caller pays CDT for someone else — possible griefing / approval-pulls |
| 10 | Minor | `addQueue` callable by `positionsContract` — if a malicious positions contract is set, it can register junk queues |
| 11 | Minor | `_partialDraw` rebuilds `s.totalBidAmount` via floor-scaled sum — repeated partial draws accumulate dust that desyncs `totalBidAmount` from the sum-of-bid-amounts |
| 12 | Minor | `retractBid` with `amount = 0` retracts FULL bid (per docstring) — silent contradiction with `bidAmount == 0` revert on submit |
| 13 | Informational | `liquidate()` documents `address owner` parameter but `owner_` is unused |
| 14 | Informational | `claimLiquidations` silently skips waiting bids (`continue`) — caller cannot distinguish "no claim" vs "wrong list" |
| 15 | Informational | `updateConfig` admin can overwrite `positionsContract` mid-flight, racing in-flight `liquidate()` calls |

---

## Detailed findings

### 1. [Critical] `_drainSlot` loses bidders' pending collateral

**Location**: `LiqQueue.sol` L700-725

When a slot's CDT is fully consumed (`cdtToConsume == s.totalBidAmount`), `_drainSlot`:

```solidity
s.sumSnapshot += deltaSum;
epochScaleSum[_epochScaleKey(asset, premium, s.currentEpoch, s.currentScale)] = s.sumSnapshot;
uint256 n = s.bids.length;
for (uint256 i = 0; i < n; ++i) {
    delete bidIndex[asset][s.bids[i].id];      // ← removes lookup
}
delete s.bids;                                  // ← removes bid storage

s.totalBidAmount = 0;
s.productSnapshot = DECIMAL_FRACTIONAL;
s.sumSnapshot = 0;
s.currentEpoch += 1;
s.currentScale = 0;
```

Each `Bid b` carries `b.productSnapshot`, `b.sumSnapshot`, `b.epochSnapshot`, and `b.pendingLiquidatedCollateral`. **`_drainSlot` does NOT iterate bids and call `_accrueBid` before deletion.** The bids' uncredited pre-drain share is lost. The contract WRITES `epochScaleSum[key] = s.sumSnapshot` (presumably as recovery state for a Liquity-style closed-epoch read), but **no function ever READS `epochScaleSum`**:

```bash
grep -n epochScaleSum LiqQueue.sol
# → 144 (declaration), 697 (NatSpec), 709 (write), 713 (NatSpec)
```

So:
- `bidIndex[asset][bidId]` is deleted ⇒ `claimLiquidations` reverts with `BidNotFound`.
- The bid's `pendingLiquidatedCollateral` is in `delete s.bids` — gone.
- The `epochScaleSum` recovery path that justifies the deletion is unbuilt.

**Impact**: Bidders in any fully-drained slot lose 100% of the slot's accrued-but-unclaimed liquidation collateral. With ~50 premium tiers and routine liquidations, this affects most active bidders over time.

**Recommendation**: Two options:

(a) Before deletion, iterate bids and call `_accrueBid` on each. Then continue to delete the slot. This is O(n) per drain but correct.

(b) Implement the Liquity recovery path: `claimLiquidations` checks `if (b.epochSnapshot != s.currentEpoch) { read epochScaleSum[key for (b.epoch, b.scale)] and (b.epoch, b.scale+1) }`. This is read-side complexity but lets drain stay O(1) — except the index deletion still breaks bidder lookups, so the index needs to be retained per-epoch.

Option (a) is simpler and matches the actual storage layout. Strongly recommended.

---

### 2. [Critical] `liquidate()` burns bidder CDT for an unbacked IOU

**Location**: `LiqQueue.sol` L496-553

```solidity
if (cdtConsumed > 0) {
    IERC20(address(config.bidAsset)).burn(address(this), cdtConsumed);
}
```

The queue burns `cdtConsumed` CDT from its own balance (sourced from bidder `submitBid` pulls). In exchange, every active bid in the consumed slots gets `pendingLiquidatedCollateral` credited.

But: the `LiquidationEngine` calling `liquidate(asset, maxAmount, sentAmount, owner)` **never transfers** the `sentAmount` collateral to the queue. There is no `safeTransferFrom(msg.sender, address(this), sentAmount)` in `liquidate`. The queue's `collateralToken[asset].balanceOf(address(this))` stays at zero.

When bidders call `claimLiquidations(asset, [bidId])`, the payout `token.send(msg.sender, total)` reverts (insufficient balance) or, if the queue has dust collateral from prior flows, partially drains it on a first-come-first-served basis until exhausted.

**Impact**: Bidders pay CDT (burned). Collateral is never delivered. Bidder funds permanently lost.

**Recommendation**: Either (a) require LiquidationEngine to `safeTransferFrom(msg.sender, address(this), sentAmount)` BEFORE calling `liquidate()`, or (b) have `liquidate()` itself pull collateral from `msg.sender` (the engine) via `safeTransferFrom`. Option (b) is the most defensive — guarantees the queue's accounting matches its balance. Note this would interact with Finding #3 (reentrancy), so add `nonReentrant`.

---

### 3. [Critical] Reentrancy via ERC777-hook collateral payouts

**Location**: `LiqQueue.sol` L460, 470, 596 (`token.send`)

Every payout path uses `SafeERC20.safeTransfer` on `collateralToken[asset]`, which is an arbitrary ERC20 registered at `addQueue`. ERC777 / ERC1363 tokens execute hooks on `transfer`. With no `nonReentrant` modifier on `retractBid`, `claimLiquidations`, or `liquidate`, a malicious collateral token can reenter.

Sample attack from `claimLiquidations`:

1. Attacker registers an ERC777-style collateral via a captured `positionsContract` (or a queue added by them under owner). Submits a bid; accrues `pendingLiquidatedCollateral`.
2. Calls `claimLiquidations(asset, [bidA, bidB])`. The function loops bidA → bidB, zeroing both `b.pendingLiquidatedCollateral` and accumulating `total`. At end, `token.send(msg.sender, total)`.
3. During the ERC777 `tokensReceived` hook, the attacker reenters `claimLiquidations(asset, [bidA])`. Inside the reentry: `_accrueBid` is called on bidA again. Since `_accrualDelta` reads `s.sumSnapshot - b.sumSnapshot`, and `_accrueBid` from step 2 set `b.sumSnapshot = s.sumSnapshot`, delta = 0. `owed = b.pendingLiquidatedCollateral = 0`. Reentry returns `total = 0`. No double-spend on this path. ✓

However, the SAME ERC777 hook could call `retractBid(asset, bidA, 0)`:
- `loc = bidIndex[asset][bidA]` — still exists.
- `b = s.bids[idx]` — still exists.
- `_accrueBid(b, s)` — delta=0 (snapshots match), no change to pending.
- `collateralToSend = b.pendingLiquidatedCollateral = 0`.
- `retracted = b.amount` (full bid).
- `b.amount -= retracted`, `_removeBid`.
- `IERC20(bidAsset).send(msg.sender, retracted)` — refunds CDT (the bid principal).
- `token.send(msg.sender, 0)` — `Tokenfactory.send` returns on `amount == 0`.

So the attacker gets their CDT refunded mid-claim-payout. Then the outer `claimLiquidations` completes. **No double-spend.** But: the bid is removed from the index DURING a payout — any subsequent reentry pattern that walks `bidIndex` would see inconsistent state.

A more meaningful path: during `retractBid`'s `token.send(msg.sender, collateralToSend)` (line 470), the attacker reenters and calls `submitBid` for the SAME asset, premium, large amount that pushes the slot above threshold. The new bid goes to waiting list. Then attacker exits the hook; the outer retractBid completes the bid removal. Then attacker waits `waitingPeriod`, activates the new bid, claims discount on the NEXT liquidation. This is not directly a double-spend but a "free reposition" — the attacker did NOT have to use a separate transaction to reposition, sidestepping any other-tx griefing window.

**Impact**: At minimum, ordering invariants are violated. At worst, in combination with another bug (Finding #1's bid-index inconsistency post-drain), a path to value extraction may exist. Even absent a working exploit today, the entire payout surface is unsafe-by-default against hook-enabled tokens.

**Recommendation**: Add OpenZeppelin `ReentrancyGuard`. Mark `submitBid`, `retractBid`, `claimLiquidations`, `liquidate` `nonReentrant`. This reaffirms SKILL Debug Find #4.

---

### 4. [Major] Same-block front-run of liquidation

**Location**: Design — `submitBid` L352, `retractBid` L424, `liquidate` L496

A liquidation seen in the mempool reveals which collateral asset is being liquidated. An attacker can:

1. Frontrun: `submitBid(asset, premium=0, bidAmount=Y, msg.sender)` — provided `s.totalBidAmount + Y < bidThreshold + minimumBid`, it enters the ACTIVE list at zero premium, snapshotting the current product/sum.
2. The victim's `liquidate()` runs, consuming bid Y at the lowest premium first. Attacker accrues most of the slot's collateral.
3. Attacker calls `retractBid(asset, bidId, 0)` — retracts the (now small) remaining principal AND extracts `pendingLiquidatedCollateral` for the collateral.

Liquity mitigates this with a `WAITING_PERIOD` on new bids, but the port's `fitsActive` check (L365) lets a bid enter ACTIVE immediately when `s.totalBidAmount + Y < bidThreshold + minimumBid`. With `MAX_BID_THRESHOLD = 10_000_000` (10M raw, see Finding #7) the active band is very narrow at 18-decimal CDT scale — most bids skip the waiting period entirely. So the mitigation does not bind.

**Impact**: MEV extraction by liquidators / searchers. Honest bidders' yield drops; liquidations are sniped.

**Recommendation**:
- Require `waitingPeriod` on ALL new active bids (not only those above threshold).
- Or require `retractBid` to wait `K seconds` after liquidation events on that asset (per-asset cool-down).
- Or accept the design but document it. Liquity-style queues are inherently MEV-prone; users typically deposit into pooled wrappers rather than bid directly.

Solodit: `SOL-Defi-Lending-6` (lender griefing via front-running).

---

### 5. [Major] `claimLiquidations` duplicate-bidId in array

**Location**: `LiqQueue.sol` L566-600

```solidity
for (uint256 i = 0; i < bidIds.length; ++i) {
    uint256 bidId = bidIds[i];
    BidLoc memory loc = bidIndex[asset][bidId];
    // ...
    _accrueBid(b, s);
    uint256 owed = b.pendingLiquidatedCollateral;
    if (owed > 0) {
        b.pendingLiquidatedCollateral = 0;
        total += owed;
    }
}
```

No de-dup check. A caller can pass the same `bidId` 1000 times. Each iteration after the first reads `owed = 0` (already zeroed). The caller pays gas for the redundant iteration. No double-credit.

**Impact**: Wasted gas — self-griefing only. But the iteration is also unbounded by the contract (only by block gas limit), so a caller could exhaust gas at scale.

**Recommendation**: Either (a) sort-and-dedupe on the way in (caller responsibility) — document, OR (b) require strictly-increasing `bidIds` and revert on duplicates (gas-cheap monotonic check):

```solidity
uint256 lastId;
for (uint256 i = 0; i < bidIds.length; ++i) {
    require(bidIds[i] > lastId, "bidIds not strictly increasing");
    lastId = bidIds[i];
    // ...
}
```

Solodit: `SOL-Basics-AL-7` (input arrays should be unique).

---

### 6. [Major] `updateQueue` lowering `maxPremium` orphans bids

**Location**: `LiqQueue.sol` L315-330

`updateQueue` allows `maxPremium_` to be set lower than the current `q.maxPremium`. The slots above the new max retain their `bids[]`, `totalBidAmount`, snapshots, etc., but:

- `liquidate()` walks `p <= q.maxPremium` only — those slots' bids no longer participate in liquidations.
- `_totalBidSupply` likewise excludes them.

Bidders in orphaned slots:
- Cannot accrue more `pendingLiquidatedCollateral` (no liquidations hit their slot).
- CAN still call `retractBid` because `bidIndex[asset][bidId]` is intact and refers to the old premium. The function reads `slots[asset][loc.premium]` which still exists. `_accrueBid` reads stale `productSnapshot`. Refund of CDT works.

**Impact**: Bidders in orphaned slots silently lose access to liquidation flow, but can still recover principal. Capacity-planning trap; potential lawsuit surface ("you took my bid, then changed the rules"). Owner griefing vector if compromised.

**Recommendation**: Disallow lowering `maxPremium`, OR force-retract all bids in orphaned slots on lower (which is gas-heavy but correct), OR emit a `MaxPremiumLowered` event and document the bidder workflow ("you must retract within X").

---

### 7. [Major] `MIN_BID_THRESHOLD` / `MAX_BID_THRESHOLD` are unscaled — likely wrong by 1e18

**Location**: `LiqQueue.sol` L52-54

```solidity
uint256 public constant MIN_BID_THRESHOLD = 1_000_000;
uint256 public constant MAX_BID_THRESHOLD = 10_000_000;
```

These are 1M and 10M raw wei. At 18-decimal CDT, 10_000_000 wei = 1e-11 CDT — utterly trivial. The `fitsActive` check:

```solidity
bool fitsActive = s.totalBidAmount + bidAmount < q.bidThreshold + config.minimumBid;
```

is effectively always false at any non-trivial scale, pushing ~all bids into the waiting list. Combined with `waitingPeriod`, this gives a workable (if clunky) liquidity model — BUT it also means that the "fits active immediately" branch is dead code for any bid larger than 10M wei (1e-11 CDT). That is contrary to the apparent design intent.

Comparing to Liquity-USDS's threshold (`SP_MIN_BID = 20_000_000e18`), the port's values are off by ~1e18 — almost certainly a port-from-abstract-integers oversight (the Quint spec works in unitless integers).

**Impact**: Active-list path is unreachable in practice. Front-run vector (Finding #4) is partially blunted (most bids go to waiting), but the design intent is violated.

**Recommendation**: Either:
- Multiply the constants by `1e18` so they live at CDT-decimal scale.
- Add a `setBidThresholdScale(uint256)` admin call that scales them per-deploy.
- Document that admin must call `addQueue` with `bidThreshold_` already scaled to CDT decimals (e.g., 5e24 for 5M CDT). Note that `addQueue`'s param range check ALSO uses the raw constants, so admin cannot pass scaled values without changing the check.

Solodit: `SOL-Token-FE-3` (decimals mismatch).

---

### 8. [Minor] `_partialDraw` scale-bump elided — invariant doesn't actually hold

**Location**: `LiqQueue.sol` L756-761

```solidity
// NOTE: Liquity-style scale-bump (1e9 truncation) is NOT modelled
// here because the spec's hard cap `MAX_BID_THRESHOLD = 10_000_000`
// and `MIN_PREMIUM = 1` make `remaining/total < 1e-9` unreachable.
```

The Liquity scale-bump prevents `productSnapshot` from underflowing to 0 after repeated partial draws (each shrinks product by `remaining/total`). The comment's claim — that `MAX_BID_THRESHOLD = 10_000_000` and `MIN_PREMIUM = 1` together make `remaining/total < 1e-9` unreachable — depends on the threshold cap actually constraining `totalBidAmount`. But `s.totalBidAmount` accumulates without bound; it's not capped by `bidThreshold`. The threshold only controls whether new bids enter the active list. `s.totalBidAmount` can grow arbitrarily high via repeated active deposits inside the band.

After many partial draws (e.g., 30 partial draws each taking 90%), the product shrinks by 0.9^30 ≈ 4.2e-2 — still safely above 0. But 60 draws: 0.9^60 ≈ 1.8e-3. The `mulDiv` from `1e18 → newProduct = 1e18 * 1.8e-3 = 1.8e15` — still fine. 200 draws: 0.9^200 ≈ 7.1e-10 → `newProduct ≈ 7.1e8` (< `DECIMAL_FRACTIONAL` precision unit) — at this point `_accrualDelta = b.amount * sumDelta / 7.1e8` has lost ~10 digits of precision per bid. The fallback `if (newProduct == 0) newProduct = 1;` (L754) saves from divide-by-zero, but precision rot is observable long before then.

**Impact**: Long-lived slots with many partial draws accumulate precision rot. Bidder payouts drift below their fair share. Liquity calls this the "scale bump" path and rebuilds product when it crosses 1e9.

**Recommendation**: Implement the scale-bump:

```solidity
if (newProduct < 1e9) {
    newProduct *= 1e9;
    s.currentScale += 1;
    epochScaleSum[_epochScaleKey(asset, premium, s.currentEpoch, s.currentScale - 1)] = s.sumSnapshot;
}
```

(but only AFTER fixing `epochScaleSum` so it's actually consumed by claims).

Solodit: `SOL-Defi-AS-4` (forked Uniswap/Liquity code without keeping the scale-bump).

---

### 9. [Minor] `submitBid` lets caller pay CDT for a different `bidOwner`

**Location**: `LiqQueue.sol` L352-410

```solidity
address ownerAddr = bidOwner == address(0) ? msg.sender : bidOwner;
// ...
IERC20(address(config.bidAsset)).pull(msg.sender, address(this), bidAmount);
```

Caller (msg.sender) pays the CDT pull; the bid is recorded under `ownerAddr`. Use cases:

- A contract aggregator deposits on behalf of users — legitimate.
- An attacker pulls CDT from a victim's approval to create a bid in the attacker's name — NOT possible because the pull uses `msg.sender`'s approval. The attacker would have to convince the victim to grant approval, then the victim could just submit themselves. Low risk.

Two real concerns:
- Aggregator UX: the aggregator's caller (`msg.sender`) loses the CDT; the named `bidOwner` controls retraction. If the aggregator's accounting drifts, users lose funds.
- Donation vector: anyone can submit a bid in someone else's name. They could submit a 1-wei bid to keep a slot's active-bid count up, or submit to specific bidIds to spoof the bid index for off-chain monitors. No direct financial loss.

**Recommendation**: Document the dual-account model. Consider requiring `bidOwner == msg.sender` unless an explicit aggregator wrapper is involved. Alternatively, emit a `BidDeposited(caller, owner, amount)` event so the depositor lineage is observable.

---

### 10. [Minor] `addQueue` callable by `positionsContract`

**Location**: `LiqQueue.sol` L264-265

```solidity
if (msg.sender != owner && msg.sender != config.positionsContract) revert NotOwnerOrPositions();
```

Anyone setting up the queue MUST be the owner OR the positions contract. The positions contract address is `setPositionsContract` (owner-set) or via timelocked `_applyConfigChange`. If a malicious / buggy positions contract is set, it can register arbitrary collateral / threshold combinations. The owner-set path is a trust assumption, but the secondary path widens the surface.

**Impact**: Owner-controlled risk; not exploitable by random users.

**Recommendation**: Tighten to `onlyOwner`. The positions contract has no production need to register queues — that's a deployment-time owner action.

---

### 11. [Minor] `_partialDraw` rebuild of `totalBidAmount` accumulates dust

**Location**: `LiqQueue.sol` L763-781

```solidity
uint256 newTotal;
for (uint256 i = 0; i < n; ++i) {
    Bid storage b = s.bids[i];
    // ...
    uint256 scaled = OZMath.mulDiv(b.amount, remaining, total);  // floor
    b.amount = scaled;
    newTotal += scaled;
}
s.totalBidAmount = newTotal;
```

Each `mulDiv` floors. Across N bids, lost dust = N × (1 wei to 1e-18 CDT). Over many partial draws, accumulated dust pushes `s.totalBidAmount < sum(b.amount)` by a slowly-growing amount. The invariant `s.totalBidAmount == Σ b.amount` is maintained exactly only because the function REBUILDS `newTotal` from the post-floor sum — so the invariant DOES hold at the slot level. But across the queue, the unfloored "true" total drifts.

The downstream impact: liquidations consume `slotTotal = s.totalBidAmount` (floored), but bidders' principal in `b.amount` is also floored — so each bid pays slightly less CDT per liquidation than its pre-floor share. Bidders win, protocol loses dust.

**Impact**: Sub-cent precision rot accumulating in protocol's burned-CDT account. Not exploitable.

**Recommendation**: Track the dust accumulator in `s.residueBid` (already declared but unused; L96). Periodically rebuild from accumulated dust. Or accept the floor bias as pro-bidder by design.

Solodit: `SOL-Basics-AL-12` (dust handling).

---

### 12. [Minor] `retractBid(amount = 0)` retracts full bid

**Location**: `LiqQueue.sol` L446

```solidity
retracted = (amount == 0 || amount > available) ? available : amount;
```

Documented in the NatSpec (L418) but inconsistent with `submitBid` where `bidAmount == 0` reverts (L356). Caller might assume `amount = 0` is a no-op. Add an explicit revert or an explicit "full retract" sentinel like `type(uint256).max`.

**Recommendation**:

```solidity
if (amount == 0) revert ZeroAmount();
retracted = amount > available ? available : amount;
```

with a separate `retractFull(asset, bidId)` helper.

---

### 13. [Informational] `liquidate(... address /* owner_ */)` parameter unused

The owner is in the function signature for ILiqQueueLiquidate interface symmetry but unused. Either drop the parameter from the interface (breaking change) or use it (e.g., record the source position-owner in `Liquidated` event for forensic traceability).

---

### 14. [Informational] `claimLiquidations` silently skips waiting bids

```solidity
if (loc.waiting) continue;
```

If a caller passes a waiting-bid id (no payout possible), the function silently skips it. The caller cannot distinguish "claimed nothing because waiting" from "claimed nothing because no accrual". Consider emitting a per-bid `Skipped` event or returning the count of skipped bids.

---

### 15. [Informational] `updateConfig` races in-flight liquidations

`updateConfig` is `onlyOwner`, not timelocked. Owner can change `positionsContract` between blocks, and `liquidate` (called by the OLD positions contract) reverts mid-flight with `NotPositionsContract`. This is an admin-trust assumption but worth documenting. The timelocked `_applyConfigChange` path for `liqqueue.positions_contract` (L244) is the safe channel; `updateConfig` is the override.

---

## Positive observations

- **Constructor invariants**: `bidAsset == address(0)` rejected. Owner / governance distinct via `_initAccessControl`. Threshold ranges validated.
- **`_removeBid` swap-and-pop**: Correct O(1) removal with index re-keying. No left-shift bug.
- **`addQueue` slot initialization**: `productSnapshot = 1e18` and `liqPremium = p * 1e16` set per slot. Correctly initializes new slots when `updateQueue` grows `maxPremium`.
- **`pendingCollateral` view**: Reads live snapshots without state mutation. No read-only-reentrancy surface (the values returned cannot be exploited cross-contract because no other contract reads this view).
- **`_accrualDelta` short-circuits** on different epoch / zero product / no-sum-advance — defensive and correct.
- **Tokenfactory.send/pull** abstraction centralizes the SafeERC20 surface; no `transfer()` raw-call slip-ups.
- **Lowest-premium-first walk**: Correct ordering per Liquity / Quint spec. Loop break on `cdtBudget == 0` short-circuits cleanly.

---

## Scan tracking (8 scans, applied)

- **A — Access control**: `submitBid` / `retractBid` / `claimLiquidations` permissionless (intended). `liquidate` gated to `positionsContract`. `addQueue` to owner-OR-positions (Finding #10). Setters owner-gated. PASS w/ Finding #10.
- **B — Reentrancy / CEI**: Three payout paths use `token.send`. No `ReentrancyGuard`. Findings #2, #3. CEI mostly followed (state updates before external calls) but cross-function reentry surface remains. FLAG.
- **C — ERC20 quirks**: `bidAsset` is protocol-owned MembraneToken (controlled). `collateralToken` is arbitrary — fee-on-transfer / ERC777 / non-bool return / blocklists all possible. SafeERC20 handles non-bool. Fee-on-transfer NOT handled: queue accounting assumes exact `sentAmount` was received, which Finding #2 already makes moot (nothing is received), but post-fix this becomes a concern. FLAG (track with Finding #2 follow-up).
- **D — Unbounded iteration**: Worst loops: `addQueue` over `maxPremium_` (≤50 — OK). `liquidate` over `q.maxPremium` (≤50). `claimLiquidations` over user-supplied `bidIds.length` (unbounded — DoS-self only). `_drainSlot` / `_partialDraw` over `s.bids.length` (per-slot, theoretically unbounded — slots can have many bids). The bid array is user-grown via `submitBid`; an attacker could spam tiny bids into one slot to make liquidation gas-prohibitive. Finding worth adding (see below).
- **E — Math/precision**: Floor-everywhere bias is pro-bidder. Scale-bump elided (Finding #8). Dust accumulation (Finding #11). Product snapshot can underflow over very long histories — fallback to 1 is unsound. FLAG.
- **F — Oracle**: No oracle reads. PASS.
- **G — Donation / share inflation**: Queue's CDT balance tracked via `s.totalBidAmount` (internal accounting, not balance-derived). Direct CDT donation doesn't credit any bid. Collateral donation doesn't credit either. PASS.
- **H — Signature replay**: No signature paths. PASS.

### Loop DoS — additional finding worth tracking

`_drainSlot` and `_partialDraw` iterate `s.bids.length`. An attacker can spam thousands of 1-wei bids into one slot, making the drain / partial-draw transactions gas-prohibitive. Combined with `MIN_BID_THRESHOLD = 1_000_000` (Finding #7) — which is 1e-12 CDT — spam is essentially free.

**Mitigation**: enforce `bidAmount >= config.minimumBid` (the minimumBid field is read but only as part of the `fitsActive` formula, never as a hard floor on bid size).

```solidity
if (bidAmount < config.minimumBid) revert ZeroAmount();  // or a dedicated error
```

I'll flag this as **#16 Major**: Active list spam DoS via 1-wei bids.

### 16. [Major] No minimum-bid floor — slot can be spammed to DoS liquidations

**Location**: `LiqQueue.sol` L352-410

`submitBid` checks `if (bidAmount == 0) revert ZeroAmount();` but accepts any positive amount. There is no `bidAmount >= config.minimumBid` check (despite `minimumBid` being a config field). An attacker can submit thousands of 1-wei bids to a single slot. `_drainSlot` / `_partialDraw` iterate `s.bids.length` — at 5K bids, the partial-draw loop alone exceeds block gas (each iteration: storage write, mulDiv, snapshot updates).

**Impact**: Liquidations of the targeted asset revert with out-of-gas. Position becomes unliquidatable until owner manually evicts bids or until block gas limit is raised.

**Recommendation**: Require `bidAmount >= config.minimumBid` on submission. Also cap `s.bids.length` per slot.

---

## Solodit checklist hits

- **SOL-AM-ReentrancyAttack-2**: Finding #3.
- **SOL-AM-DA-1**: Donation safe — internal accounting, not balance-derived. PASS.
- **SOL-AM-FrA-3**: Finding #4 — same-block front-run / sandwich.
- **SOL-Defi-Lending-6**: Finding #4.
- **SOL-Defi-Lending-7**: Finding #16 (small positions / dust bids overlooked → DoS).
- **SOL-Defi-Lending-11**: Combined with LiquidationEngine findings — liquidator discouragement.
- **SOL-Defi-AS-4**: Finding #8 — forked Liquity code missing scale-bump.
- **SOL-Defi-AS-9 / SOL-Token-FE-6**: Fee-on-transfer not handled in `liquidate`'s collateral receipt (currently moot per Finding #2).
- **SOL-Basics-AL-7**: Finding #5 — duplicate-bidId array.
- **SOL-Basics-AL-9**: Finding #16 — block gas DoS via spam.
- **SOL-Basics-AL-12**: Finding #11 — dust handling.
- **SOL-Basics-AL-13**: `claimLiquidations`'s `continue` for waiting bids is a silent-skip edge case (Finding #14).
- **SOL-Basics-Math-2**: Finding #8 — precision loss over time.
- **SOL-Basics-Math-5**: Floor rounding is consistent and pro-protocol on burn, pro-bidder on share — documented.
- **SOL-Token-FE-3**: Finding #7 — decimals mismatch on threshold constants.
