# LtvDisco.sol — Security Audit

**Auditor**: evm-defi-audit skill scan  
**Target**: `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol` (1077 lines)  
**Date**: 2026-05-10  
**Methodology**: 8-scan rapid pass (A–H) + 109-pattern Solodit checklist; cross-referenced with BAD_DEBT_WATERFALL.md §2 and AUTONOMOUS_COLLATERAL.md §§1, 4–6.

## Summary

| Severity | Count |
|---|---|
| Critical | 2 |
| Major    | 4 |
| Minor    | 3 |
| Informational | 4 |

The contract implements the depositor-funded MBRN auction. It is structurally CEI-following in the main paths and avoids `balanceOf(this)` reads, so the classic donation-attack vector is closed. However, two cross-organ wiring bugs leave the per-asset freeze permanently stuck under realistic auction outcomes, **and** new depositors entering a previously-slashed asset eat the historical haircut. Combined, these two issues constitute the highest-impact findings.

---

## Detailed findings

### LTV-C-01 — MBRN-exhaustion termination leaves Disco frozen forever (CRITICAL)

**Location**: `Auction._buy` line 479–485 (caller); `LtvDisco.clearBadDebtFreeze` line 851–870 (sink).

**Description**: Per `BAD_DEBT_WATERFALL.md` §2.3 and §6 ("On auction termination (`mbrn_used == mbrn_allocated` OR `cdt_fulfilled == cdt_bad_debt`), lift the per-asset freeze..."), the freeze MUST be lifted on EITHER termination path. The Solidity implementation only lifts on the CDT-covered path. In Auction:

```solidity
if (mbrnExhausted || cdtCovered) {
    _terminateAsset(...);
    if (cdtCovered && address(ltvDiscoSink) != address(0)) {
        ltvDiscoSink.clearBadDebtFreeze(firstActive, cdtBadDebt);
    }
}
```

When the discount curve reaches 99% and a single buyer drains MBRN at near-zero CDT cost (`mbrnExhausted = true`, `cdtCovered = false`), `_terminateAsset` marks the asset inactive in Auction and forwards the shortfall to CDP — but **never calls `clearBadDebtFreeze` on Disco**. The only path that lifts Disco's `assetAuction[asset].active = false` is `clearBadDebtFreeze`. Result: the per-asset freeze persists indefinitely, blocking every withdrawal path (`requestUnstake`, `completeUnstake`, `acquisitionUnstake`, `submitDeposit`) for that asset forever.

**Impact**: Permanent denial-of-service on all deposit/withdraw operations for any asset whose MBRN supply was exhausted by the auction. Re-arming via CDP `queueAuction` also reverts (`AuctionAlreadyActive(asset)`). Fully-slashed depositors (`depositLossIndex == 1e18`) have zero MBRN to withdraw anyway, but ANY user who deposits to the asset later (via the post-freeze entry — which is also blocked by the stuck freeze) is also locked out. Catastrophic for asset onboarding after a failed auction.

**Recommendation**: In `Auction._buy`, after `_terminateAsset`, ALSO call `clearBadDebtFreeze` on the MBRN-exhausted path:

```solidity
if (mbrnExhausted || cdtCovered) {
    uint256 cdtBadDebt = alloc.cdtBadDebt;
    uint256 cdtFulfilled = alloc.cdtFulfilled;
    _terminateAsset(...);
    if (address(ltvDiscoSink) != address(0)) {
        ltvDiscoSink.clearBadDebtFreeze(firstActive, cdtFulfilled); // pass actual cdtFulfilled
    }
}
```

Also update `LtvDisco.clearBadDebtFreeze` to accept the actual `cdtFulfilled` (currently the Auction passes `cdtBadDebt` on the covered path; on the exhausted path it must pass `cdtFulfilled` so Disco can compute the shortfall correctly).

**Pattern matched**: SOL-Defi-Lending-12 (perpetual debt — user cannot exit). Cross-organ wiring gap.

---

### LTV-C-02 — Fresh deposits to a previously-slashed asset eat the historical haircut (CRITICAL)

**Location**: `submitDeposit` line 417–471; `_effectiveBalance` line 943–950.

**Description**: `depositLossIndex[asset]` is monotonically increasing and never reset after an auction terminates. `submitDeposit` adds the user's RAW MBRN to both `assetTotalMbrn` and `assetTotalVT` 1:1 (line 464–465) and computes `vaultTokens = amount` (line 441). The per-deposit effective balance is computed as `raw × (1 − loss_index)` (line 948).

Concretely: an asset experiences a 50% auction slash → `depositLossIndex[asset] = 5e17`. Auction terminates, freeze lifted. A new depositor submits 100 MBRN: their vaultTokens = 100, `_effectiveBalance(asset, 100) = 100 × (1 − 0.5) = 50`. **The depositor loses 50 MBRN at the moment of deposit, with no associated event or revert.** The slash funds were already paid out to the prior auction buyer; the new depositor is funding nothing.

**Impact**: Direct loss of funds for any user who deposits to an asset that has been slashed in a prior auction. The asset effectively becomes uninvestable after any haircut. Off-chain consumers of `userBalanceOf` / `depositBalanceOf` (UI, accounting) will display the post-slash value, hiding the trap from honest users.

**Recommendation**: On `submitDeposit`, normalize the deposit's vaultTokens by the current loss index so the depositor's effective balance equals their deposit:

```solidity
// vt_minted such that vt_minted * (1 - loss_index) == amount
// ⇒ vt_minted = amount * 1e18 / (1e18 - loss_index)
uint256 idx = depositLossIndex[asset];
require(idx < 1e18, "asset fully slashed; cannot deposit");
uint256 vtMinted = MembraneMath.mulRatio(amount, 1e18, 1e18 - idx);
backingDeposits[key].vaultTokens = vtMinted;
assetTotalVT[asset] += vtMinted;
assetTotalMbrn[asset] += amount; // raw MBRN
```

This preserves the post-slash effective rate per VT for existing depositors while giving the new depositor a 1:1 effective balance on their fresh MBRN. (Equivalent to ERC4626's "shares per asset" pattern.)

Alternatively, on asset onboarding or governance command, reset `depositLossIndex[asset] = 0` when `assetTotalMbrn[asset] == 0` (i.e., no extant depositors). But that's brittle — the share-mint formula is the canonical fix.

**Pattern matched**: SOL-Basics-Math-5 (rounding direction on shares), classic ERC4626 first-depositor / inflated-share-rate trap reversed — here it's a deflated rate.

---

### LTV-M-01 — `addExcessYield` increments accumulator without pulling CDT (MAJOR)

**Location**: `addExcessYield` line 756–762.

**Description**: Unlike `addRevenue` (line 721–728), which `cdt.safeTransferFrom`s the caller, `addExcessYield` only increments `excessYieldOf[asset]` and `revenuePoolOf[asset]`:

```solidity
function addExcessYield(bytes32 asset, uint256 amount) external {
    if (msg.sender != revenueDistributor) revert NotRevenueDistributor();
    if (amount == 0) revert ZeroAmount();
    excessYieldOf[asset] += amount;
    revenuePoolOf[asset] += amount;
    emit ExcessYieldAdded(asset, amount);
}
```

This works in the current integration because `RevenueDistributor.sol` line 332 does `cdt.safeTransfer(address(discoExcessYield), routedToDisco)` BEFORE the call. **But the contract surface does not enforce this invariant.** If a future RevenueDistributor update reorders the calls, omits the transfer, or if the integration is replicated elsewhere, the accumulator inflates without backing — and `claimRevenueForUser` later attempts `cdt.safeTransfer(user, paid)` against a balance that does not exist (revert) OR drains CDT that was earmarked for `addRevenue`'s pool (silent cross-pool drain).

**Impact**: Accounting drift / silent cross-pool drain when integration assumptions break. Equivalent to the `recordRevenue` issue flagged in `RevenueDistributor`'s prior audit (debug-find #1 from the SKILL.md): permissionless-style accumulator without asset transfer.

**Recommendation**: Pull CDT inside `addExcessYield` for symmetry with `addRevenue`:

```solidity
cdt.safeTransferFrom(msg.sender, address(this), amount);
```

Or — if the intent is that RevenueDistributor pre-funds — add a sanity check: read `cdt.balanceOf(address(this))` before and after and assert the delta. The pre/post-balance pattern handles both standard and fee-on-transfer ERC20 (FoT doesn't apply to CDT today, but defense-in-depth).

**Pattern matched**: SOL-AM-DA-1 (donation/accumulator manipulation), SOL-Basics-AC-2 (access controls vs implicit trust invariants).

---

### LTV-M-02 — `removeAuction` (Auction-side admin) strands Disco's freeze (MAJOR)

**Location**: `Auction.removeAuction` line 273–277; affects `LtvDisco.assetAuction[asset].active`.

**Description**: `Auction.removeAuction` is callable by `owner | config.positionsContract`. It invokes `_clearMBRNSale` which wipes Auction-side allocation state but does **not** notify Disco. Disco's `assetAuction[asset].active = true` persists, freezing withdrawals for every asset that was in the sale.

**Impact**: A malicious or buggy owner / positions-contract call instantly freezes every depositor's funds. While owner trust is assumed, this admin path has no recovery — the only way to lift the freeze is `clearBadDebtFreeze` from `auctionContract`, but the Auction has no allocation state to drive that call. The freeze becomes permanent across the affected assets.

**Recommendation**: In `_clearMBRNSale`, for each asset that was active, call `ltvDiscoSink.clearBadDebtFreeze(asset, alloc.cdtFulfilled)` BEFORE deletion. Alternatively, add an admin-gated `LtvDisco.lift Freeze(asset)` callable by owner as a manual override (with appropriate emit). The latter is simpler but mixes admin and protocol auth.

**Pattern matched**: SOL-Basics-AC-2 (admin paths without state-symmetry callbacks).

---

### LTV-M-03 — `queryAverageLTV` returns saturated MAX_LTV_HARD_CAP for fresh assets, no minimum-supply floor (MAJOR)

**Location**: `queryAverageLTV` line 879–891.

**Description**: For any asset where `depositLossIndex[asset] == 0` (no auction has touched it), `assetTotalMbrn[asset] == assetTotalVT[asset]` by construction (1:1 increments in `submitDeposit`). The function then returns `MembraneMath.mulRatio(raw, 1e18, totalVt) = 1e18`, clamped to `MAX_LTV_HARD_CAP = 9e17`. **Any single 1-wei deposit pegs the asset's reported Disco-LTV to the ceiling.**

The Collateral contract consumes this via `currentMaxLTV`. The Disco oracle reports "this asset has good depositor backing" based on a 1-wei deposit. The contract has no floor or quorum.

**Impact**: An attacker (or honest first depositor) submits 1 wei of MBRN to a newly-onboarded asset. Disco reports `queryAverageLTV = MAX_LTV_HARD_CAP`. Collateral.currentMaxLTV may then permit borrows at 90% LTV against the asset, far above the safe envelope. The attacker (or anyone) borrows against the inflated LTV; the protocol carries the risk.

This is the same class as the ERC4626 first-depositor inflation attack, applied to an oracle output rather than a share-mint output. It also intersects SOL-AM-PMA-1 (price-like reading derived from balance ratios is manipulable via dust).

**Recommendation**: Add a minimum-deposit-total floor. Either:
- Return 0 when `assetTotalMbrn < ASSET_LTV_MIN_TOTAL_WEI` (forcing Collateral to fall back to `temp_ltv`), OR
- Scale the LTV by `min(1, totalMbrn / target)` so dust deposits return dust LTV, OR
- Gate the oracle output on a separate `assetCoverageThreshold` admin-set per asset.

Also worth verifying: the spec intent might be that `queryAverageLTV` returns 0 until coverage is "real". Cross-reference AUTONOMOUS_COLLATERAL.md §6.3.

**Pattern matched**: SOL-AM-PMA-1, SOL-AM-PMA-2, SOL-Defi-Oracle-13 (AMM/balance-ratio spot oracle).

---

### LTV-M-04 — `_assertVTRateNonDecreasing` exempts during auction, then re-baselines to post-slash rate (MAJOR — design)

**Location**: `_assertVTRateNonDecreasing` line 1029–1049.

**Description**: During an active auction, the rate check is skipped:

```solidity
if (assetAuction[asset].active) {
    lastVTRate[asset] = rate;
    return;
}
```

After `clearBadDebtFreeze`, `assetAuction[asset].active = false`, but `lastVTRate[asset]` is now the post-slash low watermark. Subsequent normal ops then enforce ≥ that low rate. **A new depositor entering after the freeze lifts (per LTV-C-02) brings VT and MBRN in 1:1; the rate jumps UP**, satisfying the assurance. But a withdrawal at the post-slash rate would correctly succeed because the rate doesn't fall further.

The design appears intentional, but it leaves a subtle invariant gap: the assurance never re-checks that the post-auction baseline was acceptable. If a buyer races multiple discount ticks within a single auction and the buyer's actions interleave with non-auction state mutations (none today, but future surface drift), the assurance could be defeated.

**Impact**: Defense-in-depth weakening. Today no concrete exploit because (a) the freeze blocks all non-auction state changes for the asset, (b) the auction is the only mutation source.

**Recommendation**: Document the rate-baseline reset explicitly in NatSpec on `_assertVTRateNonDecreasing`. Consider asserting `rate >= 0` (trivially true) AND `rate <= 1e18` (real bound) at the reset to catch arithmetic drift. Add a Foundry handler invariant that `lastVTRate[asset]` only ever decreases when entering an active auction.

**Pattern matched**: Membrane port style rule #4 (rate-assurance); informational on its own but worth NatSpec strengthening.

---

### LTV-Mn-01 — `_userVtFor` unbounded over user-controlled key list; gas-DoS risk on `claimRevenueForUser` (MINOR)

**Location**: `_userVtFor` line 953–959; `_removeDeposit` line 1004–1015; `_detachManager` line 987–996.

**Description**: A user can call `submitDeposit` repeatedly to grow `_userDepositKeys[user][asset]`. Each iteration of `_userVtFor` reads a storage struct (`backingDeposits[keys[i]].vaultTokens`) — ~2100 gas warm. At ~15k keys, the loop alone consumes the 30M block gas limit. `claimRevenueForUser`, `userBalanceOf`, and `_removeDeposit` then all OOG.

The DoS is **self-inflicted** — only the malicious user is affected. But a manager-managed deposit pattern lets one manager-controlled victim accumulate keys assigned by the manager. Also worth noting: `_detachManager` scans `_managedDepositKeys[manager]` — a manager managing many deposits also faces this.

**Impact**: Low — primarily self-DoS. Could affect managers who manage many user deposits. Not a fund-loss vector.

**Recommendation**: Either cap the per-(user, asset) deposit count (e.g., max 100 keys per `_userDepositKeys[user][asset]`), or maintain a running `userVtTotal[user][asset]` aggregate that's updated incrementally on submit/unstake/remove. The aggregate avoids the loop entirely.

**Pattern matched**: SOL-Basics-AL-9 (gas-bound iteration), SOL-Basics-AL-10 (DoS via user-controlled array growth).

---

### LTV-Mn-02 — Several config fields immutable (only 4 of 9 are mutable post-deploy) (MINOR)

**Location**: `_applyConfigChange` line 1056–1076.

**Description**: The handler accepts `disco.minimum_deposit`, `disco.unstaking_period`, `disco.max_management_fee`, `disco.affiliate_fee`. The struct also contains `unstakeExecutionWindow`, `ltvSwitchingPeriod`, `ltvSwitchingExecutionWindow`, `managerFeeChangePeriod`, `managerFeeChangeExecutionWindow` — these are set at construction and immutable.

**Impact**: Usability gap. Severity is "minor" because there's no security exposure from immutability (no privileged action gets disabled).

**Recommendation**: Add config-change handlers for the remaining fields if governance is expected to tune them, OR document in NatSpec that these are construction-only.

**Pattern matched**: SOL-Basics-AC-2 (admin surface completeness).

---

### LTV-Mn-03 — `compoundClaims` field stored but never consulted (MINOR / dead code)

**Location**: `BackingDeposit.compoundClaims` line 112; only assignment at line 444 (`false`).

**Description**: The field is set to `false` on deposit and never read. The Quint spec mentions a compound-claims behavior but the port doesn't implement it.

**Impact**: None functional. Slot 0-write per deposit (5k gas avoidable). Misleading to readers.

**Recommendation**: Remove from the struct or implement the behavior. Per the contract's NatSpec ("Compound-swap reply chain collapsed to synchronous calls"), removing is consistent with the port plan.

---

### LTV-Inf-01 — `lowerLTVIntent` / `executeLowerLTVMove` is event-only stub (INFORMATIONAL)

**Location**: `executeLowerLTVMove` line 645–655.

**Description**: The intent flow records intents but `executeLowerLTVMove` only deletes the intent and emits an event — no VT actually moves. Per the port plan, slot data lives off-chain; this is intentional. Worth NatSpec-noting that the on-chain effect is event-only.

**Recommendation**: Either implement the move or document explicitly that this is intent-tracking only (the spec was an off-chain handshake).

---

### LTV-Inf-02 — `cancelUnstake` callable after `expireTime` (INFORMATIONAL)

**Location**: `cancelUnstake` line 560–567.

**Description**: No expiry check. After the unstake window expires, the user can still cancel. This is benign because (a) the request is no longer executable anyway and (b) cancel just deletes state. Worth a NatSpec comment.

---

### LTV-Inf-03 — `mbrnAllocated` is fixed at queue-time, even though `mbrnUnderAssetSnapshot` is the true upper bound (INFORMATIONAL)

**Location**: `_queueAuctionInternal` line 791.

**Description**: `mbrnAllocated = reservedCdt`. By the comment "hard cap; mbrn_allocated == reservedCdt at parity". The Auction's hard-cap revert checks both `mbrnAllocated` and `mbrnUnderAssetSnapshot`. Today they're equal (since `reservedCdt = min(R, snapshot)`). If the 1:1 parity assumption changes in a future spec amendment, the two caps diverge — the dual check survives but the semantics drift. NatSpec the invariant.

---

### LTV-Inf-04 — `clearBadDebtFreeze` accepts `cdtFulfilled` as an argument, trusting Auction (INFORMATIONAL)

**Location**: `clearBadDebtFreeze` line 851–870; setter `a.cdtFulfilled = cdtFulfilled` on line 857.

**Description**: The cdt-fulfilled value is delivered by the Auction. Auction is admin-set (`setAuctionContract`); a malicious Auction could pass any value. Trust boundary is the admin. Cross-organ wiring trust pattern — same as `addExcessYield`.

---

## Positive observations

1. **No `balanceOf(this)` reads anywhere** — donation-attack vector (SOL-AM-DA-1) is structurally closed for the deposit and slash paths. Internal accounting (`assetTotalMbrn`, `depositLossIndex`) is the single source of truth.
2. **Snapshot-based slash math** — `depositLossIndex` increments by `mbrnAmount / mbrnUnderAssetSnapshot`. The denominator is the captured snapshot at queue-time, not a live read. Donation/flash-loan inflation of the denominator is impossible.
3. **Hard-cap enforcement is dual-bounded** — `sendMBRNForSale` reverts on both `newUsed > mbrnAllocated` AND `newUsed > mbrnUnderAssetSnapshot`. Defense-in-depth.
4. **Per-asset freeze is comprehensive on the entry paths** — `submitDeposit`, `requestUnstake`, `completeUnstake`, `acquisitionUnstake` all check `assetAuction[asset].active`. The lift-side bug is in cross-organ wiring (see LTV-C-01), not the freeze check itself.
5. **Auction caller gated** — `sendMBRNForSale`, `clearBadDebtFreeze` check `msg.sender == auctionContract`. CDP-only on `queueAuction` / `addBadDebt`. RevenueDistributor-only on `addRevenue` / `addExcessYield`. Acquisition-only on `acquisitionUnstake` / `depositOnBehalf`. All cross-organ entry points are tight.
6. **Time-period floors enforced at config-write** — `_validateConfig` rejects under-floor unstaking/switching periods.
7. **Two-step owner transfer** — inherited from `MembraneAccessControl`, satisfying SOL-Basics-AC-4.
8. **Manager fee decrease is instant, increase is timelocked** — correct asymmetry: decreases never harm depositors so no cooldown needed; increases must give depositors time to exit. SOL-AM-FrA-2 mitigated.
9. **Rate-assurance hook wired into 8 production paths** — non-trivial defense-in-depth.

## Cross-organ scope notes

The `ReentrancyGuard` absence flagged in the prior audit (SKILL.md debug-find #4) still applies. Disco's `sendMBRNForSale` and `clearBadDebtFreeze` both end with state-mutating callbacks (`mbrn.safeTransfer`, `ICdpAuctionShortfallHandler.handleAuctionShortfall`). MBRN is a protocol-controlled standard ERC20, and CDP is admin-set, so the practical exploit surface is bounded — but a `nonReentrant` guard would tighten the safety margin for free.
