# Bad Debt Waterfall — Solidity Port

**Scope:** This document is canonical for the Solidity port. It supersedes
`/membrane-core/docs/bad-debt-handling.md` for purposes of porting to
Ethereum L1, but **preserves** the existing `Auction.MBRNSale` mechanic from
`/membrane-core/specs/quint/organs/auction.qnt` (the auction sells Disco's
existing MBRN holdings for CDT — no MBRN is minted, in either Rust or port).

The Rust spec required operator action for reserve absorption (`WithdrawReserve`
+ `FulfillBadDebt` with CDT). The port replaces that with an automatic cascade.
Each step takes what it can; the residual flows to the next. No step mints MBRN.

**PORT DIVERGENCE — revenue stops (no Rust parity):** before each *capital*
step the cascade first drains that tranche's **pending, undistributed epoch
revenue** and burns it against the bad debt. Yield is lost before principal
(strict per-tranche seniority: a tranche loses its yield AND its capital before
the next tranche loses any yield). This turns the 5-step capital cascade into an
8-step interleave. See "Revenue stops" below.

**PORT DIVERGENCE — global largest-first recap (no Rust parity):** whatever
residual survives the cascade becomes a per-`(asset, epoch)` senior haircut
claim (a "hole"). While ANY asset has an open hole, **100% of every asset's
revenue** (all portions, including the founder 1% skim) is routed by
`RevenueDistributor.distribute()` to fill the **largest open hole across all
assets first**, until no hole remains. Normal distribution + founder skim
auto-resume once `totalOutstandingHole == 0`. See "Global recap" below.

---

## NORMATIVE — the `asset` key is a COLLATERAL denom

Every `asset` in this document is the **collateral denom that produced the bad
debt**, never the credit/funds denom (`CDT`) and never the Transmuter's paired
asset (`USDC`). The whole cascade is per-collateral-asset first-loss; only the
step-8b refill socializes across assets, and that is called out as a PORT
DIVERGENCE precisely because it is the single exception.

This is not a stylistic preference — it is the key space of the underlying
state, and passing the wrong denom is silent:

| Step | State keyed by `asset` | Written only under a collateral denom because… |
|---|---|---|
| 2/4/6 | `epochRevenueAccumulation[asset]` | revenue is attributed on repay under the position's collateral denom |
| 3 | `assetTotalMbrn[asset]`, `assetAuction[asset]` | Disco deposits are made per collateral asset |
| 5/7 | `trancheStates[asset][junior]` | `Transmuter.enterVault` gates on `_requireValidCollateralAsset` (`Transmuter.sol:3291-3299`) |

The contract is stated in `contracts/interfaces/IPhaseD.sol:134-136`: the key
"MUST be a registered collateral denom … It is NOT the canonical CDT denom;
CDT is the *funds* token, the asset is the tranche key."

**Failure mode if violated.** Nothing reverts. `absorbFromJunior` /
`absorbFromSenior` clamp `absorbed = min(amount, total_staked)` with no validity
gate, and every step of `_absorbBadDebt` is `try/catch`-wrapped by design (H5,
so one sick organ cannot brick `liquidate()`). A wrong key therefore reads an
empty slot, absorbs **zero**, and is indistinguishable from "there was nothing
to absorb". The entire loss silently falls through to the step-8 haircut — a
hole opened under an asset that has no tranche depositors to ever refill it.

> **Instance (LE-D-16, 2026-08-26).** `LiquidationEngine._step7_claimUpdate`
> routed residual bad debt under `creditDenom` — `bytes32("CDT")` in both deploy
> scripts — so steps 2-7 absorbed zero on EVERY insolvency. A multi-collateral
> position now splits its shortfall across its own denoms weighted by
> `cAssetRatios`, the same weight `_step5_sellWall` uses for per-asset
> provenance. Regression: `test/regression/BadDebtDenomMiskey.t.sol`. Class
> detector: `scripts/check-denom-key-conformance.py`, wired in `foundry.yml`.

---

## Order of absorption

When `CDP.pending_bad_debt[asset]` becomes non-zero, the CDP routes the amount
to a single internal function — `_absorbBadDebt(asset, amount)` — which executes
the cascade in this exact order (★ = revenue stop, PORT DIVERGENCE):

```
                CDP.pending_bad_debt[asset] = X
                              │
                              ▼
        ┌────────────────────────────────────────┐
        │ 1. Reserve  (default reserve_ratio=0%) │
        │    RevenueDistributor.reserveAccum     │
        │    drain min(X, reserve), burn.        │
        └─────────────┬──────────────────────────┘
                      │ residual
                      ▼
        ┌────────────────────────────────────────┐
        │ 2★ Disco revenue stop                  │
        │    burn min(residual, pending×disco%)  │
        └─────────────┬──────────────────────────┘
                      ▼
        ┌────────────────────────────────────────┐
        │ 3. Disco capital (auction, 1:1 parity) │
        │    NO TWAP; deposits slashed on fill.  │
        └─────────────┬──────────────────────────┘
                      ▼
        ┌────────────────────────────────────────┐
        │ 4★ Junior revenue stop                 │
        │    burn min(residual, pending×junior%) │
        └─────────────┬──────────────────────────┘
                      ▼
        ┌────────────────────────────────────────┐
        │ 5. Junior capital slash                │
        └─────────────┬──────────────────────────┘
                      ▼
        ┌────────────────────────────────────────┐
        │ 6★ Senior revenue stop                 │
        │    burn min(residual, pending×senior%) │
        └─────────────┬──────────────────────────┘
                      ▼
        ┌────────────────────────────────────────┐
        │ 7. Senior capital slash                │
        └─────────────┬──────────────────────────┘
                      │ residual (≥ 0) → senior haircut hole
                      ▼
        ┌────────────────────────────────────────┐
        │ 8. Senior haircut claim opened;        │
        │    recapitalized later by the GLOBAL   │
        │    largest-first recap (see below).    │
        └────────────────────────────────────────┘
```

The three revenue-stop caps are snapshotted ONCE from
`epochRevenueAccumulation[asset]` at cascade start (draining disco's share must
not shrink junior's); `Σ caps ≤ pending` because the ratios sum ≤ 1e18. The same
junior+senior stops are applied in the async `handleAuctionShortfall` re-entry
(fresh snapshot; no Disco stop, since Disco capital isn't slashed there).

Steps 1–8 are automatic. Step 3's buyer-driven realization
is asynchronous, but its **absorption capacity** is computed and committed at
cascade time so residual flow to step 3 is not blocked on a buyer arriving.

---

## §0.5 — Revenue stops (steps 2★/4★/6★, PORT DIVERGENCE)

Each revenue stop drains a tranche's pending epoch revenue and burns it against
the bad debt before that tranche's capital is touched, via
`RevenueDistributor.absorbFromPendingRevenue(asset, amount)` (CDP-only; the same
drain-and-burn shape as `absorbFromReserve`, capped by
`epochRevenueAccumulation[asset]` and the live CDT balance).

- **Caps snapshotted once:** at cascade start the CDP reads
  `pending = epochRevenueAccumulation(asset)` and the split ratios, then
  `discoRevCap = pending·disco% / 1e18` (and junior/senior likewise). Draining
  disco's share does not shrink junior's base. `Σ caps ≤ pending`.
- **Strict seniority:** each stop is capped at its own tranche's ratio share, so
  disco capital is slashed before junior's *yield* is touched, and so on. A
  tranche loses yield AND capital before the next tranche loses any yield.
- **Double-hit:** disco and junior therefore forfeit both yield and capital in a
  single event. Intended.
- **Reserve epoch share** (`pending·reserve%`, default 0) is NOT tapped by the
  stops; it distributes normally (or is swept by the global recap if a hole
  remains).
- **Both entry paths:** `_absorbBadDebt` (disco+junior+senior stops) and the
  async `handleAuctionShortfall` (junior+senior stops, fresh snapshot — a later
  tx, so revenue already burned in pass 1 is gone; no double-burn).

---

## §1 — Reserve drain (auto)

The `RevenueDistributor` accumulates a fraction of every revenue epoch into
`reserve_accumulation`, governance-tunable via `reserve_ratio`. On the port,
`absorbFromReserve(amount) → uint256 absorbed` is callable only by the CDP,
drains up to `min(amount, reserve_accumulation)` of CDT, and burns it against
`pending_bad_debt`.

- **Deploy default is `reserve_ratio = 0%`** (split `disco 20 / junior 64 /
  senior 16 / reserve 0` — see `DeployFullSystem.s.sol` /
  `DeployLiquidationCore.s.sol`). With no reserve funded, the cascade begins
  absorbing at step 2 (Disco) in practice. The step remains wired so governance
  can re-fund the reserve later; nothing else in the cascade changes.
- **No per-component cap on the split.** The only constraint is that the four
  ratios sum to `1e18` (`split_sums_to_one`). A single recipient may take up to
  100%. An earlier port build capped each component at 50% via
  `MAX_REVDIST_PERCENTAGE`, but that constant governs the Transmuter's
  `revenue_distributor_fee_percentage` (`transmuter.qnt:1408`), not this split —
  the cap was a port over-restriction and has been removed to match the Rust
  spec (`revenue_distributor.qnt` `split_sums_to_one`, enforced in `init` and
  `UpdateConfig`).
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

When `reservedCdt` is 0 (no MBRN under the asset) no auction is queued, so
nothing is snapshotted and nothing is frozen: the whole `R` flows to step 3.
A freeze is lifted only by the end of its auction, so a freeze with no auction
could never be lifted (register R137, fixed in Q101).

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
- **slashes Disco's deposits** for the asset, **highest LTV slot first**
  (Q83 / defect R57, owner ruling 2026-11-13; Rust `add_bad_debt`,
  `contracts/ltv_disco/src/execute.rs:1789-1807`; SPEC_MAP
  `DI.inv_bad_debt_slashing_order`):

```
remaining = mbrn_paid_out
for slot from highest LTV down, occupied slots only:
    take           = min(remaining, slot.mbrn)
    slot.mbrn     -= take                # the slot's share rate falls
    remaining     -= take
    if slot.mbrn == 0 (or its rate fell below 1e-9): slot.epoch += 1   # wiped
```

Each `(asset, slot)` is its own share pool; a deposit is worth
`vt × slot.mbrn / slot.vt`. Depositor withdrawals AND slot moves are frozen
for the duration, so the slots always hold `snapshot − already sold`.

**SUPERSEDED (was the port design until 2026-11-13):** a per-asset
`deposit_loss_index[asset] += mbrn_paid_out / snapshot`, i.e. a pro-rata
haircut over every depositor of the asset. Two reasons it is gone: (1) it
made a 50 % LTV voter pay for a 90 % vote — stakers were not first-loss for
the LTV they voted; (2) the index was ADDITIVE over a snapshot that was
already post-slash, so every auction after the first slashed more than was
sold and stranded the difference (board task Q4). Whether the loss order
is by slot (this text) or pro-rata is owner decision D-2 in
`docs/Q83-DISCO-LTV-SLOTS-DESIGN.md`.

The auction terminates when EITHER:

- **(a) MBRN supply exhausted:** `mbrn_used == mbrn_allocated`, i.e. every
  slot the allocation reached is emptied (all asset deposits fully slashed
  when the allocation equals the snapshot). The
  asset's `AssetBadDebtAllocation` is removed from `mbrn_sale.asset_allocations`
  with `cdt_fulfilled < cdt_bad_debt` — the gap is the **uncovered carry**
  (§2.3).
- **(b) Bad debt covered:** `cdt_fulfilled == cdt_bad_debt`, i.e. the
  asset's allocation is closed via `remove_alloc_at`. Any unsold MBRN
  (depositor balance not slashed) returns to the pool — depositors keep that
  remainder.

Loss is NOT socialized across the asset's depositors (Q83): the stakers in
the highest LTV slot bear it first, pro-rata WITHIN their slot; a lower slot
is touched only once every higher slot is empty. A staker with a pending
lower-LTV move is still in the higher slot until the move executes.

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
- Slash target: `backing_deposits[asset]`, **highest LTV slot first**, pro-rata within a slot via the slot's share rate (Q83; the per-asset loss index is deleted).
- Cascade reservation at 1:1 parity. Auction fills async at discount.
- At termination, `shortfall = reservedCdt − cdt_fulfilled` flows back into the cascade starting at step 3 (junior → senior → haircut claim).
- No `uncovered_carry`, no inter-event state.

### 2.5 `cdt_minted` retirement timing (owner ruling 2026-07-16)

**Outstanding borrowed principal (`Debt.basket.cdt_minted`) retires at ABSORPTION
time, not at auction recovery.** When a position closes as bad debt, the full
written-off principal is retired from `cdt_minted` synchronously (via
`Cdp → Debt.decreaseOutstanding`) — the reserve/revenue/tranche capital that
absorbs the loss is treated as a *pseudo-repayment* of that principal. The later
`Auction → Debt.burnAgainstBadDebt` is a **pure circulating-supply burn** of the
recovered CDT; it no longer decrements `cdt_minted` (doing so would double-count
against the close-time retirement). This is the single-writer model (T3):
`cdt_minted` is the sole debt counter — `mintBorrow` is the only incrementer,
`decreaseOutstanding` the only decrementer. `Cdp.creditMinted()` is a view over
it, netted of the genesis baseline so it stays POSITION-ONLY (== Rust
`total_all_debt()`); `Debt.positionDebtOutstanding()` exposes the same. The raw
genesis-inclusive `cdt_minted` backs Debt's own `debt_cap` / interest / daily
window. Distinct from the auction's own `cdt_fulfilled / cdt_bad_debt`
allocation accounting in §2.2, which is unchanged.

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

**Global senior tranche (PORT DIVERGENCE, owner ruling 2026-09-27;
`docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md`).** The senior layer of `asset` is the
explicit senior tranche `s` PLUS the global senior tranche's notional exposure
`E = G·w_asset/W` (`G` = global senior stake; `w` = the asset's decaying
RevenueDistributor senior-revenue weight; `E = 0` while the asset is
onboarding). `absorbFromSenior` and the legacy `assignBadDebt` share one
absorber (`_absorbSeniorLayer`):

```
C = s + E
amount ≥ C  →  explicit loses s, global loses E, residual = amount − C
amount < C  →  global loses floor(amount·E/C), explicit loses the rest, residual = 0
```

`absorbed + residual == amount` exactly as before, and with `E == 0` the step
is bit-identical to the pre-2026-09-27 absorber. Senior REVENUE on the asset
(`addRevenue(asset, false, x)`) is split in the same `s : E` ratio.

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

### 5.1b Global-senior residual split

When the global senior tranche had exposure `E > 0`, the residual is split
`s : E` into TWO ordinary claims: `(asset, epoch)` snapshotting the explicit
senior supply, and `(GLOBAL_SENIOR, epoch')` snapshotting the global senior
supply. Both enter `totalOutstandingHole` and heal through the global
largest-first recap below; `claimRefill(GLOBAL_SENIOR)` pays global-senior
holders-of-record, with the §5.3 new-entrant exclusion applied through the
same `seniorJoinedAtEpoch` stamp. Conservation holds per event:
`juniorLoss + explicitSeniorLoss + globalSeniorLoss + residual == amount`.

**Refill snapshot integrity (fixed 2026-09-27).** A holder's share of a
haircut is pinned to their balance at the haircut. Snapshots are taken lazily,
so every senior share MINT (`enterVault`, `requestTrancheUpdate` add leg) first
materializes the holder's pending snapshots, and each epoch's total payout is
clamped to what that epoch consumed. Before the fix a top-up after a haircut
was counted in the refill.

### 5.2 Refill priority — GLOBAL largest-first recap (PORT DIVERGENCE)

The port does NOT refill per-asset from the senior portion only. Instead,
`RevenueDistributor.distribute(asset)` gates on the protocol-wide
`Transmuter.totalOutstandingHole()`:

- **While any hole is open**, 100% of this asset's epoch revenue — computed as
  the full `gross` amount BEFORE the founder 1% skim and BEFORE the four-way
  split — is offered to `Transmuter.refillLargestFirst(amount) → consumed`. The
  Transmuter fills the **largest open `outstandingClaim` across ALL assets**
  first, then the next largest, bounded by `MAX_RECAP_CLAIMS_PER_CALL` per call
  (remainder heals on the next `distribute()`). `consumed` is escrowed in
  `seniorRefillEscrow`; each fill credits that claim's own seniors-of-record
  snapshot (the `claimRefill` payout math is order-agnostic:
  `consumedSoFar = initialResidual − outstandingClaim`).
- **Cross-asset + cross-tranche socialization is intentional:** asset A's
  revenue (its junior/disco/senior/founder shares alike) can heal asset B's
  senior hole. The protocol heals before anyone is paid — the founder earns 0
  and normal tranche credits are skipped while any hole is open.
- **Auto-resume:** when `totalOutstandingHole == 0`, `refillLargestFirst`
  returns `consumed == 0`, the founder skim runs on the (full) amount, and the
  normal four-way split proceeds. No gate flag; the counter IS the gate.
- Per-user accumulator: `claimRefilled[user] += consumed * shareAtSnapshot[user] / snapshotShares`, claimable via `claimRefill(user, asset)` (pays CDT from the Transmuter escrow).
- The legacy per-asset `refillSeniorClaim(asset, seniorPortion)` (FIFO, oldest-first) remains for the held-ledger flush path (`_flushTransmuterAsset`) and also keeps `totalOutstandingHole` in sync.

**Recap cadence:** the dispersal window is a single GLOBAL timestamp
(`REVENUE_DISPERSAL_WINDOW_S = 7 days`), so recap fills at most weekly. A hole
can persist up to a window between fills. A window-bypassing `recapitalizeHole()`
entrypoint is a possible follow-up (not in v1).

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
| Disco backing & user deposits | Slot totals slashed highest-LTV-first at `add_bad_debt` (`execute.rs:1789-1807`). (This row said "untouched on bad debt" until 2026-11-13; that was wrong against the committed Rust.) | **Slashed highest-LTV-slot-first** when the auction fills (Q83 / R57). The fill, not `add_bad_debt`, is where the port slashes. |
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

- `specs/quint/solidity_lift/bad_debt_waterfall.qnt` — **PRESENT** (435 lines).
  Note its boundary: the model starts at `TriggerCascade(asset, …)` and keys
  every absorber off that same `asset` that `SeedJunior`/`SeedSenior`/
  `SeedPendingRevenue` seeded. It therefore proves the cascade is correct
  *given* the right denom, and **cannot** catch a caller that supplies the
  wrong one — which is exactly where LE-D-16 lived. Extending the lift to
  model the LiquidationEngine's denom selection is open work (L6).
- `contracts/RevenueDistributor.sol` — **IMPLEMENTED** (`absorbFromReserve`,
  `absorbFromPendingRevenue`, global largest-first recap in `distribute()`)
- `contracts/LtvDisco.sol` — **IMPLEMENTED** (`queueAuction` :1483, hard-cap
  dual bound in `sendMBRNForSale`)
- `contracts/Transmuter.sol` — **IMPLEMENTED** (`absorbFromJunior` :810,
  `absorbFromSenior` :848, legacy `assignBadDebt` :914)
- `contracts/Auction.sol` — **IMPLEMENTED** (MBRNSale path preserved per Rust spec)
- `contracts/Cdp.sol` — **IMPLEMENTED** (`_absorbBadDebt` router :2682,
  `handleAuctionShortfall` re-entry)

> **Status-block correction 2026-08-26.** Every contract row above read
> "(Phase C/D; pending)" while the code had been implemented for months. That
> staleness is not cosmetic: it invites a reader to assume the waterfall is
> unbuilt and therefore untested, which is part of how LE-D-16 (see the
> normative denom section above) survived. Rows now state what is actually in
> the tree; re-verify with the cited line numbers before trusting them again.
