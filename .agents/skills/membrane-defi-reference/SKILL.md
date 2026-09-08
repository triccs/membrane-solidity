---
name: membrane-defi-reference
description: >-
  The DeFi mechanism-design theory pack a mid-level engineer lacks, AS APPLIED
  in membrane-solidity — not a textbook. Load this when you need to understand
  WHY a mechanism is built the way it is before you touch it: CDP collateral
  ratio / LTV vs liquidation threshold / per-position fixed-rate interest
  segments; Liquity-style product/sum (P,S) pool math and SCALE_FACTOR
  scale-rot; junior/senior tranche waterfall, senior-haircut refill and the
  adverse-selection new-entrant exclusion; the PSM (1:1 transmute, tranche
  capital as swap inventory, deposit-gating vs reserving); the pegged→floating
  sovereign-currency transition (RAI-style redemption price, CapController PD
  control, CreditPriceController asymmetric bands, the 30% external-ratio gate);
  oracle theory (UniV3 TWAP, harmonic-mean liquidity, TWAL circular buffer,
  medianization + the proven no-op ±4% clamp, circuit breakers); quadratic /
  capital-at-risk voting math; and 1e18 fixed-point + mulDiv floor-rounding
  discipline. Trigger phrases: "how does the tranche waterfall work", "why is
  interest split into segments", "what is the redemption price / band / float",
  "why is the oracle clamp a no-op", "P and S snapshots", "how does CDT float
  off the peg", "what does mulRatio round", "capital-at-risk vote weight".
  Every formula is tied to the implementing function.
---

# Membrane DeFi Reference — mechanism theory, as applied here

You are competent with Solidity, Foundry, and git. You have **zero** Membrane
context. This skill teaches the DeFi/monetary/oracle/control theory that the
membrane-solidity port implements, and ties every formula to the exact function
that implements it, so you can reason about a change before you make it.

**When NOT to use this skill:** if your question is about *how organs are wired
together* (which contract calls which, auth graph, cross-organ interfaces,
invariant catalog) → use **membrane-architecture-contract**. If it is about
*translating a Rust/CosmWasm behavior into Solidity* or parity discipline →
**membrane-port-semantics**. If it is about *authoring the Lean/Quint/Certora
proofs* of these formulas → **membrane-proof-and-analysis-toolkit** and the
repo-local **formal-verification** skill. If it is about *the peg→float end-state
as an open research problem* (not the mechanics) → **membrane-research-frontier**.
This skill is the theory layer only.

## 0. Orientation — the terms you need once

Define-once glossary. Every term below is used throughout the repo.

| Term | Meaning here |
|---|---|
| **CDT** | The protocol's credit/stable token. Minted against collateral in `Cdp.sol` via `Debt.sol` (sole minter). Starts pegged to $1; the ambition is for it to float (see §5). |
| **MBRN** | The governance / capital-at-risk / emission token. Staked in LtvDisco slots and Transmuter tranches; absorbs losses. |
| **Decimal / 1e18** | The protocol's fixed-point scale. `DECIMAL_FRACTIONAL = 1e18` (`contracts/lib/Constants.sol`, `contracts/lib/Math.sol`). `1e18` = 100% = 1.0. Mirrors CosmWasm-std `Decimal`. |
| **Disco / LtvDisco** | `LtvDisco.sol` — depositor-funded MBRN discount-vault + oracle-route voting + revenue distribution. Absorbs slot-level liquidation shortfall (first loss after reserve). |
| **Tranche** | A junior or senior capital layer inside `Transmuter.sol` that both provides PSM swap inventory AND absorbs CDT-depeg / bad-debt loss. |
| **Basket** | The system-wide CDT debt ledger state in `Debt.sol` (`cdt_minted`, `pending_revenue`, `debt_cap`, `base_interest_rate`, `circuit_breaker`). |
| **Epoch / haircut epoch** | A monotonic per-asset counter marking a loss event; used to freeze who-is-owed snapshots (see §3). |

All numbers/anchors below verified against the working tree **as of 2026-07-08**
(repo is dirty — see "## Provenance and maintenance"). Prefer the cited
**function/constant names** over line numbers; the line numbers drift.

---

## 1. CDP fundamentals — as implemented in `Cdp.sol` / `contracts/lib/`

A **CDP** (collateralized debt position) lets a user lock collateral and mint
CDT against it. Two ratios govern it — do not conflate them:

- **LTV (loan-to-value)** = debt / collateral-value. A *live* measurement.
- **Max LTV / liquidation threshold** = the ceiling LTV a position may reach
  before it is liquidatable. A *parameter* (per-asset), here computed
  dynamically from Disco votes: `Collateral.currentMaxLTV(asset)` reads
  `IDiscoOracle.queryAverageLTV`, falling back to `temp_ltv` when
  `discoOracle == address(0)`. A position is solvent while `LTV ≤ maxLTV`.

The "collateral ratio" you may know from MakerDAO is just `1 / LTV`; this repo
speaks in LTV throughout.

### 1.1 Interest accrual — the per-position fixed-rate segment model

This is the single most non-obvious part of the CDP. Membrane does **not** carry
one interest rate per position. A position holds up to
`MAX_RATE_SEGMENTS_PER_POSITION = 64` (`Cdp.sol`, constant of that name) rate
**segments**. Each segment is either:

- a **variable** segment (`FixedRate.end.endTime == 0` sentinel — see
  `CdpFixedRate.emptyFixedRate()`), which accrues via the normal per-position
  variable index, or
- a **fixed** segment: a slice of the debt locked at a fixed annualized rate
  until a fixed end time.

Why segments: a borrower can lock part of their debt at a fixed rate for 1/3/6
months while the rest floats, and can layer multiple fixed tranches. `Cdp`
reverts with `TooManyRateSegments` once a split would exceed 64 segments — this
is the gas/DoS bound on the walk over segments.

**The fixed-rate formulas** live in `contracts/lib/CdpFixedRate.sol` (a pure
library ported from `membrane-core .../cdp/src/rates.rs`):

| Concept | Function | Formula / value |
|---|---|---|
| Accrue a fixed segment | `calculateFixedRateAccrual(amount, rate, elapsed)` | `amount × rate × elapsed / SECONDS_PER_YEAR`, floor-rounded (delegates to `MembraneMath.accrueInterest`). Returns 0 if any input is 0. |
| Set a fixed rate | `recalculateFixedRate(caps, durationMonths, collateralWeightedRate, now)` | `newRate = multiplier × collateralWeightedRate` (floor), clamped to `MAX_INTEREST_RATE_BPS`; `newEndTime = now + months × SECONDS_PER_MONTH`. |
| Duration multipliers | `MULTIPLIER_1M/3M/6M` | `1.1e18 / 1.3e18 / 1.7e18` — a longer lock costs a higher multiple of the variable rate. |
| `SECONDS_PER_MONTH` | constant | `2_592_000` (30 days). |

**Ground-truth divergence to know** (`CdpFixedRate.sol`, `DEFAULT_TOTAL_FIXED_RATE_CAP`):
the Solidity port uses a **single aggregate 20% (`20e16`) fixed-rate pool cap
across all three buckets and both pools**, where the Rust source uses per-bucket
100% caps. This is a deliberate, user-locked divergence — do not "fix" it toward
Rust. (Parity policy: **membrane-port-semantics**.)

### 1.2 The interest formula and its rounding proof

`MembraneMath.accrueInterest(principal, ratePerYear, elapsed)` in
`contracts/lib/Math.sol` computes simple (not compounding) interest:

```
interest = floor( principal · ratePerYear · elapsed / (1e18 · SECONDS_PER_YEAR) )
```

via a single OZ `mulDiv` with the combined denominator `1e18 · 31_536_000`.
The floor is load-bearing: the Lean theorem `InterestAccrual.accrued_additive`
proves the accrual is **sub-additive over disjoint intervals** —
`accrue(p,r,a) + accrue(p,r,b) ≤ accrue(p,r,a+b)`. Consequence: **splitting an
accrual into pieces never over-charges the borrower** (the protocol eats the
per-piece rounding dust, never the user). This is the rounding-direction
discipline of §8 applied to interest.

### 1.3 Bad debt and partial liquidation

- **Bad debt** = the residual debt of a position whose collateral, fully
  liquidated, could not cover its debt. It is *created* at liquidation time and
  routed out of the position ledger into the tranche waterfall (§3). In
  `Debt.sol`, only the `auctionContract` may call `burnAgainstBadDebt`
  (REMEDIATION A-D-09).
- **Partial liquidation**: liquidation repays only enough debt (plus fees) to
  return the position to solvency, not the whole position — the caller/queue
  takes a bounded slice of collateral. The fee that the liquidation caller earns
  is capped by `MembraneMath.liqFeeCap(callerFee, protoFee, repay, coll)` so that
  the fee, valued in collateral, can never exceed the collateral actually
  present (Lean theorem `LiqFeeCap.liq_fee_cap_safe`: post-cap
  `cappedFee·repay/1e18 ≤ coll − protoFee·repay/1e18`). Without this cap a
  liquidation could try to pay out more collateral than the position holds.

The 9-step liquidation *pipeline* (who calls whom) is architecture, not theory —
see **membrane-architecture-contract** and `LiquidationEngine.sol`.

---

## 2. Liquity-inherited pool math — `LiqQueue.sol`

`LiqQueue.sol` is a per-asset, premium-priority **bid queue** for liquidations,
ported from Liquity's stability-pool product/sum accounting. Bidders deposit CDT
at a chosen liquidation premium; when a position is liquidated the queue draws
CDT pro-rata from the lowest-premium bids first and hands them discounted
collateral.

### 2.1 Why product/sum (P,S) snapshots give O(1) pro-rata draws

The naive design walks `bids[]` on every liquidation to distribute the draw
pro-rata — O(n) per liquidation, unbounded gas. Liquity's insight: track two
per-slot running accumulators and let each bid store a **snapshot** of them at
deposit time. Then any bid's current entitlement is a pure function of
(snapshot-then, accumulator-now) — O(1), no iteration.

In `LiqQueue.sol` each `PremiumSlot` carries `productSnapshot` and `sumSnapshot`;
each `Bid` stores the slot's `productSnapshot / sumSnapshot / epochSnapshot /
scaleSnapshot` at the moment it was placed. `productSnapshot` initializes to
`DECIMAL_FRACTIONAL` (1e18) — "one" (`_initSlot`/lazy-init paths; Quint `qnt:275`).

- **Remaining bid principal** (`_calculateRemainingBid`, port of Rust
  `bid.rs:862-913`): scales the bid's amount by how much the slot's product has
  shrunk since the bid entered:
  `remaining = bid.amount · P_now / P_snap`.
- **Collateral won** (`_calculateLiquidatedCollateral`, port of `bid.rs:779-834`):
  a two-portion sum-difference formula:
  ```
  first_portion  = reference_sum − bid.sumSnapshot
  second_portion = (next_scale_sum − reference_sum) / SCALE_FACTOR
  liquidated     = bid.amount · (first + second) / bid.productSnapshot
  ```
  where `reference_sum = epochScaleSum[(asset, premium, bid.epoch, bid.scale)]`.

Both are O(1): no `bids[]` walk. The accumulators do all the pro-rata bookkeeping.

### 2.2 SCALE_FACTOR bumps and epochs — the precision machinery

The product `P` shrinks toward zero as bids are consumed. In fixed point that
would underflow to 0 and destroy precision. Liquity's fix, ported verbatim:

- **`SCALE_FACTOR = 1_000_000_000` (1e9)** (`LiqQueue.sol`, constant). When a draw
  would drive the new product below `SCALE_FACTOR`, the slot's `currentScale` is
  incremented and the product is **re-scaled up** by `SCALE_FACTOR` (the
  `newProduct < SCALE_FACTOR` branch). A bid's entitlement then divides by
  `SCALE_FACTOR` once per scale bump it has lived through.
- **Epoch**: a *full drain* of a slot resets product/sum and bumps
  `currentEpoch`. A bid whose `epochSnapshot != currentEpoch` was in a pool that
  got fully emptied → it is entitled to **zero** (its principal was consumed).

### 2.3 The accepted scale-rot edge — READ THIS BEFORE "FIXING" IT

`_calculateRemainingBid` has exactly three live branches on
`scaleDiff = currentScale − bid.scaleSnapshot`:

| `scaleDiff` | remaining |
|---|---|
| `0` | `bid.amount · P_now / P_snap` |
| `1` | `bid.amount · P_now / P_snap / SCALE_FACTOR` |
| `≥ 2` | **`0`** |

So **two SCALE_FACTOR bumps zero out an unclaimed bid.** This is inherited
Liquity behavior, annotated `OG_LIQUITY_REF` in the source and **accepted by
design** (`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`, the scale-rot row).
It only bites a bidder who never claimed across two full re-scalings — a
practically negligible dust window. Do not report it as a new finding; do not
add a residue stack (the Solidity port floors at every `mulDiv` and carries
`residue = 0` purely for Rust signature parity).

---

## 3. Tranche theory — junior/senior waterfall in `Transmuter.sol`

A **tranche** is a capital layer with a defined loss-absorption order. Membrane
has two per asset: **junior** (first loss) and **senior** (second loss). The
canonical order-of-absorption spec is `specs/BAD_DEBT_WATERFALL.md` (this
supersedes the Rust `bad-debt-handling.md` for the port).

### 3.1 The waterfall and revenue-stops seniority

Bad debt cascades in this order (`BAD_DEBT_WATERFALL.md` "Order of absorption";
★ = a **revenue-stop**, a PORT DIVERGENCE with no Rust parity):

```
1.  Reserve            (deploy default reserve_ratio = 0%)
2★  Disco revenue stop  — burn min(residual, pending·disco%)
3.  Disco capital       (depositor-funded MBRN auction reservation)
4★  Junior revenue stop — burn min(residual, pending·junior%)
5.  Junior capital
6★  Senior revenue stop — burn min(residual, pending·senior%)
7.  Senior capital
    residual (≥0) → senior haircut hole → largest-first recap (§3.3)
```

**Deploy-default split: `disco 20 / junior 64 / senior 16 / reserve 0`**
(percent; `BAD_DEBT_WATERFALL.md` §1, from `DeployFullSystem.s.sol`).

The core theory: **strict per-tranche seniority means a tranche loses its YIELD
before its CAPITAL, and does so entirely before the next-more-senior tranche is
touched at all.** The revenue-stop caps are snapshotted **once** at cascade start
from `pending_revenue` (e.g. `discoRevCap = pending·disco%/1e18`); draining
disco's share does not shrink junior's base, and `Σ caps ≤ pending` because the
ratios sum to ≤ 1e18. Disco and junior therefore forfeit *both* yield and
capital (a "double-hit") before senior yield is ever touched. The pure loss-split
primitive is `MembraneMath.trancheWaterfall(amount, junior, senior)` (junior
absorbs first; Lean theorem `TrancheWaterfall.waterfall_bounds`:
`juniorLoss + seniorLoss == amount` when `amount ≤ junior + senior`, else both
drain and the overflow is the caller's bad-debt accumulator's problem).

### 3.2 Senior haircuts refilled from future revenue — the adverse-selection argument

When the cascade still leaves a residual after draining senior capital, senior
depositors take a **haircut**: their staked capital is slashed to cover the hole.
That hole is not written off — it becomes a **senior haircut claim** to be
refilled from *future* revenue. The machinery in `Transmuter.sol`:

- `_openHaircutEpoch(asset, residual, shares)` snapshots, at the instant before
  the slash: `epochId` (monotonic per-asset counter), `outstandingClaim`
  (residual in CDT), `snapshotShares` (Σ senior shares at T), and per-user
  `shareAtSnapshot`. State: `seniorRefillEscrow` (CDT held for payouts),
  per-user cursors `lastClaimedEpoch` / `lastMaterializedEpoch` (bound the gas of
  the per-epoch walk — audit T-2/T-3/P-17).
- `refillSeniorClaim(asset, seniorPortion)` (called by `RevenueDistributor`
  before crediting senior normally) drains revenue into `seniorRefillEscrow`;
  users pull via `claimRefill`.

**Why exclude new entrants** (`BAD_DEBT_WATERFALL.md` §5.3): subsequent senior
deposits enter `epochId + 1` and have **zero** entry in `shareAtSnapshot`, so
they receive **none** of the refill and earn no asset-scoped senior revenue until
`outstandingClaim` reaches zero. If new entrants shared the refill, an attacker
could watch for a haircut, deposit immediately after, and capture refill revenue
funded by a loss they never bore — pure adverse selection / free-riding. Freezing
the seniors-of-record at haircut time makes the people who took the loss exactly
the people the future revenue repays. Do not "simplify" this to a flat
pro-rata-of-current-seniors credit — that reintroduces the adverse selection.

### 3.3 Largest-first recap (PORT DIVERGENCE)

Instead of refilling each asset's hole only from that asset's senior revenue, the
port heals **globally, largest-first** (`BAD_DEBT_WATERFALL.md` §5.2):
`RevenueDistributor.distribute(asset)` gates on protocol-wide
`Transmuter.totalOutstandingHole()`. **While any hole is open**, 100% of the
asset's epoch revenue (the full `gross`, *before* the founder 1% skim and *before*
the four-way split) is offered to `refillLargestFirst(amount) → consumed`, which
fills the biggest `outstandingClaim` across ALL assets first. Cross-asset,
cross-tranche socialization is intentional: asset A's revenue can heal asset B's
senior hole, and nobody (founder included) is paid while any hole is open. The
counter IS the gate — when `totalOutstandingHole == 0`, normal distribution
resumes with no flag. Conservation invariant (model-checked): `inv_bad_debt_conservation`
(`specs/quint/solidity_lift/bad_debt_waterfall.qnt:372`). Note `inv_haircut_refill_monotone`
(line 411) is currently a `= true` stub — NOT a proven predicate; do not cite it as a
verified conservation witness (cf. membrane-research-frontier Frontier 4).

---

## 4. PSM (peg-stability module) — `Transmuter.sol`

A **PSM** lets anyone swap CDT ↔ a paired asset (e.g. USDC) at (near) 1:1,
pinning CDT to the paired asset's value by arbitrage: if CDT trades below $1,
buy it cheap and transmute for $1 of paired; if above, mint via transmute and
sell. `transmute(cdtIn, amount, recipient)` implements it (Rust
`execute_transmute`, `contract.rs:937-1094`).

### 4.1 Tranche capital IS the swap inventory — the design ruling

The single most important thing to internalize (owner-confirmed 2026-07-02,
inline at `Transmuter.sol` `cdtTargetRatio` docs and
`03-KNOWN-BY-DESIGN.md`): **all Transmuter assets are tranched, and the tranche
deposits ARE the swap inventory.** There is no separate "reserve pool" that backs
swaps — a paired→CDT swap hands out CDT held by the tranches and takes in paired;
a CDT→paired swap does the reverse. The only capital *reserved out* of swaps is
`seniorRefillEscrow` (for haircut payouts, §3.2). **Do not audit the Transmuter
as if swaps "siphon" tranche capital** — that framing (older audit P-19 / "B-2")
is wrong by design intent; the tranches are supposed to be the inventory.

### 4.2 Deposit-gating (`cdtTargetRatio`) vs reserving stake

Because inventory = tranche capital, composition (how much of the pool is CDT vs
paired) is steered by **gating what may ENTER** via `enterVault`, never by holding
back stake from swaps:

- `cdtTargetRatio` (`Transmuter.sol`, DECIMAL_FRACTIONAL-scaled) = the target CDT
  share of the pool's on-hand CDT+paired holdings.
- `compositionLeeway` = allowed deviation from the target. **`0` disables the
  gate** (port back-compat divergence: Rust runs the alignment gate
  unconditionally; the port gates on `compositionLeeway > 0`). Both are set via
  `setCompositionTarget(newTargetRatio, newLeeway)`; `_ensureDepositAlignment` /
  `_effectiveCdtTargetRatio()` (`compute_effective_cdt_target_ratio`,
  `contract.rs:1733-1741`) enforce it. A deposit that would push the ratio
  outside `target ± leeway` reverts with `DepositMisaligned`.

Direction and anti-depeg guards on `transmute`: CDT→paired is restricted to the
contract itself or the CDP (`CdtToPairedRestricted`); end-users go paired→CDT.
A cumulative floor (`cumulativePairedSwappedIn ≤ cumulativePairedDeposited`)
blocks issuing CDT beyond LP-backed capacity (`ExceedsUsdcLpFloor`). The 1:1
swap is fee-adjusted only by `config.usage_fee`, which allowlisted callers and
the CDP bypass.

The `CapController` cap (§5.2) is consulted on the CDT-side of `transmute` via
`updateOnSwap` — that is where the PSM feeds the monetary controller.

---

## 5. Monetary design — pegged bootstrap → floating sovereign currency

This is the project's **defining ambition**: CDT starts as a $1-pegged
stablecoin and, once adoption crosses a threshold, **autonomously** transitions
into a *floating sovereign currency* with no fixed peg and no governance trigger.
Treat pegged operation as the bootstrap phase, not the end-state. The theory
lineage is **RAI / reflex-index** (Ametrano-style "reflex bonds"): a
collateral-backed unit whose *redemption price* — the protocol-internal
accounting value of CDT, distinct from its market price — drifts under a control
law rather than being pinned to an external number.

### 5.1 Why peg first

A peg is the bootstrap: it gives new users a legible unit ($1), makes CDT
liquid and quotable, and lets the collateral/liquidation machinery be validated
against a known price before the unit is allowed to move. Only after CDT is
*structurally in demand* (held externally, not just round-tripped through the
PSM) does letting it float make sense — a currency that floats before it has
organic demand just looks broken.

### 5.2 The autonomous activation gate — `CapController.sol`

`CapController` observes CDT's **external ratio** — the fraction of CDT supply
held *outside* the Transmuter (`(totalSupply − cdtInTransmuter) / totalSupply`),
computed on every swap in `updateOnSwap`, i.e. how much CDT the world is holding
for its own sake rather than parking in the PSM. It stores hourly observations in
a `RING_SIZE = 4320` ring (180d × 24h) and computes cumulative-difference TWAPs.

The PD control law (`_evaluateControlLaw`) ratchets a **monotonically
non-decreasing** cap:

```
target        = baselineTWAP · LEVEL_SPEED / 1e18          (LEVEL_SPEED = 1e18 = 100%/yr)
gap           = max(target − currentCap, 0)
levelTerm     = gap · LEVEL_SPEED / 1e18                    (Proportional term)
derivTerm     = max(fastTWAP − baselineTWAP, 0) · DERIVATIVE_MULT / 1e18   (Derivative term)
rateOfChange  = levelTerm + derivTerm
capDelta      = rateOfChange · elapsed / SECONDS_PER_YEAR   (bounded: elapsed ≤ 7d)
capDelta      = min(capDelta, WEEKLY_CAP · elapsed / SECONDS_PER_WEEK)   (WEEKLY_CAP = 5e16 = 5pp/wk)
newCap        = min(currentCap + capDelta, 1e18)            (never decreases)
```

Windows/gates (all constants in `CapController.sol`): `FAST_WINDOW = 30 days`
(the "is-it-accelerating" derivative (D) signal via `derivTerm`), `BASELINE_WINDOW = 180 days`
(the level signal), `MIN_PROTOCOL_AGE = 180 days` and
`MIN_EXTERNAL_THRESHOLD = 1e17` (10%) — the cap mechanism itself does not even
begin until the protocol is 180 days old, the baseline window is full, and the
baseline external ratio is ≥ 10%. `getStateView()` exposes `baselineTWAP`.

### 5.3 The float trigger — `CreditPriceController.sol` and the 30% gate

`CreditPriceController` is **dormant** until `CapController`'s 180-day baseline
external-ratio TWAP crosses `ACTIVATION_THRESHOLD = 30e16` (30% — derived from
the IMF ~30% "structurally competitive" currency-substitution threshold). It
sits **on top of** CapController's own 10%/180-day activation.
`syncActivation()` / `_checkActivation()` latch `activated = true` permanently
once `baselineTWAP ≥ 30%`. **No governance action is involved** — this is the
autonomous shift. Before activation, `getRedemptionRate()` returns 0 and the
bands never move: CDT stays pegged.

### 5.4 The asymmetric bands — why they produce a float, not a re-peg

After activation, `poke()` reads the CDT oracle price and moves a band pair.
Three regions (`CreditPriceController.sol` `poke`):

| Region | Ceiling (`upperBand`) | Redemption price | Floor (`lowerBand`) |
|---|---|---|---|
| price **above** ceiling | **RISES** at the redemption rate | **FALLS** | unchanged |
| within band (**dead zone**) | unchanged | unchanged | unchanged |
| price **below** floor | unchanged | **RISES** | **FROZEN** |

The rate that drives the move is `_capRate(devRate · extRatio / 1e18)` capped at
`REDEMPTION_RATE_CAP = 15e16` (15%/yr max, independent of the oracle's 4% cap),
where `devRate` is the fractional distance of price outside the band. Hard rails:
`MAX_CEILING = 10e18`, `MIN_REDEMPTION = 1e17`, `MAX_REDEMPTION = 10e18`; elapsed
clamped to `MAX_ELAPSED = 7 days` (anti timestamp-manipulation).

**Why this floats rather than re-pegs:** the mechanism is *asymmetric*. There is
no fixed target the redemption price is pulled *back* to. Above the band the
ceiling ratchets up and never comes back down (monotone non-decreasing); below
the band the floor is frozen and only the redemption price rises. A symmetric
band would restore CDT toward a center — a managed peg. This asymmetry lets the
accounting unit drift with sustained demand instead of being dragged home, which
is exactly a *managed float* of a sovereign unit rather than a peg defense.

### 5.5 What is implemented vs open — quote the contract, do not oversell

`CreditPriceController` states its own limits (contract header + `NO FIXED PEG`
comment): after activation, "with the floor frozen and a floating redemption
price, the redemption price is the only (floating) target. It IS consumed as the
minting/valuation price by Cdp, but the long-run target is intentionally
open — flagged as future work that does not block launch." So:

- **Implemented:** the activation gate, the asymmetric band accrual, the rails
  and rate caps, one-way wiring (the controller reads the CDT oracle; the oracle
  never reads it — `CdtOracle`'s 4% clamp is inter-source, not band-anchored, so
  no read cycle). The controller **never mutates CDP debt principal** — it is a
  *valuation source only*.
- **Open / future work:** the long-run monetary target of the float. There is no
  chosen equilibrium unit; seigniorage vs collateral-backed-float policy is not
  finalized. Label any claim about "where CDT settles" as open. The *research
  framing* of this end-state belongs to **membrane-research-frontier**.

Seigniorage vs collateral-backed float, in one line: CDT is a
**collateral-backed** unit (every CDT is minted against locked collateral in a
CDP), so the float is a drift of the *redemption/accounting price* of a backed
claim — not a pure seigniorage token whose supply expands/contracts to defend a
price. That backing is what makes an un-pegged float safe to attempt.

---

## 6. Oracle theory — as wired here

### 6.1 UniV3 TWAP (primary) — `Oracle.sol`, `contracts/lib/V3PoolSelector.sol`

A **TWAP** (time-weighted average price) reads Uniswap V3's `observe()`
tick-cumulative accumulators at two timestamps and divides the tick delta by the
elapsed seconds to get the average tick over the window, then converts tick→price
(`V3PoolSelector._hopTwapLiq`, mirroring `OracleLibrary.consult`). TWAP resists
manipulation because moving a `secondsAgo`-window average requires holding the
pool price away from truth for a large fraction of the window — a
capital-and-time cost an attacker cannot fake in one block, unlike a spot read.

**Observation cardinality** is the size of the pool's on-chain observation ring;
a pool must have grown its cardinality (`observationCardinality`) enough to cover
the TWAP window or the read is untrustworthy. Route maturity is gated on it
(`specs/ORACLE_ROUTE_HEALTH.md` §5).

**Harmonic-mean liquidity, quote-side valued** (`V3PoolSelector`, STEP HL-1):
route *ranking* uses the window's harmonic-mean in-range liquidity
`harmonicLiq = (secondsAgo << 128) / Δ(secondsPerLiquidityCumulativeX128)` —
harmonic-mean because thin moments dominate a harmonic average, so a pool that
was deep-then-empty ranks low (manipulation-resistant, audit H12). The USD
liquidity floor (`Oracle.sol` `minQuoteLiqUsd`, `ORACLE_ROUTE_HEALTH.md` §4)
values the **quote side** at the TWAP price — deliberately, to **avoid
circularity**: valuing the token you are trying to price by its own oracle output
would let a manipulated price inflate its own apparent depth and pass the floor.

**Two-tier read + circuit breaker** (`Oracle.sol` header): UniV3 TWAP (primary,
fresh-by-construction) + an operator-supplied **last-good fallback** (secondary,
capped staleness), per-asset `circuitBreaker`. The Chainlink tier of the Quint
spec was **dropped** here. Three distinct deviation errors guard it:
`FallbackPriceJumpTooLarge` (a fallback update moved > `maxDeviationPct`),
`DeviationBelowTripThreshold` (a trip observation sat too close to fallback),
`OracleSourcesDisagree` (UV3 vs fallback disagree > `maxDeviationPct` while both
fresh → `whenPriceSafe` reverts). A tripped asset reverts on read.

### 6.2 CDT medianization and the proven no-op ±4% clamp — `CdtOracle.sol`

`CdtOracle` prices CDT itself by medianizing the **top-5 Disco-vote-weighted CDT
pools** (`MAX_SOURCES = 5`, `CDT_TWAP_SECS = 8 hours`), then optionally letting
Chainlink **boost** the set (Chainlink is appended only when ≥1 LP source
survived — it can never be a primary/anchor source). Median is the manipulation
resistance: a minority of corrupt venues cannot move the middle element.

**The ±4% clamp is a proven no-op — do not treat it as price-bounding.**
`ORACLE_DEVIATION_CAP = 4e16` clamps each reading into `[median·0.96,
median·1.04]` and then re-takes the median. Because that window *contains* the
median and clamping is monotone, the middle element never moves ⇒
`median(clamped) == median(raw)` for all inputs. Verified by the L7 mutation
campaign (2026-06-23): mutation operators on that clamp are **equivalent
mutants**. The clamp is retained ONLY to shape `getClampedReadings()` for
off-chain raw-vs-clamped divergence monitoring. If you are auditing and a
mutation of the clamp "survives," that is expected — it does not bound the price.
(See **membrane-diagnostics-and-tooling** / the repo-local **formal-verification**
skill for the mutation-survival method behind this.)

### 6.3 TWAL — time-weighted average *liquidity* — `TwalOracle.sol`

Distinct from TWAP: `TwalOracle` averages *liquidity depth*, not price, over a
lookback. Per-asset **circular buffer** of `BUFFER_CAP = 48` slots (24h at 30-min
buckets, dedup'd to ≤1 sample per bucket so storage is bounded regardless of
block density). Each observation's weight is `next.timestamp − this.timestamp`
(the last one weighted by `now − last.timestamp`, clipped at
`cutoff = now − lookbackSeconds`) — a **true** time-weighted average, upgraded
from the Quint spec's arithmetic-mean simplification because downstream consumers
(borrow caps, discount calibration, auction sizing) are recency-sensitive. The
value is an opaque monotone-meaningful depth scalar, not a price — consumers must
not treat it as one.

---

## 7. Control theory — `CapController.sol`

Covered mechanically in §5.2; the theory in one paragraph. `CapController`
implements a **PD (proportional-derivative) controller**, not PID — there is no
integral term (an integral term would keep pushing on accumulated error and could
overshoot; the monotone ratchet + weekly rail already prevent oscillation
downward). The **proportional** term (`levelTerm`) pushes the cap toward the
baseline-TWAP level; the **derivative** term (`derivTerm`) adds urgency when the
*fast* window is running above baseline (external demand is accelerating). The
output is deliberately **monotone non-decreasing** and rate-limited
(`WEEKLY_CAP = 5e16` per week, `elapsed` clamped to 7 days): the cap can only
ratchet up, slowly, and never retreats — a one-way valve that opens as CDT earns
external demand. This one-way, slow, autonomous property is what makes it safe to
let it gate an irreversible monetary transition (§5).

---

## 8. Voting math

Two distinct systems — keep them separate.

### 8.1 Quadratic voting via `isqrt` — `Governance.sol` (implemented, interim)

`Governance.sol` transforms raw voting power through
`_quadraticApply(power) = config.quadratic_voting ? MembraneMath.isqrt(power) :
power`. **Quadratic voting** makes the *marginal* vote cost rise: taking `k`
votes costs `k²` of power, so one large holder's influence grows only as
`√(power)` — it dilutes whales relative to one-token-one-vote. `MembraneMath.isqrt`
is OZ `Math.sqrt` (Newton's method), backed by Lean theorems
`IsqrtMonotone.isqrt_bounds` (`isqrt(n)² ≤ n < (isqrt(n)+1)²`) and
`isqrt_le_isqrt` (monotone), so the transform preserves vote ordering.

**Ground-truth caveat:** `castVote(proposalId, vote, voting_power)` currently
takes **caller-supplied** `voting_power` as a raw parameter; the
`stakingVotingPower` wiring is set but not yet read. This is an **interim
Phase-C stand-in** — deployment must gate on wiring real stake reads before this
is trustworthy (see **membrane-architecture-contract** §6 "Known-weak points" —
the "Governance not in use as written" row carries the C7 label and the
"do NOT deploy without wiring real stake reads" admonition — and
`03-KNOWN-BY-DESIGN.md`, item C7). Treat the isqrt transform as real; treat the
power *source* as not-yet-wired.

### 8.2 Capital-at-risk vote weight — `AUTONOMOUS_COLLATERAL.md` §8 (SPEC / design target)

The post-onboarding param-governance design weights votes by
```
voteWeight(holder) = sqrt( usdValueAtRisk(holder) × timeStaked )
usdValueAtRisk = transmuterTvlUSD(holder) + ltvDiscoTvlUSD(holder)
```
i.e. only capital *currently locked at real protocol risk* (tranche stake +
Disco deposits, USD-valued via the same oracle routes that price collateral)
earns weight, time-weighted per contiguous-stake cell. The `sqrt` is the same
quadratic-vote diluter; the TVL-at-risk base is Sybil-resistant (you cannot mint
free weight from self-minted CDT or from pre-launch MBRN that carries no current
risk). **Status: this is the design target in the spec doc, not a shipped
vote-weight formula.** As of 2026-07-08 the live `LtvDisco.voteRoute(asset,
routeIdx, weight)` takes a raw `weight` gated by the caller's Disco stake
(`_voterStake`), used for *oracle-route* selection — it does not yet compute the
`sqrt(USD × time)` capital-at-risk weight. Do not describe §8 as implemented.

---

## 9. Fixed-point conventions — `contracts/lib/Math.sol`, `Constants.sol`

Internalize these before writing any arithmetic in this repo.

- **Scale:** everything ratio-like is `1e18`-fixed (`DECIMAL_FRACTIONAL = 1e18`
  in both `Math.sol` and `Constants.sol`; `1e16` = 1%). This mirrors CosmWasm
  `Decimal`, so the Rust and Solidity math line up digit-for-digit.
- **`mulRatio(n, num, den) = OZMath.mulDiv(n, num, den)` — FLOOR rounding,
  always.** Uses a 512-bit intermediate (no overflow) then floors. There is no
  ceil variant in general use; the protocol's rounding policy is *floor
  everywhere and decide who eats the wei by argument order*.
- **Rounding-direction discipline — who eats the wei:** every user-facing amount
  is floored *against the user and for the protocol*. Examples you can rely on,
  each with a Lean proof: interest `accrueInterest` floors (protocol under-charges
  rather than over-charges, `InterestAccrual.accrued_additive`); vault-token
  round-trip `calcBase(calcVT(x)) ≤ x` (`VTRate.roundtrip_le`) so redeeming can
  never mint value; `feeSplit` returns an **exact** complement
  `fee + remainder == n` (`FeeSplit.fee_split_exact`) so a split never creates or
  destroys a wei; `liqFeeCap` floors the caller fee so it is always payable
  (`LiqFeeCap.liq_fee_cap_safe`). When you add math, ask "if this floors, does the
  dust accrue to the protocol or leak to a user?" — the answer must be the
  protocol.
- These seven helpers (`mulRatio`, `feeSplit`, `accrueInterest`, `isqrt`,
  `liqFeeCap`, `calcVT`/`calcBase`, `trancheWaterfall`) are the **only** blessed
  arithmetic primitives; each maps 1:1 to a Lean theorem in
  `specs/lean/MembraneSpec/Arithmetic/`. Do not hand-roll `mulDiv` — route
  through `MembraneMath` so the proof still covers your call site. (Merging
  anything into `contracts/lib/` is gated by the repo-local **formal-verification**
  skill — do not route around it.)

---

## Provenance and maintenance

House rule: this skill states theory tied to functions/constants, not line
numbers, because the working tree is dirty (~244 modified files vs HEAD as of
2026-07-08). Re-verify each volatile group with the command below; if a constant
or function name changed, update the cited anchor, not a line number.

| Claim group | Re-verify command (from repo root `/Users/EBmic/membrane-solidity`) |
|---|---|
| CDP rate segments (64) + fixed-rate multipliers / 20% aggregate cap | `grep -n "MAX_RATE_SEGMENTS_PER_POSITION" contracts/Cdp.sol; grep -n "MULTIPLIER_\|DEFAULT_TOTAL_FIXED_RATE_CAP\|SECONDS_PER_MONTH" contracts/lib/CdpFixedRate.sol` |
| LiqQueue P/S, SCALE_FACTOR=1e9, scale-rot branches | `grep -n "SCALE_FACTOR\|productSnapshot\|scaleDiff" contracts/LiqQueue.sol` |
| Tranche waterfall order, revenue-stops, split 20/64/16/0, new-entrant exclusion | `grep -n "revenue stop\|reserve_ratio\|New-entrant\|epochId + 1\|largest-first" specs/BAD_DEBT_WATERFALL.md` |
| Transmuter PSM: cdtTargetRatio, compositionLeeway, seniorRefillEscrow, transmute | `grep -n "cdtTargetRatio\|compositionLeeway\|seniorRefillEscrow\|function transmute" contracts/Transmuter.sol` |
| CreditPriceController: 30% gate, 15% rate cap, asymmetric bands, rails | `grep -n "ACTIVATION_THRESHOLD\|REDEMPTION_RATE_CAP\|MAX_CEILING\|MIN_REDEMPTION\|NO FIXED PEG" contracts/CreditPriceController.sol` |
| CapController PD law + windows (4320/30d/180d/10%/5pp) | `grep -n "RING_SIZE\|FAST_WINDOW\|BASELINE_WINDOW\|MIN_EXTERNAL_THRESHOLD\|WEEKLY_CAP\|LEVEL_SPEED\|DERIVATIVE_MULT" contracts/CapController.sol` |
| CdtOracle 5 sources / 8h / 4% no-op clamp; Oracle 3-error breaker | `grep -n "MAX_SOURCES\|CDT_TWAP_SECS\|ORACLE_DEVIATION_CAP\|NO-OP" contracts/CdtOracle.sol; grep -n "FallbackPriceJumpTooLarge\|OracleSourcesDisagree\|DeviationBelowTripThreshold" contracts/Oracle.sol` |
| TWAL buffer=48, time-weighted; harmonic-mean liquidity | `grep -n "BUFFER_CAP\|time-weighted" contracts/TwalOracle.sol; grep -n "harmonic\|STEP HL-1" contracts/lib/V3PoolSelector.sol` |
| Voting: isqrt transform (impl, interim) + capital-at-risk (spec-only) | `grep -n "_quadraticApply\|quadratic_voting\|voting_power" contracts/Governance.sol; grep -n "sqrt(usdValueAtRisk" specs/AUTONOMOUS_COLLATERAL.md; grep -n "function voteRoute" contracts/LtvDisco.sol` |
| Fixed-point: 1e18, mulDiv floor, 7 Lean-backed primitives | `grep -n "DECIMAL_FRACTIONAL\|mulDiv\|Lean theorem" contracts/lib/Math.sol` |

Cross-references (cite siblings by exact name): **membrane-architecture-contract**
(wiring/auth/invariants), **membrane-port-semantics** (Rust source-of-truth and
divergences), **membrane-proof-and-analysis-toolkit** + repo-local
**formal-verification** (the Lean theorems and mutation campaigns cited above),
**membrane-research-frontier** (the peg→float end-state as an open problem),
**membrane-launch-campaign** (EIP-170 size work — out of scope here).
