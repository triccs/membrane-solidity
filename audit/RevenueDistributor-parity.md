# RevenueDistributor — Rust↔Solidity Logic Parity Audit

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Rust source:** `/Users/EBmic/membrane-core/contracts/revenue-distributor/src/contract.rs` (1185 lines), `state.rs`, `reply.rs`.
**Solidity port:** `/Users/EBmic/membrane-solidity/contracts/RevenueDistributor.sol` (480 lines).
**Reference docs:** `BAD_DEBT_WATERFALL.md` §1, §5; `AUTONOMOUS_COLLATERAL.md` §5; `SOLIDITY_PORT_GUIDE.md` Rules 1–4; `audit/RevenueDistributor-findings.md`.

---

## Executive summary

The Solidity port deliberately re-architects revenue distribution. The Rust
contract is a **promise-fulfiller**: it accepts `SetPromises(promises[])` from
CDP, batched-sends affiliate fees via `BankMsg::Send`, and then routes the
post-affiliate residual through a 3-way `disco/junior/senior` split (with
reserve carved out **before** the split) by calling
`Transmuter.AddRevenue{junior=true|false}` and `LtvDisco.AddRevenue` with
**per-asset attribution** weighted by `PER_ASSET_REVENUE_ATTRIBUTION`.

The Solidity port is a **per-asset accumulator**: callers push into
`recordRevenue(asset, amount)`, and a permissionless `distribute(asset)` reads
the per-asset accumulator, snapshots a 4-way split (reserve + disco + junior +
senior all computed from the same `amount` rather than reserve-first then
3-way), calls `Transmuter.refillSeniorClaim` (haircut-refill priority — port
addition), and conditionally routes the disco-share to LTV-Disco when the
asset has zero lenders.

Three classes of divergence:

1. **Intentional port-spec divergence** (BAD_DEBT_WATERFALL.md §1, §5):
   `WithdrawReserve` removed, `absorbFromReserve` (CDP-only) added,
   `refillSeniorClaim` added as a priority gate before crediting senior
   normally.
2. **Intentional simplification**: affiliate-promise flow + `SetPromises` +
   `failed_distributions` retry + `add_non_cdt_revenue` to auction +
   `execute_revenue_distribution` window orchestrator are all OMITTED. The
   port collapses to one external entrypoint per asset.
3. **Unintentional drift** (impact varies, audit-finding overlap):
   permissionless `recordRevenue` (no transfer pull, no auth — R-1 critical),
   missing window enforcement (R-8), CEI violation, split-math semantics
   differ (port computes reserve as a portion of the FULL amount rather than
   computing reserve from the pre-3-way residual).

### Divergence summary

| # | Severity | Class | Title |
|---|---|---|---|
| RDP-1 | Critical | Drift | `recordRevenue` has no auth and no asset pull — accumulator can be inflated independent of CDT balance (also R-1 in findings) |
| RDP-2 | Major | Drift | Split math differs: port computes ALL 4 portions as fractions of `amount`; Rust carves reserve, then re-normalizes a 3-way (disco/junior/senior) ratio against `disco+junior+senior` |
| RDP-3 | Major | Drift | Affiliate-promise flow + `SetPromises` + `failed_distributions` retry + per-asset attribution `PER_ASSET_REVENUE_ATTRIBUTION` are entirely missing from the port |
| RDP-4 | Major | Intentional | Port adds `refillSeniorClaim` priority before senior tranche normal credit (BAD_DEBT_WATERFALL.md §5.2) — correct ordering, verified |
| RDP-5 | Major | Intentional | Rust `WithdrawReserve` operator action removed; Solidity replaces with `absorbFromReserve(uint256) onlyCdp` (BAD_DEBT_WATERFALL.md §1) — verified |
| RDP-6 | Major | Drift | Senior tranche credit is a no-op in the port (port records `seniorHaircutHeld` only; remainder after refill is NOT routed to a senior sink) — Rust calls `transmuter.AddRevenue{junior=false}` with the full senior portion per asset |
| RDP-7 | Major | Drift | Junior tranche credit is a no-op in the port (computed `juniorPortion` is never transferred or notified) — Rust calls `transmuter.AddRevenue{junior=true}` per asset |
| RDP-8 | Major | Intentional | Empty-lender excess-yield routing (port-only enhancement #6, AUTONOMOUS_COLLATERAL.md §5) — verified self-consistent, but `lendersFor` is governance-poked rather than reading the integrated Lending pool |
| RDP-9 | Major | Drift | `revenueDispersalWindowS` is stored but `distribute()` never enforces it; Rust enforces `last_distribution + window_seconds` in both `distribute_promises` and `execute_revenue_distribution` |
| RDP-10 | Major | Drift | `distribute()` CEI: external calls precede `epochRevenueAccumulation[asset] = 0` zero-out (R-2 in findings) |
| RDP-11 | Major | Drift | Bad-debt-active path: Rust auto-routes the available balance to `CDP.FulfillBadDebt` while keeping reserve carved out; port silently emits `EpochAccumulated` and returns 0 — no CDT actually leaves to fulfill bad debt |
| RDP-12 | Minor | Drift | Rust `keep_raw_cdt` flag (route raw CDT to stakers vs auction it) is not modeled in the port |
| RDP-13 | Minor | Drift | Rust `add_non_cdt_revenue` (collateral-fee → auction `StartAuction`) is omitted; the port has no analog |
| RDP-14 | Minor | Drift | Rust `clear_failed_distributions` + `retry_failed_distribute` + `clear_pending_distributions` admin paths are omitted (port has no failure ledger) |
| RDP-15 | ~~Minor~~ **Major (escalated 2026-07-12), FIXED** | Drift | Rust `take_revenue_from_basket` (pull from CDP `TakeRevenue`) was omitted. ESCALATION: the original entry's claim that the "port relies on the CDP pushing via `recordRevenue`" was WRONG — no push existed either. `Debt.takeRevenue()` had ZERO callers repo-wide, its `onlyCdp` auth contradicted Rust (cdp/src/contract.rs:411-457 auths the revenue distributor), and even a successful mint would have stranded CDT invisible to `distribute()` (nothing bumped `epochRevenueAccumulation`). Net effect: 100% of interest revenue orphaned. FIXED 2026-07-12: `distribute(bytes32("CDT"))` now auto-pulls the Debt basket revenue at STEP D-0 (internal `_pullBasketRevenue`), mirroring the Rust distribution flow's internal `take_revenue_from_basket` call (contract.rs:1000-1014); `Debt.takeRevenue()` auth corrected to revenue-distributor-only. Protocol-owner ruling 2026-07-12: NO standalone external pull entrypoint is ported — the Rust execute existed as a governance-triggered pull and there is no governing DAO. Regression + end-to-end tests in `test/RevenueFlow.t.sol`; selector-checked deploy-conformance probe in `DeployFullSystem.s.sol`. |
| RDP-16 | Minor | Drift | Rust `update_dispersal_window` cross-organ propagates the window value to LtvDisco and Acquisition; port `setRevenueDispersalWindow` is local-only |
| RDP-17 | Minor | Drift | Rust per-asset attribution map (`PER_ASSET_REVENUE_ATTRIBUTION`) is the asset-weight basis for fan-out; port `perAssetRevenueAttribution` is write-only analytics never read by distribute |
| RDP-18 | Minor | Intentional | Rust `revenue_dispersal_window` units are DAYS (default 7); port uses SECONDS (`uint64 windowS`) — unit difference acceptable if config tooling reconciles |
| RDP-19 | Minor | Drift | Rust split validates via `RevenueSplit::validate()` summing to 1.0 with no per-component cap; port adds `MAX_REVDIST_PERCENTAGE = 50%` per component — port is STRICTER, intentional |
| RDP-20 | Informational | Drift | Rust split rounds via `Decimal::to_uint_floor` per share, senior absorbs dust by `senior = batched - disco - junior`; port also lets senior absorb dust (same direction) but operates on raw `amount` not `batched_amount` |

---

## Detailed divergences

### RDP-1 (Critical) — `recordRevenue` permissionless + no transfer pull

**Rust** (`contract.rs:173-250`, `set_promises`): caller must send exact CDT
funds (`info.funds[0].denom == canonical_asset`, `total_promised <= sent_amount`).
On-chain custody is established at intake.

**Solidity** (`RevenueDistributor.sol:239-244`):

```solidity
function recordRevenue(bytes32 asset, uint256 amount) external {
    if (amount == 0) revert ZeroAmount();
    perAssetRevenueAttribution[asset] += amount;
    epochRevenueAccumulation[asset] += amount;
    emit RevenueDeposited(asset, amount);
}
```

No auth, no `safeTransferFrom`. Anyone can pump the accumulator. Downstream
`distribute()` then operates on the inflated counter and either drains real
CDT (theft) or reverts on transfer (DoS). See R-1 in `RevenueDistributor-findings.md`.

**Impact:** Critical — full audit-finding-1 inheritance.

**Recommendation:** Gate `recordRevenue` to the Debt/CDP/Auction
allow-listed callers (mirroring `Staking.depositFee`'s three-source check), or
require `safeTransferFrom(msg.sender, address(this), amount)` so the
accumulator is backed by actual CDT.

---

### RDP-2 (Major) — Split math semantics differ

**Rust** (`contract.rs:341-465`, `distribute_revenue_split` + caller):

```
// caller (distribute_promises): reserve carved FIRST
reserve_amount = remaining * reserve_ratio
batched_amount = remaining - reserve_amount

// distribute_revenue_split: re-normalize 3-way against batched_total_ratio
batched_total_ratio = disco_ratio + junior_ratio + senior_ratio
disco_share_ratio   = disco_ratio  / batched_total_ratio
disco_amount  = batched * disco_share_ratio
junior_amount = batched * junior_share_ratio
senior_amount = batched - disco_amount - junior_amount   // dust → senior
```

The reserve and the 3-way are computed against DIFFERENT bases. If
`split == (disco=20, junior=20, senior=20, reserve=40)`, given `amount=100`:
- Rust: reserve=40, batched=60, disco=20, junior=20, senior=20.
- Solidity: reserve=40, disco=20, junior=20, senior=20 (matches).

For `split == (10, 20, 30, 40)` given amount=100:
- Rust: reserve=40, batched=60, disco_share=10/60=0.1666, disco=10, junior=20, senior=30.
- Solidity: reserve=40, disco=10, junior=20, senior=30.

These coincide ONLY because the four ratios already sum to 1e18 and
`disco+junior+senior = 1e18 - reserve`. The semantics happen to align under
the sum-to-1 invariant. **Verified equivalent on math** for sum=1e18; the
divergence is conceptual (Rust re-normalizes; port assumes the 4 ratios are
already normalized to `amount`).

**Impact:** Major if any future config-change path accidentally allows
`disco+junior+senior+reserve != 1e18`. The port's `_validateSplit` enforces
the sum invariant at write-time so currently no drift. Risk is documentation
clarity — a reader assuming the Rust three-way pattern will misread the port.

**Recommendation:** Document explicitly in `distribute()` NatSpec that the
port relies on the sum-to-1 invariant; add a runtime assert at the top of
`distribute()` for defense-in-depth.

---

### RDP-3 (Major) — Affiliate-promise + per-asset attribution flows missing

**Rust** has TWO fundamentally distinct revenue flows:

1. **Affiliate promises** (`set_promises` + `distribute_promises`): CDP/auction
   pre-commits per-address amounts (e.g., affiliate fees, points-system
   payouts). On distribute, these are sent via `BankMsg::Send` ALWAYS (no
   window gate, no split). Failures route to `FAILED_DISTRIBUTIONS` for retry.
2. **Bulk split** (the residual after promises): subject to
   `revenue_dispersal_window`, allocated via `revenue_split`, routed to disco
   (`LtvDisco::AddRevenue` with per-asset portion), junior and senior tranches
   of Transmuter (`Transmuter::AddRevenue{junior}` with per-asset portion).

**Solidity** has only the second flow, and even there it doesn't actually
invoke `Transmuter::AddRevenue` — it accumulates internally and computes
`_juniorOut`/`_seniorOut` that are never transferred. The affiliate flow
(`promises`, `failed_distributions`, `retry_failed_distribute`) is absent.

**Per-asset attribution** in Rust drives the fan-out: `ltv_disco_add_revenue_msgs`
walks `PER_ASSET_REVENUE_ATTRIBUTION` and sends one `AddRevenue{asset}` per
asset weighted by `asset_total/total`. The port reads `epochRevenueAccumulation[asset]`
for one asset at a time, which is functionally similar but loses the
proportional weighting across multiple revenue-producing assets that share a
single distribution call.

**Impact:** Major. The integrated protocol depends on affiliate payouts (CDP
referral fees, Auction proceeds-routing) being delivered. The port has no
delivery mechanism. Without `failedDistributions` retry, a single revert can
strand funds permanently.

**Recommendation:** Either
- (a) document that affiliate routing happens elsewhere (CDP directly emits
  affiliate transfers without going through RevenueDistributor) and confirm
  by reading CDP, OR
- (b) add `setPromises`, `distributePromises`, and `failedDistributions[]`
  parity with the Rust flow.

---

### RDP-4 (Major, Intentional) — `refillSeniorClaim` priority before senior credit — VERIFIED

**Spec** (BAD_DEBT_WATERFALL.md §5.2): RevDist calls
`Transmuter.refillSeniorClaim(asset, seniorPortion) → consumed` BEFORE
crediting the senior tranche normally; consumed flows to the haircut ledger,
remainder distributes normally.

**Solidity** (`RevenueDistributor.sol:296-311`):

```solidity
if (seniorPortion > 0) {
    if (address(transmuter) != address(0)) {
        seniorConsumed = transmuter.refillSeniorClaim(asset, seniorPortion);
        ...
    }
}
```

Refill is called BEFORE `routedToDisco`/`routedToLenders` and before
`epochRevenueAccumulation[asset] = 0`. **Ordering matches BAD_DEBT_WATERFALL.md §5.2.**
Defensive truncation `if (seniorConsumed > seniorPortion) seniorConsumed = seniorPortion`
bounds a misbehaving Transmuter. Verified.

**Recommendation:** Confirm Transmuter (Phase D) consumes from the offer via
`safeTransferFrom(msgSender, ...)` not from balance; the contract assumes
this in the line `_seniorOut = seniorPortion - seniorConsumed`. The "senior
remainder" path (`_seniorOut`) is then a dead variable (see RDP-6).

---

### RDP-5 (Major, Intentional) — `WithdrawReserve` removal — VERIFIED

**Rust** (`contract.rs:1113-1155`, `withdraw_reserve`): owner-only, callable
operator-action that sweeps `RESERVE_ACCUMULATION` to a recipient via
`BankMsg::Send`.

**Solidity:** REMOVED. The contract has only `absorbFromReserve(uint256) external onlyCdp`
which burns via `IMintableBurnableERC20(cdt).burn(this, absorbed)` — the
single reserve exit path. The owner-only `withdrawReserve` is intentionally
absent per BAD_DEBT_WATERFALL.md §1.

**Verified.** Reserve has exactly one exit path. The port replaces the
operator action with an auto-cascade entrypoint.

---

### RDP-6 (Major, Drift) — Senior tranche credit is a no-op after refill

**Rust** (`contract.rs:461-465`): senior portion is routed to
`Transmuter::AddRevenue{junior=false}` per asset, via `tranche_add_revenue_msgs`.
Funds physically leave RevDist to the Transmuter.

**Solidity** (`RevenueDistributor.sol:343-344`):

```solidity
uint256 _juniorOut = juniorPortion;
uint256 _seniorOut = seniorPortion - seniorConsumed;
```

`_seniorOut` is computed but **never used to call Transmuter** or to transfer
CDT. It feeds only into `distributedTotal` (the return value, analytics). The
senior tranche of Transmuter never receives the senior share of revenue after
the haircut refill consumes its portion.

**Impact:** Major. Senior tranche stakers in Transmuter get **nothing** when
there is no outstanding haircut claim — the CDT just sits in RevDist.

**Recommendation:** After `seniorConsumed`, if `_seniorOut > 0`, call
`Transmuter.addSeniorRevenue(asset, _seniorOut)` (or equivalent) so the
remainder is routed to the senior tranche. Per BAD_DEBT_WATERFALL.md §5.2:
"The remainder distributes normally to the new-epoch senior tranche."

---

### RDP-7 (Major, Drift) — Junior tranche credit is a no-op

**Rust** (`contract.rs:456-459`): junior portion routed via `tranche_add_revenue_msgs(.., junior=true)`.

**Solidity** (`RevenueDistributor.sol:280, 343`): `juniorPortion` is computed
and assigned to `_juniorOut`, then `_juniorOut` feeds only into
`distributedTotal`. No external call; CDT stays in RevDist.

**Impact:** Major — symmetric to RDP-6 for the junior tranche.

**Recommendation:** Call `Transmuter.addJuniorRevenue(asset, juniorPortion)`
after computing the split, before the epoch zero-out.

---

### RDP-8 (Major, Intentional) — Empty-lender routing — VERIFIED

**Solidity** (`RevenueDistributor.sol:321-337`):

```solidity
uint256 routedToDisco = discoPortion;
uint256 routedToLenders;
if (lendersFor[asset] != 0) {
    routedToDisco = 0;
    routedToLenders = discoPortion;
}
if (routedToDisco > 0) {
    cdt.safeTransfer(address(discoExcessYield), routedToDisco);
    discoExcessYield.addExcessYield(asset, routedToDisco);
}
```

This is the AUTONOMOUS_COLLATERAL.md §5 enhancement #6 routing. When lenders
exist, the share is "reserved for them" (`routedToLenders = discoPortion`)
but the CDT is **never transferred** — it stays in the contract,
`_lenderOut` only feeds analytics. The fan-out to lenders is presumed to
happen by a downstream Lending pool reading `routedToLenders` off-chain.

**Issues:**
1. `lendersFor[asset]` is mutated via `setLendersFor(asset, count)` —
   `onlyGovernance`. The doc says "in the integrated system the Lending pool
   would call this on lender join/exit." This is a temporary placeholder; in
   the integrated system it should be `onlyLendingPool`. Not a port-Rust
   parity issue.
2. When `lendersFor > 0`, the routed-to-lenders CDT physically stays in
   RevDist with no on-chain claim path. If `lendersFor` is then set to 0,
   that CDT becomes part of the next distribute's `epochRevenueAccumulation` —
   no, it does not: the epoch is already zero'd. The CDT is stranded until
   the next `recordRevenue` + `distribute` cycle, at which point the
   stranding compounds. See R-6 (donation/stranded balance) in audit findings.

**Recommendation:** When `lendersFor > 0`, push the CDT into a per-asset
`lenderEscrow[asset]` mapping with an explicit claim API for the Lending
pool. Avoid implicit "left in balance" semantics.

---

### RDP-9 (Major, Drift) — `revenueDispersalWindowS` never enforced

**Rust** (`contract.rs:342-358, 986-1006`): both `distribute_promises` and
`execute_revenue_distribution` gate the split phase on
`current_time >= last_distribution + window_seconds`. The affiliate phase
runs unconditionally; the split phase respects the window.

**Solidity** (`RevenueDistributor.sol:351`): `lastDistributionTime` is
written; `revenueDispersalWindowS` is settable; but `distribute()` never
checks `block.timestamp >= lastDistributionTime + revenueDispersalWindowS`.

**Impact:** Major — the window throttle does nothing. Attackers can call
`distribute` every block to fragment splits, magnifying rounding-down loss
per call. Matches R-8 in findings.

**Recommendation:** Add at the top of `distribute`:

```solidity
if (revenueDispersalWindowS > 0 &&
    block.timestamp < uint256(lastDistributionTime) + revenueDispersalWindowS) {
    revert WindowNotElapsed();
}
```

---

### RDP-10 (Major, Drift) — CEI violation

See R-2 in `RevenueDistributor-findings.md`. The Solidity `distribute()`
makes external calls (Transmuter, Disco) BEFORE clearing
`epochRevenueAccumulation[asset]`. The Rust contract follows a SubMsg-based
flow where the equivalent state mutations are deferred to the reply chain —
not directly comparable to CEI in EVM. The port's pattern is the EVM-native
risk and should be hardened.

---

### RDP-11 (Major, Drift) — Bad-debt-active mode semantics

**Rust** (`contract.rs:471-560`, `try_distribute_bad_debt_mode`): when
`BAD_DEBT_ACTIVE = true`, computes
`fulfill_amount = min(available_balance, basket.pending_bad_debt)`, sends
that CDT to `CDP.FulfillBadDebt`, distributes the remainder via the normal
split. So bad-debt-active is an ACTIVE fulfillment path: CDT actually moves
to CDP to cover the bad debt.

**Solidity** (`RevenueDistributor.sol:268-273`):

```solidity
if (badDebtActive) {
    emit EpochAccumulated(asset, amount);
    return 0;
}
```

The port treats bad-debt-active as an **inhibit-only** flag. No CDT moves,
no fulfillment. The epoch accumulator is left intact (NOT zero'd), so the
next `distribute()` call when `badDebtActive == false` will process the
backlog.

**Impact:** Functional divergence. Either interpretation can be correct
depending on the port's intent; the BAD_DEBT_WATERFALL.md spec suggests the
CDP triggers `absorbFromReserve` directly during the cascade, so the
"distribute" path may not need to mirror the Rust fulfillment — instead the
port relies on the CDP-driven cascade to drain reserve.

**Recommendation:** Document explicitly in NatSpec that
`badDebtActive == true` is an inhibit mode, and that the CDP-driven cascade
(via `absorbFromReserve`) is the bad-debt fulfillment path in the port.
Confirm this is consistent with `Cdp._absorbBadDebt`.

---

### RDP-12 to RDP-18 (Minor) — Omitted Rust paths

| Path | Rust function | Port status |
|---|---|---|
| `keep_raw_cdt` config flag | `contract.rs:1588-1604` | Not modeled |
| `add_non_cdt_revenue` → auction StartAuction | `contract.rs:752-812` | Not present |
| `clear_failed_distributions` + retry | `contract.rs:635-748` | Not present (no failure ledger) |
| `take_revenue_from_basket` (CDP `TakeRevenue` pull) | `contract.rs:931-974` | ~~Not present — port relies on push via `recordRevenue`~~ PORTED 2026-07-12 as `takeRevenueFromBasket()` (see escalated RDP-15 — the "push" this row assumed never existed) |
| `update_dispersal_window` cross-organ propagation to LtvDisco + Lockdrop | `contract.rs:1018-1111` | Local-only setter |
| `PER_ASSET_REVENUE_ATTRIBUTION` weighted fan-out | `contract.rs:817-927` | Replaced by per-asset `distribute(asset)` calls (one asset at a time) |
| `revenue_dispersal_window` units | `contract.rs:88, 343-358` (DAYS) | Port uses SECONDS |

Each is a deliberate simplification, but together they reduce the port's
functional coverage. Most can be lived without if upstream organs handle
their own payouts; the `failed_distributions` retry is the only one whose
absence creates a real loss-of-funds risk.

---

### RDP-19 (Minor, Intentional) — Per-component cap on split — STRICTER

**Rust** (`set_promises` does not check per-component): `RevenueSplit::validate()`
only asserts sum-to-1.

**Solidity** (`_validateSplit:460-479`): each component `≤ MAX_REVDIST_PERCENTAGE = 50e16` (50%), plus sum-to-1. The port is more conservative.

Verified intentional per `quint/lib/access_control.qnt:53`.

---

### RDP-20 (Informational) — Rounding direction matches

Both implementations let SENIOR absorb the dust:
- Rust: `senior_amount = batched_amount - disco_amount - junior_amount`.
- Solidity: `seniorPortion = amount - reservePortion - discoPortion - juniorPortion`.

Senior is the protocol-safest absorber (it's the most senior claim, so
rounding gains here help solvency). Verified consistent.

---

## Conservation check

For an `amount` of CDT passing through `distribute(asset)`:

```
amount  =  reservePortion + discoPortion + juniorPortion + seniorPortion (by math)
        =  reserveAccumulation_delta + routedToDisco + routedToLenders + (juniorPortion stays) + seniorConsumed + (seniorOut stays)
```

So `juniorPortion + (seniorPortion - seniorConsumed)` is STRANDED in the
contract balance each call. Over many epochs this accumulates as orphaned
CDT. R-6 (donation/stranded) compounds with this drift. Critical to address
when Transmuter junior/senior credit hooks are wired in Phase D.

---

## Recommendations summary

| Action | Priority |
|---|---|
| Gate `recordRevenue` + pull CDT via `safeTransferFrom` | Critical (RDP-1 / R-1) |
| Wire `Transmuter.addJunior/SeniorRevenue` calls after refill | Major (RDP-6, RDP-7) |
| Enforce `revenueDispersalWindowS` at top of `distribute` | Major (RDP-9 / R-8) |
| Move epoch zero-out before external calls; add `nonReentrant` | Major (RDP-10 / R-2) |
| Document bad-debt-active inhibit semantics; confirm CDP cascade owns fulfillment | Major (RDP-11) |
| Add `failedDistributions[]` retry path if affiliate payouts ever route here | Minor (RDP-3) |
| Escrow `routedToLenders` per asset with explicit claim API | Minor (RDP-8) |
| Document split sum-to-1 invariant in `distribute` NatSpec | Informational (RDP-2) |
