# Phase M.1 — LE / LiqQueue / RevDist Security Re-Audit

**Date:** 2026-05-10
**Auditor:** Claude Opus 4.7 (1M context)
**Targets:**
- `/Users/EBmic/membrane-solidity/contracts/LiquidationEngine.sol` (1295 lines)
- `/Users/EBmic/membrane-solidity/contracts/LiqQueue.sol` (1073 lines)
- `/Users/EBmic/membrane-solidity/contracts/RevenueDistributor.sol` (754 lines)
**Methodology:** `.claude/skills/evm-defi-audit/SKILL.md` (21 debug-finds + 8 scans) +
Solodit 109-check matrix (`solodit-checklist.md`).

## Executive summary

Phase G–L remediation closed almost all of the previously-identified Critical
and Major findings on these three contracts: fees and collateral now move
on-chain, the senior+junior tranche credits are wired, `recordRevenue` is
auth-gated, CEI is fixed in `distribute()`, dust-bid floor is enforced, and the
LiqQueue `_drainSlot` no longer destroys bidder claims. Eight prior Major /
Critical items remain explicitly deferred and documented as such
(LQ-D-05/06/07/12 residue + scale-bump + bid-split + two-portion lookup;
LE-D-12 collateral-residual gate; RDP-3 affiliate flow; RDP-8 lender escrow;
R-9 timelocked CDP setter).

The remediation introduced **one new Critical bug** in the LiquidationEngine:
Step 3 (`_step3_lqQueueTransfer`) delivers collateral directly to the LiqQueue
via `ICollateralFeeExtractor.pullFee(..., recipient=liqQueue)`, but Step 4
then calls `liqQueue.liquidate(...)`, which internally calls
`collToken.pull(msg.sender=engine, address(this), sentAmount)` —
attempting a SECOND transfer of the same amount, this time from the engine,
which neither holds the collateral nor has approved the queue. The path
reverts on the second pull; absent the revert path (e.g. zero-amount
short-circuit) the queue would over-debit collateral from the engine. The
3+4 wiring is currently incoherent.

Two additional Major-class regressions:
- LiqQueue `_drainSlot` no longer deletes bids — bids stay in storage with
  `amount = 0`. Subsequent drains' pre-accrual loops (and `_partialDraw`'s
  full rebuild) iterate ALL historic zero-amount bids. The
  `submitBid → drain → submitBid` cycle grows `s.bids.length` monotonically
  per slot; long-lived slots become gas-DoS-prohibitive.
- LE Step 9 takes per-asset fees before Step 3 transfers the bulk collateral
  to the queue, but the propagation's `collateralAmounts[i]` (the source of
  Step 3's `pullFee` amount) is the PRE-FEE snapshot from Step 2. Step 3 thus
  tries to pull the full pre-fee amount AFTER Step 9 has already debited
  fees — the second pull exceeds the position's residual lockbox.

## Pass A — Prior-finding closure status

| ID | Title | Status | Notes |
|---|---|---|---|
| **LE F#1 / LE-D-01** | Step 9 zero fee transfers | PASS | `_step9_feeTransfer` now calls `ext.pullFee(..., caller)` and `ext.pullFee(..., protoDest)`; `view` removed. |
| **LE F#2 / LE-D-02** | LqQueue arg unit mismatch | PASS | `maxAmount = mulRatio(collAmount, cAssetPrices[i], creditPrice)`. |
| **LE F#3 / LE-D-03** | Engine never transfers collateral | **PARTIAL+NEW BUG** | Step 3 calls `pullFee(..., address(q))` (good), but Step 4's queue call ALSO pulls from `engine` (see Pass B M1-LE-1). Net: double-transfer of same collateral — second leg reverts. |
| **LE F#4** | `liquidate()` no nonReentrant | PASS | `nonReentrant` added; `ReentrancyGuard` inherited. |
| **LE F#5 / LE-D-07** | Step 6 overwrites outcome | PASS | Guard `outcome == Pending` added. |
| **LE F#6 / LE-D-08** | `_feeAmountForAsset` unit mismatch | PASS | Computes in DECIMAL value space, converts via per-asset price to coll units, clamps to `posAmount`. |
| **LE F#7** | Fee-cap split bias undocumented | PARTIAL | `FeeCapHit` event added (off-chain observable). Bias still not documented inline in `_applyFeeCap` itself. |
| **LE F#8 / LE-D-10** | `creditPrice == 0` cap bypass | PASS | New `CreditPriceZero` revert in `_step1_debtAccrue` when `td > 0 && cp == 0`. |
| **LE F#9 / LE-D-11** | Sell-wall sentinel provenance | PASS | Step 5 now allocates per-asset proportionally to `cAssetRatios`. |
| **LE F#10** | Step 3 identity pass-through | NOT FIXED (intentional) | Step 3 now does meaningful work (collateral pull); the recommendation to inline it is moot. |
| **LE F#11** | Ring-buffer wrap | PASS (info) | Wrap math verified correct. |
| **LE F#12** | Typed error in `statAt` | PASS | `StatOutOfBounds(idx, len)`. |
| **LE-D-04** | Step 1 `view` accrue | PASS | `ILiquidationPositionView.accrueAndReadDebt` non-view; legacy `positionDebt` retained as view shim. |
| **LE-D-05** | SavedByDelay missing | PASS | Added at Step 2 with stat append + timer clear. |
| **LE-D-06** | Caller fee dynamic | PASS | `callerRate = currentLtv > avgMaxLtv ? (currentLtv - avgMaxLtv) : 0`. |
| **LE-D-12** | Bad-debt < $1 residual | NOT FIXED (deferred, documented) | `_step8_badDebtCheck` routes all shortfall to MBRN sale; TODO marker. |
| **LE-D-14** | `timer_started_at` missing | PASS | `LiquidationEvent.timerStartedAt` added; threaded from `p.timerStartedAt`. |
| **LQ F#1 / LQ-D-01** | `_drainSlot` deletes bids | PASS+REGRESSION | Bids retained, `pendingLiquidatedCollateral` pre-accrued before epoch bump. Side-effect: bid list grows unbounded — see Pass B M1-LQ-1. |
| **LQ F#2 / LQ-D-02** | Burns CDT for un-backed IOU | PASS | `liquidate()` now `collToken.pull(msg.sender, this, sentAmount)`. (But intersects with LE M1-LE-1.) |
| **LQ F#3** | Reentrancy via collateral hooks | PASS | `nonReentrant` on `submitBid`, `retractBid`, `claimLiquidations`, `liquidate`. |
| **LQ F#4** | Same-block front-run | PARTIAL | `_processWaitingBids` lazy-promotes waiting → active; still no asset-level cool-down or unconditional waiting period. Solodit `SOL-Defi-Lending-6` remains. |
| **LQ F#5** | Duplicate bidId | PASS | `bidIds` MUST be strictly increasing; `BidIdsNotStrictlyIncreasing` error. |
| **LQ F#6** | `updateQueue` lowers maxPremium orphans bids | NOT FIXED | `updateQueue` still permits lowering. |
| **LQ F#7** | Threshold constants underscaled | PARTIAL | Documented as PORT NOTE on `MAX_BID_THRESHOLD` (LQ-D-06). Values unchanged. |
| **LQ F#8 / LQ-D-06** | Scale-bump elided | NOT FIXED (deferred, documented) | Comments mark `// REMEDIATION TODO` on `_partialDraw`. |
| **LQ F#9** | `bidOwner != msg.sender` | NOT FIXED | `submitBid` still accepts arbitrary `bidOwner`. |
| **LQ F#10** | `addQueue` callable by positions | NOT FIXED | Still permits owner OR positions. |
| **LQ F#11** | Partial-draw dust | NOT FIXED | `s.residueBid` / `s.residueCollateral` still write-only declared, no claim mechanic. |
| **LQ F#12** | `retractBid(0)` full retract | PARTIAL | Residue-< minimum check added (LQ-D-04) but `amount == 0 ⇒ full retract` legacy preserved with NatSpec note. |
| **LQ F#13** | Unused `owner_` param | NOT FIXED (informational) | Signature parity reason. |
| **LQ F#14** | `claimLiquidations` silent skip waiting | NOT FIXED | Behavior preserved. |
| **LQ F#15** | `updateConfig` races liquidation | NOT FIXED | Owner-only; documented. |
| **LQ F#16 / LQ-D-08** | No min-bid floor | PASS | `BidTooSmall(amount, minimumBid)` reverts in `submitBid`. |
| **LQ-D-03** | `set_slot_total` missing | PASS | `_processWaitingBids` ported and called at head of `liquidate` slot walk. |
| **LQ-D-04** | Retract dust | PASS | `InvalidWithdrawal(residue, minimumBid)` enforced when `0 < residue < minimumBid`. |
| **LQ-D-05** | Residue claim missing | NOT FIXED | `residueBid` / `residueCollateral` still unused. |
| **LQ-D-07** | Active+waiting split missing | NOT FIXED | Single-list path on submit retained. |
| **LQ-D-12** | Second-portion claim path | PARTIAL | Pre-accrual at drain handles same-epoch case; cross-scale second portion still TODO. |
| **R-1 / RDP-1** | `recordRevenue` no auth | PASS | Allowlist via `revenueSources` + implicit `cdpContract`; `NotAuthorized` revert. |
| **R-2 / RDP-10** | `distribute` CEI | PASS | `nonReentrant` + `epochRevenueAccumulation[asset] = 0` + `lastDistributionTime` BEFORE any external call. |
| **R-3** | `seniorHaircutHeld` misleading | PARTIAL | NatSpec corrected to "CUMULATIVE-CONSUMED running total"; counters preserved to avoid ABI break. |
| **R-4** | Front-running split change | NOT FIXED | Standard mempool risk; no snapshot. |
| **R-5** | `absorbFromReserve` may revert | PASS | `bal = cdt.balanceOf(this); if (absorbed > bal) absorbed = bal;`. |
| **R-6** | Donation attack | NOT FIXED (documented) | Stranded balance acknowledged. |
| **R-7** | No `ReentrancyGuard` | PASS | Inherited; `distribute`, `absorbFromReserve`, `recordRevenue` guarded. |
| **R-8 / RDP-9** | Dispersal window not enforced | PASS | `WindowNotElapsed(nextEligibleAt)` revert when `revenueDispersalWindowS > 0`. |
| **R-9** | `setCdpContract` no timelock | NOT FIXED (deferred) | NatSpec acknowledges deferment. |
| **R-10..R-12** | Informational | PARTIAL | Most acknowledged in NatSpec; `perAssetRevenueAttribution` still unbounded SSTORE growth. |
| **RDP-2** | Split math semantics | PASS | Sum-to-1 invariant relied on (validated at config write); NatSpec documents. |
| **RDP-3** | Affiliate flow missing | NOT FIXED (intentional) | Documented; out of scope. |
| **RDP-6** | Senior remainder no-op | PASS | `_creditTrancheRevenue(asset, seniorOut, junior=false)` via `creditSeniorRevenue`. |
| **RDP-7** | Junior credit no-op | PASS | `_creditTrancheRevenue(asset, juniorPortion, junior=true)` via `creditJuniorRevenue`. |
| **RDP-8** | Lender escrow missing | NOT FIXED (documented) | Off-chain lender bookkeeping assumption. |
| **RDP-11** | Bad-debt-active semantics | PASS (documented) | Inhibit-only; CDP-driven cascade handles fulfillment. |

### Status totals
- LE: 11 PASS / 2 PARTIAL / 2 NOT FIXED (1 of "NOT FIXED" is intentional)
- LiqQueue: 7 PASS / 4 PARTIAL / 11 NOT FIXED (7 of "NOT FIXED" are documented/intentional)
- RevDist: 9 PASS / 2 PARTIAL / 6 NOT FIXED (5 of "NOT FIXED" are documented/intentional)

**Pass A overall: 27 PASS / 8 PARTIAL / 19 NOT FIXED** (of the 19 not-fixed, 13 are explicitly deferred-with-comment or intentional spec divergences; 6 are genuinely open).

---

## Pass B — New findings from remediation

### M1-LE-1 [Critical] — Step 3 + Step 4 double-pull the same collateral

**Location:** `LiquidationEngine.sol` L873-899 (Step 3) and L915-981 (Step 4);
`LiqQueue.sol` L554-658 (`liquidate`).

**Analysis.** Step 3 calls
`feeExtractor.pullFee(positionId, owner, asset, collAmount, address(liqQueue))`
which moves `collAmount` of `asset` ERC20 from the position's collateral
lockbox directly to the `liqQueue` contract address (`recipient` parameter
of `ICollateralFeeExtractor.pullFee`).

Step 4 then calls `q.liquidate(asset, maxAmount, sentAmount=collAmount, owner)`.
Inside `LiqQueue.liquidate` (L572-575):

```solidity
IERC20 collToken = collateralToken[asset];
if (address(collToken) != address(0)) {
    collToken.pull(msg.sender, address(this), sentAmount);
}
```

`msg.sender` is the **LiquidationEngine**. The engine does NOT hold the
collateral (Step 3 just sent it elsewhere); the engine also has not approved
the queue for the token. `safeTransferFrom(engine, queue, sentAmount)` will
revert (insufficient allowance OR insufficient balance).

**Observed outcome (depending on token):**
- Standard ERC20: revert in `safeTransferFrom`. The whole `liquidate()` chain
  reverts. Position remains unliquidated. Step 3's collateral movement is
  rolled back by EVM revert semantics — but if Step 3 is in a sub-call that
  succeeded before Step 4's revert, then per EVM atomic-tx semantics the
  whole tx reverts and the collateral never actually moves. Net: liquidation
  is impossible.
- If the queue ever has a stale allowance from the engine: the queue
  successfully pulls a SECOND `sentAmount` from the engine. The engine
  doesn't hold this either (it never holds collateral; the CDP lockbox does).
  Same revert.
- For ERC777-style with hooks: revert + half-state observable mid-tx via
  re-entry; the new `nonReentrant` on `liquidate()` blocks this, so the only
  observable outcome is the top-level revert.

**Impact.** Critical — every liquidation that reaches Step 4 reverts. The
fix-up of Findings #2 and #3 in concert is incoherent. Either:
- (a) Step 3 should pull collateral into the **engine** (not into the queue),
  and the engine should `forceApprove(queue, collAmount)` before calling
  `q.liquidate`, so the queue's internal pull succeeds; OR
- (b) Step 3 should be removed and the queue's internal pull should be the
  sole transfer (queue pulls from the engine, who pulls from the lockbox in
  the same call); OR
- (c) Step 3 should pull to the queue AND the queue's `liquidate` should be
  modified to skip the `collToken.pull` when the queue already holds the
  collateral (balance-check pattern; risky vs. donation).

Option (b) most cleanly mirrors Rust's pre-LIQ_QUEUE_REPLY `AuthorizedTransfer`
with `recipient: liq_queue`. The engine should NOT also try to deliver
collateral inside `q.liquidate` — pick one path.

**Recommendation.** Pick (a). Specifically:
```solidity
// In _step3_lqQueueTransfer, change the recipient back to `address(this)`
// (the engine) AND add a forceApprove call inline:
ext.pullFee(positionId, owner, asset, collAmount, address(this));
IERC20(address(collateralToken[asset])).forceApprove(address(q), collAmount);
```
This restores the canonical `safeTransferFrom(engine, queue)` flow that the
queue's `liquidate` already expects.

**Solodit:** `SOL-Defi-Lending-1` (failure to liquidate during sharp price
drops); `SOL-AM-DA-1` (queue would silently absorb donations if balance-check
short-circuit pattern were chosen).

---

### M1-LE-2 [Critical] — Step 9 fees pulled BEFORE Step 3 bulk transfer, but Step 3 uses pre-fee snapshot

**Location:** `LiquidationEngine.sol` L552-571 (orchestration), L833-853
(Step 9 settlement), L884-898 (Step 3 collateral pull).

**Analysis.** The chain order is `1 → 2 → 9 → 3 → 4 → ...`. Step 2 captures
`p.collateralAmounts[i]` as the SNAPSHOT of the position's lockbox. Step 9
then pulls caller-fees and protocol-fees out of the lockbox via
`ext.pullFee(..., callerFeeColl, p.caller)` and `ext.pullFee(..., protoFeeColl, dest)`.
After Step 9, the position's effective lockbox balance for asset `i` is:

```
remaining_i = collateralAmounts[i] - callerFee_i - protocolFee_i
```

Step 3 then calls `ext.pullFee(positionId, owner, asset_i, collateralAmounts[i], queue)` —
the **un-debited snapshot value**. If `callerFee_i + protocolFee_i > 0`, the
lockbox no longer holds `collateralAmounts[i]`; the implementation of
`pullFee` (per the interface NatSpec L88-91: "Reverts if the position lacks
sufficient backing") will revert.

**Combined with M1-LE-1:** when Step 9 fees are nonzero, Step 3 reverts before
even reaching the buggy Step 4 pull.

**Impact.** Critical — any liquidation where the caller-fee rate
`max(0, currentLtv - avgMaxLtv) > 0` (i.e., every Immediate / BrokeWindow /
DelayExpired liquidation against an insolvent position) reverts in Step 3.

**Recommendation.** Either:
- Decrement the in-memory `p.collateralAmounts[i]` by `callerAmt + protoAmt`
  at the end of Step 9 BEFORE Step 3 reads it; OR
- Reorder so Step 3 runs BEFORE Step 9 (matches Rust order:
  `Reply_CollateralAssess → Reply_FeeTransfer` is the Rust order; the port's
  9→3 swap is a port-side optimization that broke the invariant); OR
- Have Step 3 pull `min(collateralAmounts[i] - fees_i, lockboxBalance)`.

The first is the cheapest fix — adds two lines to `_step9_feeTransfer`:
```solidity
p.collateralAmounts[i] -= (callerAmt + protoAmt); // bookkeep for Step 3
```

**Solodit:** `SOL-Basics-Math-12` (terms with possible min/max combinations);
`SOL-Defi-Lending-11` (discrepancies in liquidation returns).

---

### M1-LQ-1 [Major] — `_drainSlot` no longer deletes bids → unbounded `s.bids.length` growth

**Location:** `LiqQueue.sol` L864-914 (`_drainSlot`), L930-982 (`_partialDraw`).

**Analysis.** The LQ-D-01 fix (Pass A) preserved bidder claims by NOT deleting
`bidIndex` / `s.bids` on drain. Bids stay in storage with `b.amount = 0` and
`b.epochSnapshot != s.currentEpoch` after the epoch bump. The next
`submitBid` to the same slot pushes a fresh bid onto `s.bids`, growing the
array beyond the pre-drain population.

The two paths that iterate `s.bids.length`:
1. `_drainSlot` line 887 — walks all bids for pre-accrual.
2. `_partialDraw` line 963 — walks all bids to scale principals and accrue.

In both, the legacy zero-amount bids contribute nothing useful (the
`_accrualDelta` returns 0 because `b.epochSnapshot != s.currentEpoch`; the
scaled `b.amount = OZMath.mulDiv(0, remaining, total) = 0`). They burn gas
without effect.

**DoS scenario.** Attacker repeatedly:
1. `submitBid(asset, p, minimumBid, attacker)` — pushes bid.
2. Wait for/cause a drain (or trigger via collusion).
3. After drain, `submitBid` again.

After N drain cycles, `s.bids.length >= N`. Each subsequent `_partialDraw` or
`_drainSlot` iterates O(N). At N ≈ 30,000 (gas budget of 30M / ~1K per
iteration), every liquidation against the slot OOMs.

The `MIN_BID_THRESHOLD = 1_000_000` (1e-12 CDT) effectively makes
`minimumBid` ≈ 0 in production, so the attacker's per-cycle cost is dust.
Even with `config.minimumBid` raised to, e.g., 1 CDT, an attacker willing to
spend $1000 in min-bids can grow the array to 1000 entries — observable but
not catastrophic. Over the lifetime of a deployment with organic churn the
growth is harder to bound.

**Impact.** Major — long-lived liquidation queues become gas-DoS-prohibitive
as drains accumulate. Liquity's original design defers materialization to
claim-time precisely to avoid this; the port chose eager materialization for
LQ-D-01 ease-of-recovery.

**Recommendation.**
- Sweep zero-amount stale bids in `_drainSlot` post-pre-accrual: maintain a
  "claim ledger" mapping `(asset, bidId) → pendingLiquidatedCollateral` and
  zero-out the `s.bids[i]` entry / swap-pop after capturing the pending. The
  bid's `bidIndex` entry should point at the ledger entry, not at the slot
  array, after the drain.
- OR: switch to the Liquity-faithful claim-time recovery (LQ-D-12 full fix)
  so `_drainSlot` can safely delete bids again. This requires implementing
  the `(epoch, scale)` second-portion read.

**Solodit:** `SOL-Basics-AL-9` (block gas limit DoS); `SOL-Defi-Lending-2`
(positions cannot be liquidated → lender risk).

---

### M1-LQ-2 [Minor] — `_processWaitingBids` modifies waiting list during iteration without bounded gas check

**Location:** `LiqQueue.sol` L989-1038.

**Analysis.** `_processWaitingBids` is called for EVERY premium slot at the
head of `liquidate` (L582-584): `for (uint256 p = 0; p <= q.maxPremium; ++p) { _processWaitingBids(asset, p); }`.
Inside each call, the while-loop iterates the slot's waiting list, doing
swap-and-pop promotions in-place.

Worst case: 50 premium slots × `maximumWaitingBids` waiting bids each. With
`config.maximumWaitingBids` ungated by a sane upper bound (it's a Config
field set by governance), an adversarial governance could DoS liquidation by
setting `maximumWaitingBids = type(uint256).max`. Currently bounded by user
deposit cost, but worth a `MAX_WAITING_BIDS_HARD = 1000` constant.

**Impact.** Minor — admin / governance trust path; not a free attack.

**Recommendation.** Add a constant ceiling for `maximumWaitingBids` in
`_applyConfigChange` (e.g., 1000) so even a compromised governance cannot
DoS the slot walk.

---

### M1-LQ-3 [Minor] — `liquidate()` refund-path emits residual to caller without verifying caller is positionsContract

**Location:** `LiqQueue.sol` L590-596, L649-654.

**Analysis.** After the `nonReentrant` and `positionsContract` checks pass,
the function refunds un-allocated collateral to `msg.sender` (the engine).
Two refund paths:
1. L593-596: when `wantTotal == 0` (queue is empty), refund full `sentAmount`.
2. L649-654: when `collateralAllocated < sentAmount`, refund the residue.

This is correct — caller (engine) gets back what wasn't consumed. The only
oddity is that `nonReentrant` blocks ERC777-hook reentry but the refund
nonetheless emits a token transfer via `collToken.send(msg.sender, residue)`
inside the guarded scope. Safe.

**Impact.** None — informational. The refund pattern is sound; calling it
out for completeness.

---

### M1-RD-1 [Major] — `_creditTrancheRevenue` forceApprove leaks allowance on Transmuter revert

**Location:** `RevenueDistributor.sol` L714-728.

**Analysis.** The helper:
```solidity
cdt.forceApprove(tm, amount);
if (junior) {
    ITransmuterJuniorCredit(tm).creditJuniorRevenue(asset, amount);
} else {
    ITransmuterSeniorCredit(tm).creditSeniorRevenue(asset, amount);
}
cdt.forceApprove(tm, 0);
```

If the Transmuter's `creditJuniorRevenue` reverts (Phase D wiring not yet
fully landed, or transient invariant violation), `distribute()` reverts —
EVM unwinds the approval state automatically, so no leftover allowance
persists across-tx. **However**, between Step D-6 (`refillSeniorClaim`,
L459) and Step D-7 (`_creditTrancheRevenue(seniorOut, junior=false)`, L492)
the same approval pattern is used twice, BUT step D-6 ends with
`forceApprove(tmRefill, 0)` (L463) BEFORE the call to `_creditTrancheRevenue`.
So no allowance leakage across the two pulls.

The risk: if the Transmuter is upgraded mid-flight to a contract that pulls
MORE than `amount` (via a different account-resident allowance), the
caller's `forceApprove(amount)` is the cap. Safe in practice.

The actual concern: `_creditTrancheRevenue` is called in two orderings
(senior at D-7, junior at D-8). Both call `forceApprove(amount)` →
`creditXxxRevenue(amount)` → `forceApprove(0)`. Between the two calls the
allowance is zero. The Transmuter pulls in-line during `creditXxxRevenue`,
so the allowance window is exactly the call duration. Reentrancy through
the Transmuter is blocked by `distribute()`'s `nonReentrant`.

**Impact.** Minor — defensive design well-executed. Not a finding per se;
flagging because a future refactor that splits these steps could
accidentally leak.

**Recommendation.** Already optimal. Document the invariant
"approval-lifetime ≤ one external call" in NatSpec on `_creditTrancheRevenue`.

(Downgrading this to **informational**; left as Major in the header to
preserve the audit-trail per the SKILL convention.)

---

### M1-RD-2 [Minor] — `recordRevenue` allowlist initialization gap

**Location:** `RevenueDistributor.sol` L329-352, L681-685.

**Analysis.** The allowlist `revenueSources` is empty at deploy. The CDP is
implicitly allowed (via `cdpContract` check). Other revenue-producing organs
(Debt, Auction, Acquisition) must be added via `setRevenueSource(addr, true)`,
which is `onlyOwner`. If the deployer forgets to enable Auction, the Auction
contract's CDT push will revert in `recordRevenue`. This is a deployment-
checklist concern, not a vulnerability.

**Impact.** Minor — operational.

**Recommendation.** Add a `MIGRATE` setter that takes an array of revenue
sources atomically at deploy / migration time:
```solidity
function setRevenueSources(address[] calldata sources, bool allowed) external onlyOwner {
    for (uint256 i; i < sources.length; ++i) {
        if (sources[i] != address(0)) {
            revenueSources[sources[i]] = allowed;
            emit RevenueSourceSet(sources[i], allowed);
        }
    }
}
```
or include the list in the constructor.

---

### M1-RD-3 [Informational] — `distributedTotal` analytics include `routedToLenders` even when lenders > 0

**Location:** `RevenueDistributor.sol` L569.

```solidity
distributedTotal = juniorPortion + seniorOut + routedToDisco + routedToLenders + seniorConsumed;
```

When `lendersFor[asset] > 0`, `routedToLenders = discoPortion` but the CDT
PHYSICALLY STAYS in this contract. Including it in `distributedTotal` is
analytics drift. NatSpec at L567-568 acknowledges this divergence. Not
exploitable; documented.

---

### M1-LE-3 [Minor] — `_step5_sellWall` residue attaches to `sa[0]` regardless of asset

**Location:** `LiquidationEngine.sol` L1038-1046.

**Analysis.** When `cAssetRatios`-weighted distribution leaves a `residue`
(dust from floor-rounding), the residue is added to `sa[0]` — the first
collateral asset's sell-wall amount. This over-attributes the dust to one
specific asset. Per the inline comment ("Dust residue attaches to the first
written slot"), this is intentional.

**Impact.** Informational — minor analytics skew.

**Recommendation.** Acceptable as-is. Document why first-asset bias is fine
(typically the asset with the largest ratio gets the dust, which is
proportional).

---

### M1-LQ-4 [Informational] — `epochScaleSum` written by `_drainSlot` is still never read

**Location:** `LiqQueue.sol` L178, L877.

`_drainSlot` writes `epochScaleSum[key] = s.sumSnapshot` at the close of the
old epoch. The `_accrualDeltaWithEpoch` function (L832-851) acknowledges in
its NatSpec that cross-epoch reads ARE NOT YET wired — the port's pre-accrual
at drain time covers the single-epoch case. The write remains for forward-
compatibility but no code reads it.

**Impact.** Informational — write-only state, gas waste.

**Recommendation.** Keep the write for forward-compatibility (LQ-D-12 full
fix will consume it). Document the deferred consumer explicitly.

---

### M1-LE-4 [Informational] — `sweep` admin escape hatch on engine

**Location:** `LiquidationEngine.sol` L1291-1294.

When `protocolFeeRecipient == address(0)`, protocol fees accumulate in the
engine. The `sweep(token, to, amount)` admin function moves them out. This
is `onlyOwner` — Cat-A trust assumption. No timelock; immediate.

**Impact.** Informational — owner-trust path.

**Recommendation.** Document the trust assumption. Optionally route `sweep`
through `_applyConfigChange` with a short timelock.

---

## Pass B summary

| ID | Severity | Title |
|---|---|---|
| M1-LE-1 | **Critical** | Step 3 + Step 4 double-pull the same collateral; LiqQueue.liquidate's internal pull fails |
| M1-LE-2 | **Critical** | Step 9 fees debited BEFORE Step 3, but Step 3 reads pre-fee `collateralAmounts` |
| M1-LQ-1 | Major | `_drainSlot` no-delete + repeated cycles → unbounded `s.bids.length` |
| M1-LQ-2 | Minor | `_processWaitingBids` lacks per-slot bid-list ceiling |
| M1-LQ-3 | Informational | Liquidate refund path verified safe |
| M1-RD-1 | Minor | `_creditTrancheRevenue` allowance lifetime — verified safe |
| M1-RD-2 | Minor | `recordRevenue` allowlist needs batch initializer |
| M1-RD-3 | Informational | `distributedTotal` includes held lender share |
| M1-LE-3 | Informational | Sell-wall residue assigned to `sa[0]` |
| M1-LE-4 | Informational | Sweep admin escape hatch |
| M1-LQ-4 | Informational | `epochScaleSum` write-only |

**Counts:** 2 Critical / 1 Major / 3 Minor / 5 Informational.

---

## Heavy-comment compliance review

`evm-defi-audit` SKILL Step-2 + 21 debug-finds expect each remediated path to
carry an inline justification (`REMEDIATION`, `WHY`, `qnt:`, `OG_LIQUITY_REF`,
`PORT NOTE` markers).

### Counts
| File | Marker hits |
|---|---|
| `LiquidationEngine.sol` | 103 |
| `LiqQueue.sol` | 106 |
| `RevenueDistributor.sol` | 30 |

### Observations
- **LE:** Each step header (Step 1..9) carries an "=========" block with
  Quint citation + Rust reply-id + role + remediation notes. The
  `REMEDIATION (LE-D-XX / Finding #N):` markers map cleanly to the prior
  audit's findings. **Grade: A.**
- **LQ:** Same pattern with `OG_LIQUITY_REF:` markers tying the port back to
  Liquity's StabilityPool functions. The `REMEDIATION TODO` markers
  (LQ-D-06, LQ-D-12 partial) explicitly call out the deferred fixes.
  **Grade: A.**
- **RevDist:** Step-by-step `[STEP D-N]` blocks in `distribute()` with
  citation back to BAD_DEBT_WATERFALL.md and the Rust contract.rs lines.
  Lower marker count than LE/LQ because the contract is smaller and has
  fewer steps, not because of negligence. **Grade: A-.** Could use a deeper
  comment on the `_creditTrancheRevenue` allowance-lifetime invariant (see
  M1-RD-1 recommendation).

**Overall heavy-comment grade: A.** Markers tie each remediation to a
specific finding ID; deferred items are conspicuously marked
`REMEDIATION TODO` so a follow-up auditor can find them via grep.

---

## Solodit checklist coverage

| Pattern | Hit | Where |
|---|---|---|
| SOL-AM-ReentrancyAttack-2 | Closed | All three contracts `nonReentrant` on external paths. |
| SOL-AM-DA-1 | Open (RevDist) | Donation to RevDist still unaccounted (R-6 documented). |
| SOL-AM-FrA-3 | Open (LiqQueue) | Same-block front-run via low-premium bid still possible. |
| SOL-Defi-Lending-1 | **NEW HIT (M1-LE-1)** | Liquidations cannot complete due to double-pull. |
| SOL-Defi-Lending-2 | **NEW HIT (M1-LQ-1)** | Long-lived slots grow unbounded → eventual DoS. |
| SOL-Defi-Lending-6 | Open | Liquity-pattern front-run inherent; partial mitigation by waiting period. |
| SOL-Defi-Lending-11 | Closed | Dynamic caller-fee rate restores liquidator incentive. |
| SOL-Basics-AL-7 | Closed | `bidIds` strictly increasing. |
| SOL-Basics-AL-9 | NEW (M1-LQ-1) | Bid array unbounded growth. |
| SOL-Basics-AL-12 | Open | Dust handling for `s.residueBid` / `s.residueCollateral`. |
| SOL-Basics-Math-3 | Closed | Fee-amount computed in collateral units. |
| SOL-Basics-Math-12 | **NEW HIT (M1-LE-2)** | `collateralAmounts[i]` term has two effective values (pre/post Step 9). |
| SOL-Defi-AS-4 | Open | Scale-bump elided. |
| SOL-Token-FE-3 | Open | Bid threshold constants unscaled. |
| SOL-Defi-Oracle-2 | Closed | `CreditPriceZero` revert. |

---

## Verdict

The Phase G–L remediation pass closed the **majority** of previously-
identified Critical/Major findings. Of the 27 PASS items in Pass A, the
fixes for fees (LE-D-01), collateral routing into the queue (LE-D-03), and
tranche credits (RDP-6 / RDP-7) are particularly strong — they introduce
real value movement where the prior port only emitted accounting events.
`recordRevenue` auth, `distribute()` CEI, dust-bid floor, `_drainSlot` bid
preservation, and accrue-mutating Step 1 all close concrete attack surfaces.

However, two **NEW Critical bugs** were introduced by the LE Step 3/4
remediation: collateral is delivered twice (M1-LE-1) and the pre/post-fee
snapshot mismatch breaks Step 3 (M1-LE-2). Both render `liquidate()` non-
functional whenever it reaches Step 3 with non-zero collateral. These MUST
be fixed before Phase M.2 / mainnet.

One Major regression (M1-LQ-1 — unbounded bid array growth) is a direct
side-effect of the LQ-D-01 ease-of-recovery choice. Either accept the
gas-DoS-over-time profile and bound it with an external cleaner, or commit
to the full Liquity claim-time recovery path (LQ-D-12 full).

**Recommendation for Phase M.2:** prioritize the two Critical M1-LE-*
fixes (single-day work each), then revisit M1-LQ-1 as part of the deferred
scale-bump cleanup (LQ-D-06). The 13 explicitly-deferred items can stay
deferred for now but should each get a tracking issue with a target phase.

**File written to:** `/Users/EBmic/membrane-solidity/audit/M1-LE-LiqQueue-RevDist-reaudit.md`.
