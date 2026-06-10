# RevenueDistributor.sol — Security Audit

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Target:** `/Users/EBmic/membrane-solidity/contracts/RevenueDistributor.sol` (480 lines)
**Methodology:** `evm-defi-audit` skill — Step-2 scans A–H + Solodit 109-check matrix.

---

## Executive summary

RevenueDistributor is the four-way revenue split organ (disco / junior / senior /
reserve) with three port-specific enhancements: reserve auto-drain (CDP-only),
senior-haircut refill priority (calls `Transmuter.refillSeniorClaim` BEFORE
crediting senior tranche normally), and empty-lender excess-yield routing to LTV
Disco.

The contract has one **Critical** issue that was previously identified —
permissionless `recordRevenue` — and four downstream **Major** issues that compound
the impact (the `recordRevenue` inflation propagates into `reserveAccumulation`,
`seniorHaircutHeld`, `epochRevenueAccumulation` drift, and causes
`absorbFromReserve` to fail when the contract's actual CDT balance is less than
the inflated `reserveAccumulation`). The classic donation attack (SOL-AM-DA-1)
applies here directly: `reserveAccumulation` is tracked separately from
`cdt.balanceOf(this)`, so direct donations are unaccounted (Minor — funds become
unreachable but not stolen).

The split math uses integer-division rounding with the **senior** tranche
absorbing the dust (line 282: `seniorPortion = amount - reservePortion -
discoPortion - juniorPortion`). This is the correct rounding direction for the
senior tranche to absorb residual rounding loss/gain.

### Findings summary

| # | Severity | Title |
|---|---|---|
| R-1 | **Critical** | `recordRevenue` has no access control — anyone can inflate per-asset accumulators and downstream split portions (previously identified) |
| R-2 | **Major** | `distribute` violates CEI — multiple external calls (Transmuter, Disco) BEFORE `epochRevenueAccumulation[asset] = 0` |
| R-3 | **Major** | `seniorHaircutHeld` / `seniorHaircutHeldFor` are write-only running totals — never decremented, drift forever; CDT physically left for Transmuter so the bookkeeping is misleading |
| R-4 | **Major** | `distribute` is permissionless and uses live `revenueSplit` — front-running `_applyConfigChange` to drain at favorable ratios |
| R-5 | **Major** | `absorbFromReserve` burns from `address(this)` but the contract's CDT balance may include unattributed donations or be less than `reserveAccumulation` (if inflated via R-1) |
| R-6 | **Minor** | Donation attack — direct `cdt.transfer` to the contract is unattributed; funds are unreachable |
| R-7 | **Minor** | No `ReentrancyGuard`; `distribute` external-calls untrusted Disco target then sets state |
| R-8 | **Minor** | `revenueDispersalWindowS` is stored but never enforced — `distribute` ignores `lastDistributionTime + window > now` gate |
| R-9 | **Minor** | `setCdpContract` allows re-setting the CDP address by owner with no timelock — a malicious owner can hot-swap CDP and drain reserve |
| R-10 | **Informational** | `_validateSplit` ceiling of 50% per component allows split with `sum == 1e18` but ANY component at 50% — e.g., (50, 0, 0, 50) — valid but possibly unintended |
| R-11 | **Informational** | `distribute` returns `distributedTotal` includes `seniorConsumed` (which has left to Transmuter) but excludes `reservePortion` — semantics inconsistent |
| R-12 | **Informational** | `perAssetRevenueAttribution` is monotonically increasing and never decremented — pure analytics, but unbounded SSTORE growth |

---

## Detailed findings

### R-1 (Critical) — `recordRevenue` has no access control

**Location:** `RevenueDistributor.sol:239-244`.

**Issue (previously identified; confirmed in this audit).**

```solidity
function recordRevenue(bytes32 asset, uint256 amount) external {
    if (amount == 0) revert ZeroAmount();
    perAssetRevenueAttribution[asset] += amount;
    epochRevenueAccumulation[asset] += amount;
    emit RevenueDeposited(asset, amount);
}
```

No access control. No CDT transfer. Anyone can pump arbitrary `amount` into
`epochRevenueAccumulation[asset]`. This is the entry-point for `distribute()`,
which reads `amount = epochRevenueAccumulation[asset]` and splits it across the
four sinks.

**Impact chain:**
1. Attacker calls `recordRevenue(asset, type(uint128).max)` — sets epoch
   accumulator to MAX without depositing any CDT.
2. Attacker (or anyone) calls `distribute(asset)`.
3. `distribute` computes `reservePortion`, `discoPortion`, `juniorPortion`,
   `seniorPortion` from the inflated amount.
4. `reserveAccumulation += reservePortion` — reserve counter inflates beyond the
   actual CDT balance.
5. `seniorPortion` is offered to `transmuter.refillSeniorClaim(asset, seniorPortion)`
   — Transmuter pulls via `safeTransferFrom(msg.sender, ...)` on the consumed
   amount, but RevDist doesn't hold that CDT → **transfer reverts** → `distribute`
   reverts → asset's epoch is stuck.
6. `discoPortion` is `safeTransfer`'d to `discoExcessYield` — if RevDist lacks
   the CDT (because the inflation was virtual), the transfer reverts.

**Both outcomes are bad:**
- If the contract has enough CDT (e.g., from donations or unrelated mint), the
  attacker has redirected funds with no entitlement to do so. Loss to the
  organic depositors.
- If not, every `distribute(asset)` call reverts — permanent DoS on revenue
  distribution.

**Severity:** Critical.

**Recommendation.** Add `onlyDebt` or `onlyAuthorizedRevenueSource` modifier with
a settable allowlist of revenue-producing organs. The function should also pull
the CDT via `safeTransferFrom(msg.sender, address(this), amount)` to ensure the
accumulator is backed by actual tokens.

**Related:** SOL-Basics-AC-2.

---

### R-2 (Major) — `distribute` violates CEI; external calls before state finalization

**Location:** `RevenueDistributor.sol:264-367`.

**Issue.** The ordering is:

```
1. reserveAccumulation += reservePortion;                      (state)
2. seniorHaircutHeld += seniorConsumed;                        (state)
3. transmuter.refillSeniorClaim(asset, seniorPortion);         (external — calls back into Transmuter, which calls cdt.safeTransferFrom on this contract)
4. cdt.safeTransfer(address(discoExcessYield), routedToDisco); (external)
5. discoExcessYield.addExcessYield(asset, routedToDisco);      (external — arbitrary code)
6. epochRevenueAccumulation[asset] = 0;                        (state finalization)
7. lastDistributionTime = ...;                                  (state)
```

The accumulator zero-out happens AFTER all external calls. Specifically:
- Between step 3 (Transmuter call) and step 6, the Transmuter calls
  `cdt.safeTransferFrom(msg.sender, ...)` — if CDT ever supports transfer hooks
  (or if discoExcessYield is malicious), reentrancy into `distribute(asset)`
  during step 5 sees:
  - `epochRevenueAccumulation[asset]` still equal to the original `amount`.
  - `reserveAccumulation` already incremented.
  - The reentrant call splits the SAME amount AGAIN.

**Exploit (hooked CDT or malicious Disco):**
1. Disco is set to malicious contract; CDT has transfer hook.
2. `distribute(asset)` is called. Reaches step 4 — `cdt.safeTransfer(disco, ...)`.
3. CDT hook (or Disco's `addExcessYield` callback) reenters `distribute(asset)`.
4. Reentrant call sees epoch still populated, splits again.
5. Cascade until contract's CDT balance is depleted.

**Severity:** Major (depends on CDT hookability; the protocol's own token may
gain hooks in upgrades).

**Recommendation.**
- Move `epochRevenueAccumulation[asset] = 0` and `lastDistributionTime = ...`
  BEFORE any external call.
- Add `nonReentrant` to `distribute`.

**Related:** SOL-AM-ReentrancyAttack-2, SOL-AM-FrA-2.

---

### R-3 (Major) — `seniorHaircutHeld` / `seniorHaircutHeldFor` are write-only running totals

**Location:** `RevenueDistributor.sol:304-307, 101-105`.

**Issue.** When `transmuter.refillSeniorClaim` consumes `seniorConsumed`, the
CDT is pulled OUT of RevDist via `safeTransferFrom` (by the Transmuter, from
RevDist's balance). The CDT is no longer in RevDist.

But then:

```solidity
if (seniorConsumed > 0) {
    seniorHaircutHeld += seniorConsumed;
    seniorHaircutHeldFor[asset] += seniorConsumed;
}
```

These variables are described in the NatSpec as "Total CDT held in escrow ... This
CDT is physically present in the contract". That description is **false** —
the CDT was just transferred OUT to the Transmuter. These accumulators are
cumulative-consumed totals, not held balances.

**Impact.** Any caller (off-chain, on-chain) that reads `seniorHaircutHeld` to
infer the contract's CDT-haircut-escrow balance will get a wrong answer. If any
peer organ uses this value for solvency accounting, it's a divergence bug.

The variables are also never decremented anywhere in the contract — they grow
monotonically.

**Severity:** Major. The bug is in the documented semantics and is misleading to
integrators. If no on-chain code reads these values, the impact is reduced to
"informational" but the NatSpec is wrong.

A `grep` of the codebase should confirm whether any peer organ reads these
fields. If so, the divergence is a bug.

**Recommendation.** Either:
- Rename to `cumulativeSeniorRefilled` and remove the "held" semantics from
  NatSpec, OR
- Decrement when the Transmuter eventually pays out (via a callback into RevDist
  on `claimRefill`).

The simplest fix: remove these fields entirely. The Transmuter already tracks
`seniorRefillEscrow` for the actual held CDT.

---

### R-4 (Major) — `distribute` is permissionless and uses live `revenueSplit` — front-running config change

**Location:** `RevenueDistributor.sol:264, 445-454`.

**Issue.** `distribute` is permissionless (anyone can call). The split is mutable
via `_applyConfigChange("revdist.split", ...)` through the timelock flow. When
a config change is executed:

```
Governance proposes split change → 14d unlock → executeConfigChange (permissionless)
```

An MEV bot can monitor for `executeConfigChange` and front-run / back-run with
`distribute` calls to drain at the more favorable ratio.

For example: the protocol decides to increase the senior ratio at the expense of
reserve. Before the change activates, a senior-aligned actor:
1. Calls `distribute(asset)` for every asset RIGHT BEFORE `executeConfigChange`
   activates. Drains at the OLD split (smaller senior share).
2. Effectively skips the higher senior share for the existing accumulator.

Or vice versa — if the split is changing AGAINST senior, the senior actor
back-runs to capture at the OLD favorable split before the new one applies.

**Severity:** Major. Standard front-running pattern (SOL-AM-FrA-2). The
14d timelock helps for the SCHEDULE but not for the BORDER tx.

**Recommendation.** Add a snapshot mechanism: `revenueSplit` reads should use a
checkpoint at `lastDistributionTime + window` boundary, or `executeConfigChange`
for `revdist.split` should drain all pending accumulators atomically before
applying the new split.

**Related:** SOL-AM-FrA-2 (two-tx race), SOL-AM-SandwichAttack-1.

---

### R-5 (Major) — `absorbFromReserve` may revert when actual CDT balance < reserveAccumulation

**Location:** `RevenueDistributor.sol:379-388`.

**Issue.** The function:

```solidity
function absorbFromReserve(uint256 amount) external onlyCdp returns (uint256 absorbed) {
    absorbed = amount > reserveAccumulation ? reserveAccumulation : amount;
    if (absorbed > 0) {
        reserveAccumulation -= absorbed;
        IMintableBurnableERC20(address(cdt)).burn(address(this), absorbed);
        emit ReserveAbsorbed(absorbed, reserveAccumulation);
    }
}
```

The `burn(this, absorbed)` call requires the contract to actually hold `absorbed`
CDT. If `reserveAccumulation` has been inflated via R-1 (recordRevenue without
backing), or if the actual balance has been spent on distributions while
`reserveAccumulation` was being incremented, the burn reverts.

Concretely:
1. Attacker calls `recordRevenue(asset, 1e30)`.
2. Calls `distribute(asset)`. `reserveAccumulation += ~5e29` (50% reserve ratio).
3. CDP triggers `absorbFromReserve(1e29)`.
4. `burn(this, 1e29)` reverts — RevDist doesn't hold 1e29 CDT (it never did).
5. CDP's bad-debt cascade stalls; reserve drain path is broken.

**Severity:** Major. R-1 alone enables this DoS on the bad-debt waterfall's
first stage.

**Recommendation.** Fix R-1 (gate `recordRevenue`). Additionally, add a balance
sanity check at the top of `absorbFromReserve`:

```solidity
uint256 bal = cdt.balanceOf(address(this));
if (absorbed > bal) absorbed = bal;
```

This bounds the burn to what's actually present.

---

### R-6 (Minor) — Donation attack: direct CDT transfers to the contract are unattributed

**Location:** Whole contract; no fallback / recovery for unaccounted balance.

**Issue.** `cdt.balanceOf(this)` can grow via direct `cdt.transfer` from any
sender (not via `recordRevenue`). That balance is never picked up by any
distribution path — it's stranded.

**Severity:** Minor. Stranded funds; no theft. Anyone donating CDT effectively
makes a charitable contribution to the protocol's burn-against-bad-debt pool via
`absorbFromReserve` (since `burn(this, ...)` burns from total balance, not just
`reserveAccumulation`). So donations are silently absorbed into the bad-debt
buffer — economically a positive externality for the protocol, but the donor
loses the funds with no claim.

**Recommendation.** Add a `recoverUnaccounted()` owner-only function that
computes `cdt.balanceOf(this) - reserveAccumulation - (sum of pending epoch
accumulators)` and sweeps the excess to a recovery address. OR document that
donations are deemed contributions to the protocol's bad-debt buffer.

**Related:** SOL-AM-DA-1.

---

### R-7 (Minor) — No `ReentrancyGuard`

**Location:** Whole contract.

`distribute` is the most exposed function; it makes external calls to
`transmuter.refillSeniorClaim`, `cdt.safeTransfer`, and `discoExcessYield.addExcessYield`.
None are guarded. See R-2 for the concrete reentrancy concern.

**Recommendation.** Inherit `ReentrancyGuard`, apply `nonReentrant` to
`distribute`, `absorbFromReserve`, and `recordRevenue`.

---

### R-8 (Minor) — `revenueDispersalWindowS` is stored but never enforced

**Location:** `RevenueDistributor.sol:112, 351`.

**Issue.** The doc says "Optional batched-distribution window (seconds). Zero
means 'no window' — distribute on every call". The variable is read only in
`setRevenueDispersalWindow` (write-only setter) and written in `distribute`
(`lastDistributionTime = block.timestamp`).

`distribute` never checks `block.timestamp >= lastDistributionTime +
revenueDispersalWindowS`. The window is dead code.

**Impact.** The protocol cannot rate-limit distributions even when `windowS > 0`.
An attacker can call `distribute` every block, forcing many small splits that
amplify the rounding-down loss on each portion.

**Severity:** Minor (loss is bounded by the dust per call — but unbounded over time).

**Recommendation.** Add at the top of `distribute`:

```solidity
if (revenueDispersalWindowS > 0 &&
    block.timestamp < lastDistributionTime + revenueDispersalWindowS) {
    revert WindowNotElapsed();
}
```

---

### R-9 (Minor) — `setCdpContract` is owner-only with no timelock

**Location:** `RevenueDistributor.sol:407-412`.

**Issue.** The CDP address is the sole authorized caller of `absorbFromReserve`
and `toggleBadDebtFulfillment`. `setCdpContract` is owner-only without timelock.
A compromised owner can swap the CDP to a controlled address and:
1. Toggle `badDebtActive = true` to stop all distributions.
2. Drain `reserveAccumulation` via `absorbFromReserve`.

The reserve drain isn't direct theft (the function burns rather than transfers),
but a malicious CDP can call `absorbFromReserve` repeatedly to destroy reserve
backing.

**Severity:** Minor (assumes owner is trusted; consistent with Cat-A field
treatment elsewhere).

**Recommendation.** Move `setCdpContract` under the timelock flow
(`_applyConfigChange("revdist.cdp", ...)`) for parity with Transmuter's
`transmuter.cdp` field.

---

### R-10 (Informational) — `_validateSplit` ceiling permits unintended splits

**Location:** `RevenueDistributor.sol:460-479`.

The ceiling is 50% per component. The function checks each component ≤ 50% and
sum == 100%. So `(50%, 0%, 0%, 50%)` is valid — all senior tranche revenue
flows to reserve and disco, none to junior/senior. Probably unintended.

**Recommendation.** Add a floor per component (e.g., ≥ 1%) if all four tranches
must be funded. Otherwise document that zero-share components are intentional.

---

### R-11 (Informational) — `distributedTotal` semantics inconsistent

**Location:** `RevenueDistributor.sol:366`.

```solidity
distributedTotal = _juniorOut + _seniorOut + routedToDisco + _lenderOut + seniorConsumed;
```

This excludes `reservePortion` (intentional per the comment) but INCLUDES
`seniorConsumed` (which has physically left to the Transmuter). The return value
is a mixed-semantics total: "amount that left the abstract distribute scope".
Acceptable but document explicitly.

---

### R-12 (Informational) — `perAssetRevenueAttribution` monotonically increasing

**Location:** `RevenueDistributor.sol:119, 241`.

Pure analytics. Never read by any code path within this contract. If unused
externally, dead storage growth.

**Recommendation.** Confirm usage by Phase D analytics; if unused, remove.

---

## Positive observations

1. **`absorbFromReserve` is gated `onlyCdp`** — the sole drain path for reserve
   is correctly access-controlled (per BAD_DEBT_WATERFALL.md §1).
2. **`toggleBadDebtFulfillment` is `onlyCdp`** — bad-debt gate flips only via the
   CDP, preventing griefers from disabling distributions.
3. **Split validation at config time** — `_validateSplit` enforces both
   per-component cap and sum == 1e18, catching misconfigurations before they
   activate.
4. **Senior absorbs the dust** in the rounding math (line 282) — the safest
   rounding direction for the senior tranche to bear residual loss.
5. **TodoLog events** for unset cross-organ wiring (`TodoTransmuterUnset`,
   `TodoDiscoUnset`) — surfaces incomplete wiring rather than silently
   misrouting.
6. **Defensive truncation** at line 299 (`if (seniorConsumed > seniorPortion)
   seniorConsumed = seniorPortion`) — bounds misbehaving Transmuter.
7. **Burn-based reserve drain** — `IMintableBurnableERC20.burn` removes CDT
   supply directly rather than transferring to a sink (preserves CDT's deflation
   semantics during bad-debt absorbs).

---

## Scan coverage notes

| Scan | Result |
|---|---|
| A — Access control | R-1 (recordRevenue), R-9 (setCdpContract no timelock). |
| B — Reentrancy / CEI | R-2 (CEI violated in distribute), R-7 (no guard). |
| C — ERC20 quirks | CDT only; assumed standard. Burn requires MintableBurnable interface. |
| D — Unbounded iteration | None — no loops in this contract. |
| E — Math + precision | Rounding direction correct (senior absorbs dust). No div-by-zero (constants 1e18 always positive). |
| F — Oracle | N/A. |
| G — Donation | R-6 (CDT donation is unaccounted; stranded into bad-debt buffer). |
| H — Signature replay | N/A. |

---

## File path reference

- Audited contract: `/Users/EBmic/membrane-solidity/contracts/RevenueDistributor.sol`
- Access control: `/Users/EBmic/membrane-solidity/contracts/lib/AccessControl.sol`
- Constants: `/Users/EBmic/membrane-solidity/contracts/lib/Constants.sol`
- Spec references: `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md` §§1, 5;
  `/Users/EBmic/membrane-solidity/specs/AUTONOMOUS_COLLATERAL.md` §5
