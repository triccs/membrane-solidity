# CDP audit findings

Scope: `/Users/EBmic/membrane-solidity/contracts/Cdp.sol` and `/Users/EBmic/membrane-solidity/contracts/lib/CdpInternal.sol` (Phase D.3).

Methodology: 8-step EVM-DeFi pipeline from `.claude/skills/evm-defi-audit/SKILL.md`, applying the 109-item Solodit checklist as a pattern bank.

## Summary

| Severity | Count |
|---|---|
| Critical | 7 |
| Major | 8 |
| Minor | 6 |
| Informational | 5 |

Total: 26 findings.

The single biggest theme: **`Cdp.sol` performs zero ERC20 / Tokenfactory transfers anywhere in its body.** `repay`, `deposit`, `withdraw`, `closePosition` mutate accounting as if assets moved, but no CDT or collateral ever changes hands inside this contract. Combined with the fact that `priceDenoms[] / prices[]` arrays are caller-supplied (no oracle read) and that `accrue(elapsed)` accepts a caller-controlled `elapsed`, an unprivileged actor can move every position's debt state without owning a single CDT or moving the real oracle.

---

## Detailed findings

### C-1 — `repay()` decrements debt without pulling or burning CDT  (Critical)

**Location**: `Cdp.sol:537-574`

**Description**: `repay(positionId, positionOwner, amount, borrowAsset)` is permissionless (matching the Quint `Repay(sender, owner, …)` shape) and does the following:

1. Validates `amount ≤ totalPositionDebt`.
2. Subtracts `amount` from `pending_interest` then drains `rate_segments` LIFO.
3. Decrements `creditMinted`, `totalBorrowedAgainstAsset`, and `supplyCaps[…].debt_total`.
4. Emits `Repaid`.

There is **no** `Tokenfactory.burn`, `safeTransferFrom`, or `Debt.burnRepay` call. `grep -n "Tokenfactory\|safeTransfer\|burn" Cdp.sol` returns no matches.

**Impact**: Any address can call `repay(victimPositionId, victim, victim.totalDebt, anyAsset)` and the position's debt is wiped from CDP's books for free. Subsequent withdraw / closePosition releases collateral that was no longer collateralizing anything → the protocol mints CDT against ghost debt. Direct theft of all collateral in CDP-tracked positions.

**Vulnerable code**:
```solidity
function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset) external {
    if (amount == 0) revert ZeroAmount();
    StoredPosition storage p = _positions[positionId];
    if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);
    uint256 currentDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
    if (amount > currentDebt) revert AmountAboveDebt(amount, currentDebt);
    // … LIFO drain of rate_segments + pending_interest …
    creditMinted = CdpInternal.satSub(creditMinted, amount);
    // no Debt.burn / safeTransferFrom / Tokenfactory.burn anywhere
    emit Repaid(positionOwner, positionId, amount);
}
```

**Recommendation**: Pull CDT from `msg.sender`: `Tokenfactory.burn(cdtToken, msg.sender, amount)` (or equivalent `Debt.burnRepay(msg.sender, amount)`) **before** the state mutations. Apply CEI: state-mutate after the burn succeeds.

**Solodit pattern**: SOL-Defi-Lending-12 (mechanism allows position discharge with no asset payment); SOL-AM-FrA-3 (griefing by free state-write).

---

### C-2 — `deposit()` credits collateral without pulling tokens  (Critical)

**Location**: `Cdp.sol:353-419`

**Description**: For each `Fund f`, the function appends `f.amount` into `p.collateral_assets[idx].asset_amount`, increments `collateralRateAssurance[f.denom]` and `supplyCaps[…].current`, and emits `Deposit`. There is no `safeTransferFrom`, no Tokenfactory pull. The collateral exists only in CDP's bookkeeping; nothing was deposited.

**Impact**: An attacker calls `deposit(0, attacker, [(WBTC, 1e30)])`. CDP now believes the attacker has 1e30 WBTC worth of collateral. Combined with the caller-supplied prices in `increaseDebt` (see C-3), the attacker mints unbounded CDT against literally nothing.

**Recommendation**: `safeTransferFrom(msg.sender, address(this), f.amount)` for each fund, and reject denoms whose ERC20 address is unknown to the protocol. If the spec calls for Tokenfactory-style native denoms, route through the appropriate `Tokenfactory.send(...)` and validate the inbound balance delta (pre/post for fee-on-transfer safety).

**Solodit pattern**: SOL-AM-DA-1 (donation/no-deposit accounting drift), SOL-Defi-AS-9 (must reconcile actual receipt vs declared amount).

---

### C-3 — Insolvency checks consume caller-supplied prices  (Critical)

**Location**: `Cdp.sol:430-474` (`withdraw`), `485-529` (`increaseDebt`), `585-621` (`liquidate`)

**Description**: All three functions accept `bytes32[] calldata priceDenoms, uint256[] calldata prices` and forward them to `CdpInternal.insolvent` / `collateralValue`. `CdpInternal._priceOf` simply linear-scans this caller-supplied array. There is no oracle read in `Cdp.sol` (no `Oracle`, `TwalOracle`, or even `Collateral.queryPrice` reference).

**Impact**:

- `increaseDebt(positionId, asset, hugeAmount, [(asset, type(uint256).max)], …)` → attacker quotes price = 2^256, solvency check passes, attacker mints unbounded CDT.
- `withdraw(positionId, allFunds, [(asset, type(uint256).max)], …)` → attacker quotes a giant price, post-withdraw solvency check trivially holds, all collateral exits.
- `liquidate(positionId, owner, [(asset, 0)], [(asset, 0)])` → attacker quotes price = 0 for the victim's collateral, `collateralValue == 0` and `debt > 0` → `insolvent == true`. Liquidation fires on any solvent position the attacker pleases. The cascade is invoked, fees are diverted to the attacker via `repayPropagation.caller`.

The `liquidate` path is the most dangerous because the engine runs the 9-step chain on the attacker's say-so.

**Vulnerable code** (sample from `increaseDebt`):
```solidity
function increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount,
                     bytes32[] calldata priceDenoms, uint256[] calldata prices) external notFrozen {
    …
    if (CdpInternal.insolvent(_loadMemPosition(p), priceDenoms, prices)) {
        revert InsolventAfterAction();
    }
```

**Recommendation**: Drop the `priceDenoms / prices` parameters entirely. Read each asset's price inside `CdpInternal.insolvent` via a trusted `IOracle` reference set in the constructor; require staleness, decimals, and sequencer-uptime checks; reject negative or zero answers.

**Solodit pattern**: SOL-Defi-Oracle-2 (zero answer = invalid), SOL-Defi-Oracle-13 / 14 (manipulable spot), SOL-AM-PMA-1 (price input controlled).

---

### C-4 — `accrue(elapsed)` is permissionless and `elapsed` is caller-controlled  (Critical)

**Location**: `Cdp.sol:673-678`, `Debt.sol:135-141`

**Description**:
```solidity
function accrue(uint256 elapsed) external {
    if (address(debtContract) != address(0) && elapsed > 0) {
        debtContract.accrueInterest(elapsed);
    }
    _assertCollateralRateAlignment();
}
```
`Debt.accrueInterest` computes `delta = principal · rate · elapsed / (1e18 · SECONDS_PER_YEAR)`, adds to `pending_revenue`, and sets `last_accrued = block.timestamp`. The function does **not** rebound `elapsed` against `block.timestamp - last_accrued`.

**Impact**:
- Inflation: any address can call `accrue(type(uint256).max)` once → `pending_revenue` overflows or saturates near 2^256, then `takeRevenue` mints absurd CDT to RevDist.
- Front-running / griefing: `last_accrued` jumps to `block.timestamp` after each call, so the next legitimate `accrue` that uses the "real" elapsed (computed by an honest caller) silently double-counts (the canonical reading of `last_accrued` is the baseline for the next delta — but here it's set unconditionally after each call, with no min-check on `elapsed`).
- DoS / value-drift: setting `last_accrued` to `block.timestamp` after a `accrue(1)` call deprives all subsequent calls of the real elapsed window since the prior real accrual.

**Recommendation**:
- Compute `elapsed = block.timestamp - basket.last_accrued` inside `Debt.accrueInterest`; remove the parameter.
- Gate `accrue` to `onlyCdp` or compute `elapsed` server-side. If keeping it permissionless (for keeper economics), cap `elapsed` at `block.timestamp - last_accrued` and reject `elapsed > windowSinceLastAccrual`.

**Solodit pattern**: SOL-Defi-Lending-8 (interest misaccounted), SOL-Basics-AC-2 (missing access on state-mutator), SOL-Defi-Oracle-10 (front-run of state advance).

---

### C-5 — `closePosition()` zeros debt without burning CDT and without solvency / asset-cap updates  (Critical)

**Location**: `Cdp.sol:631-666`

**Description**: Identical accounting structure to `repay` but applied through a percentage: drains `pending_interest` and rate-segments by `closeAmount`, decrements `creditMinted`, emits `PositionClosed`. There is:

- No token movement (same defect as C-1).
- No update to `totalBorrowedAgainstAsset[borrowAsset]` or `supplyCaps[…].debt_total` even though those mappings track the same debt the function is closing. CDP's per-asset borrow ledger therefore drifts every time `closePosition` runs, breaking the onboarding-window borrow cap (see also M-7).
- No release of collateral, no insolvency post-check (the caller can leave the position over-collateralized but never extracts the surplus through this path — fine — but the user-facing implication is the function is non-functional in production).

**Impact**: Any user can zero their own debt without paying anything (same severity as C-1 but for the owner-only entrypoint). Also corrupts borrow-asset bookkeeping permanently.

**Recommendation**: Mirror the recommendation in C-1. Also decrement `totalBorrowedAgainstAsset` / `supplyCaps[].debt_total`. If the function is meant to also release a pro-rata portion of collateral, add that path and gate on the post-close solvency check.

**Solodit pattern**: SOL-Defi-Lending-12 (self-discharge loophole), SOL-Basics-Math-1 (logic-incompleteness).

---

### C-6 — `liquidate()` does not zero / update the position's debt or per-asset bookkeeping  (Critical)

**Location**: `Cdp.sol:585-621`

**Description**: `liquidate` checks `insolvent(...)` (with attacker-supplied prices — see C-3), sets the propagation, optionally delegates to `liquidationEngine.liquidate(positionId, positionOwner)`, increments the stats counter, clears the propagation, and runs the rate-assurance.

Notably absent:
- No reduction of `creditMinted`, `totalBorrowedAgainstAsset`, or `supplyCaps[…].debt_total` based on the liquidation outcome.
- No write to `p.rate_segments`, `p.pending_interest`, or `p.collateral_assets`.
- `repayPropagation.totalRepaid` is set to 0 at line 601 and never updated.

The engine is expected to make those updates through some `LiquidationPositionView` mutation path, but the engine's `liquidate(positionId, owner_)` returns no value and `Cdp` exposes no mutator (no `decreaseDebtAfterLiquidation`, no `releaseCollateralAfterLiquidation`). The propagation snapshot is also memory-only inside the engine, so CDP storage is never touched.

**Impact**: After a liquidation, CDP's view of the position is unchanged. `repayPropagation` is cleared, but `creditMinted` and the rate-segment list still show the same debt. A second `liquidate` call on the same position immediately succeeds (it still looks insolvent, because nothing has changed). This compounds the cascade fees the liquidator can drain per block — a permissioned-to-`address(any)` infinite-replay primitive.

**Recommendation**: Either (a) have `LiquidationEngine.liquidate` return the post-action state and apply it via a `CDP-only` mutator, or (b) move the state mutation inside CDP and use the engine as a pure-router. Update `rate_segments`, `pending_interest`, `creditMinted`, `totalBorrowedAgainstAsset`, `supplyCaps[].debt_total`, and remove the liquidated collateral from `p.collateral_assets`.

**Solodit pattern**: SOL-Defi-Lending-2 (failed liquidation accounting), SOL-Defi-Lending-3 (self-liquidation loophole — though here it's replay-liquidation), SOL-Defi-Lending-11 (discrepancy between intent and outcome).

---

### C-7 — Bad-debt cascade has no reentrancy guard across 5 external calls  (Critical)

**Location**: `Cdp.sol:726-763` (`_absorbBadDebt`), `768-783` (`handleAuctionShortfall`)

**Description**: `_absorbBadDebt` executes five external calls in sequence: `revenueDistributor.absorbFromReserve`, `ltvDisco.queueAuction`, `transmuterJunior.absorbFromJunior`, `transmuterSenior.absorbFromSenior`, plus the implicit haircut step (recorded inside Transmuter). State (`pendingBadDebt`) is zeroed *before* the calls in `recordPendingBadDebt` (which is good), but the cascade itself has no `nonReentrant`, and `handleAuctionShortfall` re-enters at step 3 without any guard.

Re-entry vectors:
- A malicious `revenueDistributor` (settable by owner — see M-2) can call back into `recordPendingBadDebt` (msg.sender == address(this) is allowed if a delegate re-enters via the engine), or call `handleAuctionShortfall` (gated to `auctionContract`, also owner-settable).
- A malicious `transmuterJunior` can callback into `liquidate` from inside `absorbFromJunior` while the caller's CEI on debt mutation hasn't completed (see C-6).

Read-only re-entry is also a concern: `position`, `positionDebt`, `borrowRateDiscount`, and `totalBorrowedAgainst` are all callable mid-cascade; mid-cascade state shows residuals that have already been "settled" externally but not yet recorded internally.

**Impact**: Combined with C-6 (state not updated post-liquidation), a malicious organ can double-claim from each cascade step.

**Recommendation**: Inherit OZ `ReentrancyGuard`; add `nonReentrant` to `liquidate`, `deposit`, `withdraw`, `increaseDebt`, `repay`, `closePosition`, `recordPendingBadDebt`, `handleAuctionShortfall`, and `accrue`. Confirm `_absorbBadDebt`'s CEI by re-reading each organ for inbound callbacks.

**Solodit pattern**: SOL-AM-ReentrancyAttack-1 (read-only reentrancy), SOL-AM-ReentrancyAttack-2 (untrusted external).

---

### M-1 — `_assertCollateralRateAlignment` does NOT verify per-asset rate alignment  (Major)

**Location**: `Cdp.sol:844-889`

**Description**: The function NatSpec (lines 837-843) states it "asserts the per-asset tracked total (`collateralRateAssurance[asset]`) equals the live sum of position-level collateral for that asset." The implementation does no such thing. It only constructs a `Basket` populated with:

- `credit_minted`, `pending_revenue`, `pending_bad_debt`.
- A `CollateralType` array where `max_LTV` is hard-coded to **0** at line 855 (`CdpInvariants.CollateralType({denom: sc.asset_denom, max_LTV: 0})`).
- A `SupplyCap` array.

`inv_max_ltv_capped` then trivially passes (0 ≤ MAX_LTV_HARD_CAP). The actual rate-alignment predicate (sum of position-level collateral == `collateralRateAssurance`) is never evaluated.

**Impact**: The advertised "always-on rate-assurance" defense is a no-op for the most critical invariant. Withdraw mis-bookkeeping or deposit accounting errors (e.g. C-2) flow through without triggering. This contract is listed in the master plan as one of the four with always-on production runtime invariants — so the gap is structural.

**Recommendation**: Loop over `supplyCaps` and for each `denom`, iterate `_positions[*]` (gas-permitting) or, more efficiently, maintain a parallel `sumOfPositionsByAsset[denom]` accumulator updated alongside `collateralRateAssurance[denom]` and assert equality. At minimum populate `collateral_types[i].max_LTV` from `Collateral.currentMaxLTV(denom)`.

**Solodit pattern**: SOL-Basics-Math-1 (logic-bug — claimed property not enforced).

---

### M-2 — Seven cross-organ setters lack timelock, events, and address-zero validation  (Major)

**Location**: `Cdp.sol:288-307` (`setRevenueDistributor`, `setLtvDisco`, `setTransmuter`, `setLiquidationEngine`, `setAuctionContract`), `Cdp.sol:309-311` (`setBasketFrozen`), `Cdp.sol:313-320` (`registerSupplyCap`)

**Description**: Each setter is `onlyOwner` (or `onlyOwnerOrGovernance` for `setBasketFrozen`), takes a raw address, and writes storage with no event emission, no zero-address validation, no timelock. The bad-debt cascade dispatches to these addresses — a compromised or malicious owner can swap each step with an attacker-controlled contract.

**Impact**:
- `setRevenueDistributor(attacker)` → next `absorbFromReserve` returns `type(uint256).max`, draining the entire residual to attacker's accounting.
- `setLtvDisco(attacker)` → same.
- `setTransmuter(attackerJ, attackerS)` → senior absorb returns arbitrary `(absorbed, newResidual)`; cascade fully poisoned.
- `setLiquidationEngine(attacker)` → arbitrary code on `liquidate(positionId, owner)`.
- `setAuctionContract(attacker)` → attacker can call `handleAuctionShortfall` arbitrarily.
- `setBasketFrozen(true)` → permanent DoS by governance; combined with the absence of unfreeze restrictions, irrecoverable user funds (positions can't withdraw — see also SOL-Defi-Lending-4).

**Recommendation**: Route these through `requestConfigChange / executeConfigChange` with a 14d timelock; reject `address(0)`; emit a `SetX(prev, next)` event for each.

**Solodit pattern**: SOL-Basics-AC-4 (two-step for critical privileges), SOL-Defi-Lending-4 (pause path causes liquidations), SOL-Basics-AC-2.

---

### M-3 — `recordPendingBadDebt` self-call branch enables msg.sender == address(this) re-entry  (Major)

**Location**: `Cdp.sol:710-720`

**Description**:
```solidity
function recordPendingBadDebt(bytes32 asset, uint256 amount) external {
    if (msg.sender != address(liquidationEngine) && msg.sender != address(this)) {
        revert NotAuction();
    }
    pendingBadDebt += amount;
    uint256 head = pendingBadDebt;
    pendingBadDebt = 0;
    _absorbBadDebt(asset, head);
}
```

Two issues:
1. `msg.sender == address(this)` allows recursive invocation from any internal flow. Any of the five organs called from `_absorbBadDebt` could in turn call `Cdp.recordPendingBadDebt(asset, x)` via a malicious callback if they were granted permission to invoke `Cdp` directly — and the `address(this)` branch keeps the door open. The comment says "for tests" but the branch is live in production.
2. `head` includes any pre-existing `pendingBadDebt` not just the newly recorded `amount`. If a prior in-flight cascade left state, this conflates them. Given `pendingBadDebt` is only written here and `_absorbBadDebt` is synchronous, the invariant holds in steady state — but reentry within the same call (via a malicious organ) breaks it.

**Recommendation**: Remove the `address(this)` branch (`onlyEngine` modifier instead) and add `nonReentrant`.

---

### M-4 — `setLentIntoTrancheValue` is a production write to a borrow-cap input  (Major)

**Location**: `Cdp.sol:333-342`

**Description**: `_lentIntoTranche(asset)` reads from `_lentIntoTrancheStore[asset]`, and that storage is written by `setLentIntoTrancheValue(asset, v)` which is `onlyOwner`. The Quint spec / NatSpec describes this as a "test/integration hook" but the production code path (`increaseDebt` → `Collateral.requireBorrowAllowed`) consumes it. The owner can therefore lift the onboarding-window borrow cap by writing an arbitrarily large `v`.

**Impact**: Onboarding-window borrow cap (AUTONOMOUS_COLLATERAL.md §3/§4) is unenforceable. Owner unilaterally bypasses the autonomous-collateral safety.

**Recommendation**: Replace with a live read from a `ITransmuterTrancheView` set once at deploy (or behind timelock); remove the direct storage write entirely.

**Solodit pattern**: SOL-Basics-AC-2 (owner-only state-write with no constraint).

---

### M-5 — `repay` and `closePosition` don't enforce `debtMinimum` post-decrement  (Major)

**Location**: `Cdp.sol:537-574`, `Cdp.sol:631-666`

**Description**: `increaseDebt` enforces `totalPositionDebt(p) >= debtMinimum` after the mutation (line 513). `repay` and `closePosition` do not. A user can repay down to 1 wei of debt and leave a dust position open, costing the protocol bookkeeping gas indefinitely, blocking liquidation incentives (per SOL-Defi-Lending-7), and creating positions that can't be liquidated profitably.

**Recommendation**: After the LIFO drain in both functions, if `totalPositionDebt(p) > 0` then `require(totalPositionDebt(p) >= debtMinimum)`. If `== 0`, optionally close the position (delete `_positions[positionId]`).

**Solodit pattern**: SOL-Defi-Lending-7 (small positions overlooked).

---

### M-6 — Withdraw doesn't refresh LTV when collateral is fully removed, and the post-withdraw insolvency check uses freshly-refreshed LTV  (Major)

**Location**: `Cdp.sol:430-474`, `Cdp.sol:921-928`

**Description**: `withdraw` calls `_refreshLtvFromCollateral(p)` (line 466), which updates `max_LTV` from `Collateral.currentMaxLTV` on every still-positive collateral entry. But the entry whose `asset_amount` is now zero is not removed from `p.collateral_assets[]`. The `avgMaxLTV` computation in `CdpInternal` then walks `collateral_assets` and computes `weighted += mulRatio(max_LTV, assetV, cv)`. For a zero-amount entry, `assetV == 0`, so the term is 0, so the result is unchanged — but the list grows unboundedly across deposit/withdraw cycles.

A targeted attack: deposit 9 different assets, withdraw all 9, repeat 1000 times → `collateral_assets[]` has 9000+ entries. Every subsequent `withdraw` / `insolvent` call linear-scans, hitting block gas limits → permanent DoS on the position (the owner can't repay or close, see C-1/C-5, but they also can't withdraw to recover).

**Recommendation**: When `asset_amount` reaches zero, splice the entry out of `p.collateral_assets[]` (swap-and-pop). Same for `mergeFund`/`subtractFund` in `CdpInternal.sol`.

**Solodit pattern**: SOL-Basics-AL-4 / -5 (delete semantics), SOL-Basics-AL-9 (gas DoS).

---

### M-7 — `closePosition` doesn't update `totalBorrowedAgainstAsset` or per-asset `debt_total`  (Major)

**Location**: `Cdp.sol:631-666`

**Description**: The function decrements `creditMinted` but leaves `totalBorrowedAgainstAsset[asset]` and `supplyCaps[…].debt_total` untouched. Because `borrowAsset` is not even an argument to `closePosition`, there's no way to write back — but the spec implies the closed debt was minted against some asset, and that asset's borrow ledger drifts every close.

**Impact**: After many opens/closes, `totalBorrowedAgainstAsset` overstates the live borrow. `Collateral.requireBorrowAllowed` then mistakenly trips the onboarding-window borrow cap. New legitimate borrows revert.

**Recommendation**: Either add a `borrowAsset` argument and decrement; or have the position track its own `borrowAssetUsedForLastIncrease` (the rate-segments don't carry it currently) and decrement automatically.

**Solodit pattern**: SOL-Basics-Math-1 (state drift through omission).

---

### M-8 — Affiliate fee field `fee == 0` is rejected, but the upper-bound check is `> affiliateFeeMax` instead of `> MembraneConstants.MAX_AFFILIATE_FEE`  (Major)

**Location**: `Cdp.sol:684-692`

**Description**: `setAffiliate(...)` validates `fee == 0 || fee > affiliateFeeMax`. The constructor caps `affiliateFeeMax <= MAX_AFFILIATE_FEE`. If governance later changes `affiliateFeeMax` via timelock to a larger value (the `_applyConfigChange` for `cdp.affiliate_fee_max` only checks against `MAX_AFFILIATE_FEE`), affiliates set when the cap was lower stay valid even though they may now be considered above-cap by some external view. Not exploitable on its own, but interacts with M-2 (unverified setters).

A bigger issue: `_affiliations[positionId]` is never deleted when the position is liquidated or closed (see C-5/C-6). Affiliate entries persist on dead positions.

**Recommendation**: Clear `_affiliations[positionId]` on close / liquidation. Validate `fee` directly against `MAX_AFFILIATE_FEE` if the intent is a global cap.

---

### Min-1 — `liquidationStatsLength` counter never decrements; ring-buffer semantic is missing  (Minor)

**Location**: `Cdp.sol:608-612`

**Description**: The counter caps at `liquidationStatLimit` and stops incrementing — but real ring-buffer semantics overwrite oldest entries. Here, after the cap is hit, the counter is frozen. Once cap is reached, every subsequent liquidation does not even tick the counter; observers can't distinguish "no liquidations" from "saturated". Cosmetic, but the NatSpec implies a ring buffer.

**Recommendation**: Use `liquidationStatsLength = (liquidationStatsLength + 1) % liquidationStatLimit;` or emit a sequence id from an unbounded counter and a separate "active stat count".

---

### Min-2 — `currentPositionId` initialized to 1 in the constructor but `position_id == 0` is used as the "create-new" sentinel; first deposit allocates id 1, then bumps to 2  (Minor)

**Location**: `Cdp.sol:281`, `Cdp.sol:364-368`

**Description**: Off-by-one: `currentPositionId = 1` then `finalPositionId = currentPositionId++` assigns 1 to the first user and bumps to 2. Works, but creates an unaudited dependency on the post-increment expression. A future change to `++currentPositionId` would break the contract because `0` is the sentinel.

**Recommendation**: Comment the sentinel pattern; consider explicit `if (positionId == 0) { finalPositionId = ++currentPositionId; }` to make the semantics explicit.

---

### Min-3 — `deposit` rejects `positionOwner == address(0)` via `ZeroAmount` error  (Minor)

**Location**: `Cdp.sol:359`

**Description**: `if (positionOwner == address(0)) revert ZeroAmount();` — wrong error name. Should be `ZeroAddress`.

---

### Min-4 — `_loadMemPosition` allocates and copies four arrays on every read  (Minor)

**Location**: `Cdp.sol:903-919`

**Description**: Used by `positionDebt`, `positionCollateralValue`, `withdraw`, `increaseDebt`, `liquidate`. Cost grows linearly in the number of rate-segments and collateral entries, which (see M-6) can be unbounded.

**Recommendation**: Pass storage references into the `CdpInternal` helpers; convert `Position` to a `storage` pointer signature.

---

### Min-5 — `CollateralRateAssuranceFailed` error always carries zeros  (Minor)

**Location**: `Cdp.sol:870, 874, 877, 880, 883, 886`

**Description**: Every failure path reverts with `CollateralRateAssuranceFailed(bytes32(0), 0, 0)`. Off-chain observers cannot tell which invariant failed.

**Recommendation**: Emit a discriminated error per failing predicate (`LiqFeeAboveCap`, `MaxLtvAboveHardCap`, etc.), or include a `bytes32 invariantId` argument.

---

### Min-6 — `accrue(0)` silently succeeds and runs `_assertCollateralRateAlignment`  (Minor)

**Location**: `Cdp.sol:673-678`

**Description**: When `elapsed == 0`, the function skips the `accrueInterest` call entirely but still runs the (expensive) rate-assurance pass. Cheap DoS vector for anyone to grief block gas if `_assertCollateralRateAlignment` is rewritten to actually iterate (see M-1's recommendation).

**Recommendation**: `require(elapsed > 0)` if accrue is meant to be a state-write entrypoint; otherwise gate the assurance run.

---

### Inf-1 — NatSpec on `_assertCollateralRateAlignment` is incorrect  (Informational)

See M-1: docstring promises a property the body doesn't enforce.

### Inf-2 — `CdpInvariants.MAX_POSITIONS_AMOUNT = 10` disagrees with `Cdp.MAX_POSITIONS_AMOUNT = 9`  (Informational)

**Location**: `CdpInvariants.sol:61` vs `Cdp.sol:55`

The invariant library and the production cap differ. The library is currently a no-op (it returns `true` regardless), but if `inv_max_positions_per_user` is ever wired up the values diverge.

### Inf-3 — `IRevDistReserveAbsorber.absorbFromReserve` return value is trusted unchecked  (Informational)

**Location**: `Cdp.sol:732`

`reserveAbsorbed = revenueDistributor.absorbFromReserve(residual)`. If `reserveAbsorbed > residual`, the next line `residual -= reserveAbsorbed` underflows and reverts (good), but a malicious organ returning `residual` exactly skips the rest of the cascade silently. Not exploitable from outside (the address is owner-set), but combined with M-2 the trust assumption should be documented.

### Inf-4 — `event CollateralRateAlignmentChecked(bytes32 asset)` always emitted with `bytes32(0)`  (Informational)

Same root cause as Min-5.

### Inf-5 — `affiliations` are stored but never read inside CDP  (Informational)

`_affiliations` is written by `setAffiliate` and only read via the `affiliationsLength` view. No fee distribution path consumes it. Either the integration is incomplete (Phase D wiring gap) or the storage is dead weight.

---

## Positive observations

1. **`AccessControl.sol` is well-structured.** Owner / governance distinctness enforced at init, 2-step owner transfer, 14d+2d timelock window for config changes, permissionless `executeConfigChange` inside the window — matches the Quint spec accurately.

2. **`onlyAuction` modifier correctly gates `handleAuctionShortfall`** to the recorded `auctionContract` (modulo M-2's settability concern).

3. **`recordPendingBadDebt` zeroes `pendingBadDebt` BEFORE calling `_absorbBadDebt`** — correct CEI on the accumulator, even if individual cascade steps still need a guard (C-7).

4. **`MAX_LIQ_FEE` / `MAX_AFFILIATE_FEE` enforced at both constructor and `_applyConfigChange`** — no silent path past the hard cap.

5. **`Collateral.requireWithdrawAllowed` and `requireBorrowAllowed` are called BEFORE state mutation** in `withdraw` and `increaseDebt` — correct ordering for the onboarding-window invariant.

6. **`Math.mulRatio` uses `OpenZeppelin Math.mulDiv`** under the hood — no precision-loss / overflow risk in the ratio paths.

7. **`MAX_LTV_HARD_CAP` (90%) clamped inside `Collateral.currentMaxLTV`** — even an oracle returning >90% can't push effective LTV above the structural cap (modulo the C-3 caller-supplied price bypass, which is a separate failure mode).

8. **`satSub` used consistently** in the withdraw and supply-cap decrement paths — prevents underflow on bookkeeping that may drift slightly with rounding.

9. **`debtContract.accrueInterest` is `onlyCdp`** — direct external accrual is blocked. (The vulnerability in C-4 is that CDP's own `accrue` is permissionless and forwards untrusted `elapsed`.)

10. **`MAX_POSITIONS_AMOUNT` (9) caps per-user position count** — bounded iteration on `userPositionIds[positionOwner]`.

---

## Cross-reference — Solodit patterns matched

| Pattern | Finding |
|---|---|
| SOL-Defi-Lending-2 (failed liquidation) | C-6 |
| SOL-Defi-Lending-3 (self-liquidation loophole) | C-1, C-5 |
| SOL-Defi-Lending-4 (pause path causes liquidations) | M-2 |
| SOL-Defi-Lending-7 (small positions) | M-5 |
| SOL-Defi-Lending-8 (interest misaccounted) | C-4 |
| SOL-Defi-Lending-11 (discrepancy in liquidation) | C-6 |
| SOL-Defi-Lending-12 (perma-debt loophole) | C-1, C-5 |
| SOL-Defi-Oracle-2 / -13 / -14 | C-3 |
| SOL-AM-PMA-1 (price manipulable) | C-3 |
| SOL-AM-ReentrancyAttack-1 / -2 | C-7 |
| SOL-AM-DA-1 (donation/no-deposit drift) | C-2 |
| SOL-Basics-AC-2 (missing access on state-mutator) | C-4, M-4 |
| SOL-Basics-AC-4 (two-step privilege) | M-2 |
| SOL-Basics-AL-4/-5/-9 (array semantics + gas DoS) | M-6 |
| SOL-Basics-Math-1 (logic-bug) | M-1, M-7 |
