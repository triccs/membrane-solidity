# Bad Debt Waterfall — Solidity Port

**Scope:** This document is canonical for the Solidity port. It supersedes
`/membrane-core/docs/bad-debt-handling.md` for purposes of porting to
Ethereum L1, but **preserves** the existing `Auction.MBRNSale` mechanic from
`/membrane-core/specs/quint/organs/auction.qnt` (the auction sells Disco's
existing MBRN holdings for CDT — no MBRN is minted, in either Rust or port).

The Rust spec required operator action for reserve absorption (`WithdrawReserve`
+ `FulfillBadDebt` with CDT). The port replaces that with an automatic cascade
through five steps. Each step takes what it can; the residual flows to the
next. No step mints MBRN.

---

## Order of absorption

When `CDP.pending_bad_debt[asset]` becomes non-zero, the CDP routes the amount
to a single internal function — call it `_absorbBadDebt(asset, amount)` — which
executes the cascade in this exact order.

```
                CDP.pending_bad_debt[asset] = X
                              │
                              ▼
        ┌────────────────────────────────────────┐
        │ 1. Reserve                             │
        │    RevenueDistributor.reserve_accum    │
        │    Drain min(X, reserve) of CDT,       │
        │    burn against bad debt.              │
        └─────────────┬──────────────────────────┘
                      │ residual
                      ▼
        ┌────────────────────────────────────────┐
        │ 2. Disco (auction, depositor-funded)   │
        │    Auction sells MBRN sourced from     │
        │    Disco's deposits at the discount    │
        │    curve. NO TWAP. Reservation =       │
        │    min(residual, mbrn_under_asset) at  │
        │    1:1 parity. Auction terminates when │
        │    MBRN exhausted OR bad debt covered. │
        │    Deposits slashed pro-rata via loss  │
        │    index on each fill.                 │
        └─────────────┬──────────────────────────┘
                      │ residual
                      ▼
        ┌────────────────────────────────────────┐
        │ 3. Junior transmuter                   │
        │    Transmuter.tranche_states[          │
        │      (asset, junior=true)]             │
        │    total_staked decreases (slash).     │
        └─────────────┬──────────────────────────┘
                      │ residual
                      ▼
        ┌────────────────────────────────────────┐
        │ 4. Senior transmuter                   │
        │    Transmuter.tranche_states[          │
        │      (asset, junior=false)]            │
        │    total_staked decreases (slash).     │
        └─────────────┬──────────────────────────┘
                      │ residual (≥ 0) → senior haircut claim
                      ▼
        ┌────────────────────────────────────────┐
        │ 5. Revenue distribution                │
        │    Future senior-bound revenue routes  │
        │    first to refilling the haircut      │
        │    claim, paid pro-rata to the         │
        │    snapshot of seniors-of-record at    │
        │    the haircut moment. New entrants    │
        │    excluded by construction.           │
        └────────────────────────────────────────┘
```

Steps 1, 3, 4, and 5 are fully automatic. Step 2's buyer-driven realization
is asynchronous, but its **absorption capacity** is computed and committed at
cascade time so residual flow to step 3 is not blocked on a buyer arriving.

---

## §1 — Reserve drain (auto)

The `RevenueDistributor` accumulates a fraction of every revenue epoch into
`reserve_accumulation` (Rust default 4%, governance-tunable; the split formula
is unchanged). On the port, `absorbFromReserve(amount) → uint256 absorbed` is
callable only by the CDP, drains up to `min(amount, reserve_accumulation)` of
CDT, and burns it against `pending_bad_debt`.

- The Rust `WithdrawReserve` operator action is **removed** in the port.
  Reserve has exactly one exit path: bad-debt absorption.
- Conservation: every CDT drained burns 1:1 against `CDP.pending_bad_debt`.

---

## §2 — Disco auction (per Rust mechanism, depositor-funded, discount-driven)

If reserve cannot cover the residual, Disco's deposits are auctioned via
`Auction.StartMBRNSale` → buyer pays CDT → `Auction.FulfillBadDebt` →
`Disco.SendMBRNForSale`. The auction mechanism follows the existing Rust
spec (`quint/organs/auction.qnt:266–394` and `quint/organs/ltv_disco.qnt:787–824`)
— same buyer pays CDT / receives MBRN flow, same recursive-purchase bound
(`MAX_BUY_RECURSION_DEPTH = 3`), same auctioneer config (`initial_discount`,
`discount_increase`, `discount_increase_timeframe_s`).

**No TWAP.** The auction is driven solely by its discount curve: starting at
`initial_discount`, increasing by `discount_increase` every
`discount_increase_timeframe_s` until either Disco's MBRN-under-the-asset is
exhausted or the asset's `cdt_bad_debt` allocation is fully fulfilled. The
discount IS the price signal; there is no oracle dependency in step 2.

**No MBRN minting** — the MBRN sold to buyers is sourced from Disco's
deposit pool: `backing_deposits[asset]` and `user_deposits[asset]`. When the
auction fills, those deposits are **slashed** to fund the MBRN that flows to
the buyer. This is a port-only divergence from the Rust spec, which left
deposits untouched and treated Disco's MBRN holdings as a separate untracked
treasury.

### 2.1 Cascade-time queue, reservation, and per-asset freeze

When the CDP cascade reaches step 2 with residual `R`, it calls
`LtvDisco.queueAuction(asset, R) → reservedCdt`:

```
mbrn_under_asset_snapshot[asset] = sum(backing_deposits[asset])
                                 + sum(user_deposits[asset])
                                   --- denominated in MBRN units ---

reservedCdt = min(R, mbrn_under_asset_snapshot[asset])
              --- 1 MBRN ⇔ 1 CDT at parity for cascade-flow accounting ---
```

Disco then:

1. snapshots `mbrn_under_asset_snapshot[asset]` and stores it for the auction's lifetime,
2. **freezes `backing_deposits[asset]` and `user_deposits[asset]` against withdrawals**
   for the duration of the auction (other assets remain liquid),
3. queues `Auction.StartMBRNSale(asset, reservedCdt, mbrn_allocated = reservedCdt)`,
4. flows `R − reservedCdt` to step 3 immediately.

Junior and senior tranches absorb only what Disco could not reserve.

The per-asset freeze is what makes the **hard-cap invariant** enforceable:
`mbrn_used[asset] ≤ mbrn_allocated[asset] ≤ mbrn_under_asset_snapshot[asset]`
for the entire auction. Without the freeze, a withdrawer could front-run the
auction and remove deposits the auction was already counting on.

The `1 MBRN ⇔ 1 CDT` parity used here is a cascade-flow assumption, not a
market price. The auction will recover less than `reservedCdt` because it
sells MBRN at a discount; the gap is the auction's discount cost, accounted
for in §2.3.

### 2.2 Auction termination and depositor slash

The auction fills asynchronously. Each `BuySuppliedMBRN`:

- transfers buyer CDT into the auction (burned via the existing
  `FulfillBadDebt` path against the asset's `AssetBadDebtAllocation`,
  reducing `cdt_fulfilled` toward `cdt_bad_debt`),
- transfers MBRN to the buyer at the **current discount**,
- **enforces the hard-cap invariant** `mbrn_used + M ≤ mbrn_allocated` (which
  by construction is `≤ mbrn_under_asset_snapshot[asset]`); reverts otherwise,
- **slashes Disco's deposits** for the asset:

```
slash_index_delta          = mbrn_paid_out / mbrn_under_asset_snapshot[asset]
deposit_loss_index[asset] += slash_index_delta
```

The `slash_index_delta` denominator is the snapshotted capacity from §2.1,
not the live deposits — depositor withdrawals are frozen for the duration so
the live total can only equal the snapshot minus what the auction has
already slashed (i.e., `live = snapshot × (1 − loss_index)`).

`deposit_loss_index[asset]` is a per-asset accumulator (denominated in
MBRN-units / MBRN-units → unitless ratio). Per-user effective deposit
balances are computed as `raw_balance × (1 − deposit_loss_index[asset])`, or
equivalently a share-rate decrement.

The auction terminates when EITHER:

- **(a) MBRN supply exhausted:** `mbrn_used == mbrn_allocated`, i.e.
  `deposit_loss_index[asset] == 1.0` (all asset deposits fully slashed). The
  asset's `AssetBadDebtAllocation` is removed from `mbrn_sale.asset_allocations`
  with `cdt_fulfilled < cdt_bad_debt` — the gap is the **uncovered carry**
  (§2.3).
- **(b) Bad debt covered:** `cdt_fulfilled == cdt_bad_debt`, i.e. the
  asset's allocation is closed via `remove_alloc_at`. Any unsold MBRN
  (depositor balance not slashed) returns to the pool — depositors keep that
  remainder.

Loss is socialized across all depositors of the asset: every depositor
bears a pro-rata haircut proportional to MBRN paid out before termination.

### 2.3 Auction shortfall — synchronous flow-down at termination

When the auction terminates (case (a) of §2.2), the discount cost manifests as
a `shortfall`:

```
shortfall = reservedCdt − cdt_fulfilled
```

Conceptually: Disco reserved CDT-equivalent at 1:1 parity, but the auction
sold its MBRN at a discount, so cdt_fulfilled is strictly less than
reservedCdt by the integrated discount cost.

**The shortfall flows back into the cascade at termination time**, starting
at step 3:

```
remaining = shortfall

// Step 3 — Junior tranche
slash_j     = min(remaining, junior.total_staked)
junior.total_staked -= slash_j
remaining  -= slash_j

// Step 4 — Senior tranche
slash_s     = min(remaining, senior.total_staked)
senior.total_staked -= slash_s
remaining  -= slash_s

// Step 5 — Senior haircut claim
senior_haircut_claim[asset] += remaining
```

This may slash junior/senior a SECOND time, on top of what they absorbed at
cascade time. Both slashes are part of the same bad-debt event's settlement.

**No `uncovered_carry`. No inter-event coupling.** Each bad-debt event
self-settles within its own auction-termination horizon. The next event
starts with a clean slate (apart from any senior haircut claim already
accruing in step 5's ledger).

### 2.4 Mechanism summary

- Auction asset: MBRN (per Rust spec).
- Auction price signal: discount curve only — no TWAP, no oracle.
- Termination: MBRN-under-asset exhausted OR bad debt covered.
- MBRN funding source: Disco's per-asset deposit pool (port-only).
- **Hard cap:** `mbrn_used[asset] ≤ mbrn_allocated[asset] ≤ mbrn_under_asset_snapshot[asset]` always. Enforced by per-asset withdrawal freeze for the auction's lifetime + per-fill check on `BuySuppliedMBRN`.
- Slash target: `backing_deposits[asset]` and `user_deposits[asset]`, pro-rata via the loss index.
- Cascade reservation at 1:1 parity. Auction fills async at discount.
- At termination, `shortfall = reservedCdt − cdt_fulfilled` flows back into the cascade starting at step 3 (junior → senior → haircut claim).
- No `uncovered_carry`, no inter-event state.

---

## §3 — Junior tranche slash (auto)

If Disco's auction capacity cannot cover the residual, the Transmuter's junior
tranche for this asset takes the next layer.

- `absorbFromJunior(asset, amount) → absorbed`, callable only by CDP, reduces
  `tranche_states[(asset, true)].total_staked` by `min(amount, total_staked)`.
- `vault_token_supply` is unchanged — share count stays constant, per-share
  base value drops. Same slash mechanic as Rust's `AssignBadDebt`, applied
  automatically and asset-scoped.
- Conservation: amount slashed burns 1:1 against `pending_bad_debt`.

---

## §4 — Senior tranche slash (auto)

Same mechanic as junior, applied to `(asset, junior=false)`. If
`amount > senior.total_staked`, the senior tranche is fully drained and the
residual passes to step 5 as a haircut claim.

`absorbFromSenior(asset, amount) → (absorbed, residual)`. The residual is
**not zero-summed** — it is recorded as a per-asset claim against future
senior revenue.

---

## §5 — Revenue distribution (senior haircut refill)

If `amount` exceeds steps 1–4 combined, the residual becomes a senior haircut
claim. The `RevenueDistributor` is responsible for refilling the claim from
future revenue with the fairness rule that pre-haircut depositors are repaid,
not new entrants.

### 5.1 Snapshot at haircut

When step 4 records a non-zero residual, the Transmuter's senior absorber
takes a snapshot:

```
struct SeniorHaircut {
    uint256 epochId;            // monotonic per-asset haircut counter
    bytes32 asset;
    uint256 outstandingClaim;   // initial residual amount (in CDT)
    uint256 snapshotShares;     // sum of senior shares for asset at T
    mapping(address => uint256) shareAtSnapshot;  // per-user senior share at T
}
```

The snapshot is read from the senior tranche's user-vault-token map
immediately before the slash that drains it (or via a Merkle root of that
map, depending on per-asset depositor count and gas analysis at port time).

A new `epochId` is bumped against the asset; subsequent senior deposits enter
`epochId + 1` and do not appear in `shareAtSnapshot`.

### 5.2 Refill priority

`RevenueDistributor.distribute()` for the asset computes the senior portion
of revenue per the configured `revenue_split`. Before crediting the new-epoch
senior tranche normally, it calls
`Transmuter.refillSeniorClaim(asset, seniorPortion) → consumed`:

- `consumed = min(seniorPortion, outstandingClaim)`.
- The remainder distributes normally to the new-epoch senior tranche.
- Per-user accumulator: `claimRefilled[user] += consumed * shareAtSnapshot[user] / snapshotShares`. This is claimable via `claimRefill(user, asset)` and pays out CDT from RevenueDistributor.
- When `outstandingClaim` reaches zero, the haircut is closed; new-epoch seniors begin earning the asset's senior revenue normally.

### 5.3 New-entrant exclusion

The fairness property: depositors who join the senior tranche AFTER the
haircut do NOT share in the refill.

- New entrants live in `epochId + 1`; they have no entry in
  `shareAtSnapshot` (their address maps to zero).
- Their pro-rata share of any refill consumption is therefore zero.
- They earn no asset-scoped senior revenue until `outstandingClaim` reaches
  zero. The priority gate ensures all senior-bound revenue refills the
  pre-haircut claim first.

### 5.4 Stacking haircuts

If a second haircut occurs while a prior claim is still outstanding, a new
snapshot is taken at the new T, and refill priority follows FIFO across
outstanding claims (oldest first). Snapshots are immutable once recorded —
withdrawing senior shares does not retroactively reduce a user's snapshot
share, but the user's withdrawn shares no longer earn the new-epoch revenue
either.

---

## Conservation invariant

Across the lifetime of a single CDP `pending_bad_debt[asset]` event,
counting both T=0 cascade absorption and T=K auction-termination shortfall:

```
amount_recorded_at_T0
  ==
    reserve_drained
  + disco_cdt_fulfilled                  (actual CDT recovered by auction fills)
  + junior_slashed_total                 (cascade-time + termination-time slashes)
  + senior_slashed_total                 (cascade-time + termination-time slashes)
  + senior_haircut_claim                 (residual after both phases)
```

For every Disco auction fill of MBRN amount `M` at the current discount `d`:

```
buyer_cdt_paid                  == M * (1 − d)
disco_deposit_mbrn_slashed      == M
deposit_loss_index[asset]_delta == M / mbrn_under_asset_snapshot[asset]
```

Hard cap, enforced at every fill and as a runtime invariant:

```
mbrn_used[asset]
  ≤ mbrn_allocated[asset]
  ≤ mbrn_under_asset_snapshot[asset]              (cascade-time deposit total)

deposit_loss_index[asset]   ≤ 1.0                  (saturates when fully slashed)
```

For every senior-bound revenue cycle `i = 1, 2, …`:

```
senior_haircut_claim(i)
  ==
    senior_haircut_claim(i-1)
  − senior_revenue_routed_to_refill(i)
```

There is no `uncovered_carry`, no inter-event coupling.

For all subsequent revenue cycles `i = 1, 2, …`:

```
senior_outstanding_claim(i)
  ==
    senior_outstanding_claim(i-1)
  − senior_revenue_routed_to_refill(i)
```

These three equalities are encoded in
`quint/solidity_lift/bad_debt_waterfall.qnt` as
`inv_bad_debt_conservation`, `inv_disco_auction_eventually_fills_or_carries`,
and `inv_haircut_refill_monotonic`. The Solidity port enforces them at runtime
via the `_assertRateAssurance()` hook in `RevenueDistributor`, `Transmuter`,
`LtvDisco`, and `Cdp` — those are the contracts under the rate-assurance-only
runtime invariant model.

---

## What this changes vs the Rust spec

| Subject | Rust / Quint baseline | Solidity port |
|---|---|---|
| Reserve absorption | Operator calls `WithdrawReserve` then `FulfillBadDebt` with CDT | Auto, CDP-callable `absorbFromReserve(amount)`. `WithdrawReserve` removed. |
| Disco MBRN auction | Disco's MBRN sold at discount via `StartMBRNSale` → `BuySuppliedMBRN` → `SendMBRNForSale`; MBRN treasury source untracked | **Mechanism preserved** per spec; **MBRN funded by Disco deposits** in the port. Auction termination: MBRN-under-asset exhausted OR bad-debt covered. No TWAP — discount curve is the sole price signal. Cascade-time reservation at 1:1 parity; auction-termination shortfall flows back into cascade at step 3 (junior → senior → haircut claim). No inter-event carry. |
| Disco backing & user deposits | Untouched on bad debt | **Slashed pro-rata** via `deposit_loss_index[asset]` when the auction fills. Loss socialized across all depositors of the asset. |
| Tranche absorption | `Transmuter.AssignBadDebt` called by CDP routes (non-cascading) | Cascading: junior slashed, then senior slashed, in one waterfall call. |
| Residual coverage | Auction continues until residual fulfilled (or auction expires, leaving stale state) | Residual after senior slash becomes a snapshot-based haircut claim, refilled by future revenue. |
| Operator role in absorption | Required (manual reserve sweep) | None. CDP triggers the entire cascade. |
| Senior fairness across haircuts | Implicit (no haircut mechanic; auction was the residual sink) | Explicit: snapshot ledger preserves first-loss seniority of pre-haircut depositors. |
| MBRN minting in absorption | None (the auction sells Disco's existing holdings) | None — same as Rust. |

---

## Implementation pointers (for Phase C / D)

- **`contracts/RevenueDistributor.sol`:** add external `absorbFromReserve(amount) → absorbed`, callable only by CDP. Remove `withdrawReserve`. In `distribute()`, before crediting senior tranche revenue normally, call `transmuter.refillSeniorClaim(asset, seniorPortion)` and route the consumed portion to the haircut claim ledger.
- **`contracts/LtvDisco.sol`:** add external `queueAuction(asset, residual) → reservedCdt`, callable only by CDP. Snapshots `mbrn_under_asset_snapshot[asset]`; computes `reservedCdt = min(residual, mbrn_under_asset_snapshot[asset])` at 1:1 parity; **freezes withdrawals from `backing_deposits[asset]` and `user_deposits[asset]` for the auction's lifetime** (per-asset; other assets liquid); queues `StartMBRNSale(asset, reservedCdt, mbrn_allocated = reservedCdt)`. Add internal `_applyDepositSlash(asset, mbrn_paid_out)` called from `SendMBRNForSale`: requires `mbrn_used + mbrn_paid_out ≤ mbrn_allocated` (revert otherwise — hard-cap invariant); increments `deposit_loss_index[asset]` by `mbrn_paid_out / mbrn_under_asset_snapshot[asset]` (always ≤ 1.0). View functions for `backing_deposits` and `user_deposits` return `raw_balance × (1 − deposit_loss_index[asset])`. On auction termination (`mbrn_used == mbrn_allocated` OR `cdt_fulfilled == cdt_bad_debt`), lift the per-asset freeze and call `Cdp.handleAuctionShortfall(asset, shortfall)` where `shortfall = reservedCdt − cdt_fulfilled`. **No TWAP, no oracle dependency. No `uncovered_carry`.**
- **`contracts/Transmuter.sol`:** add external `absorbFromJunior(asset, amount) → absorbed` and `absorbFromSenior(asset, amount) → (absorbed, residual)`, callable only by CDP. The senior absorber records the haircut claim (snapshot + epoch bump) when residual > 0. Add `refillSeniorClaim(asset, amount) → consumed`, callable only by RevenueDistributor.
- **`contracts/Auction.sol`:** **keep** the `MBRNSale` storage, `StartMBRNSale`, `FulfillBadDebt`, `BuySuppliedMBRN` per the existing spec. Recursive purchase bounded by `MAX_BUY_RECURSION_DEPTH = 3`. (The doc previously stated this path was dropped; that was incorrect.)
- **`contracts/Cdp.sol`:** internal `_absorbBadDebt(asset, amount)` calls the five external absorbers in order, threading the residual. Plus external `handleAuctionShortfall(asset, shortfall)` callable only by `LtvDisco`, which re-enters the cascade at step 3 with the shortfall as residual.

The conservation invariants are wired into each contract's
`_assertRateAssurance()` via the matching `*Invariants` library predicate.

---

## Status

Confirmed by stakeholder 2026-05-07. Encoded in:

- `quint/solidity_lift/bad_debt_waterfall.qnt` (Phase A.5; pending)
- `contracts/RevenueDistributor.sol` (Phase C; pending)
- `contracts/LtvDisco.sol` (Phase D; pending)
- `contracts/Transmuter.sol` (Phase D; pending)
- `contracts/Auction.sol` (Phase C; pending — preserve MBRNSale path per Rust spec)
- `contracts/Cdp.sol` (Phase D; pending — `_absorbBadDebt` router)
