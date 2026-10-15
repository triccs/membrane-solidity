# Oracle Route Health — Liquidity, Maturity & Quote Governance

**Status:** IMPLEMENTED and ON BY DEFAULT (`LtvDisco.routeHealthGateEnabled = true`
— no prod deployment to stage a rollout behind, so the hardened behavior is the
default; governance can still disable via `setRouteHealthGate`). The §4 USD
liquidity floor remains independently per-quote-gated by `Oracle.minQuoteLiqUsd`
(0 ⇒ that quote's floor disabled until calibrated). §1–§14 are live in code +
tested. This document is canonical for gating *which* V3 routes are allowed to
price an autonomously-onboarded collateral asset; it extends the route-voting
oracle path shipped in Phase O.

**Implementation map:** `V3PoolSelector.{evalRoute,_hopTwapLiq,routeMinCardinality,
routeIsCanonical}` (helpers) · `Oracle.{_scanSurvivors,_routeLiqUsd,
routeMeetsLiquidityFloor,getMedianRoutePrice,commitMedianPrice,setMinQuoteLiqUsd}`
+ `RouteDroppedLowLiquidity`/`MedianDegraded` events · `LtvDisco.{_routeHealthyForActive,
proposeRoute pre-check,setRouteHealthGate}` · Quint `inv_median_only_over_liquid_routes`
· tests `test/Stream1/RouteHealth.t.sol` (incl. L0 conformance). Verified: full
suite green + 18 targeted tests; targeted manual mutation on the §4/§5 assertions
(`scripts/targeted-mut-routehealth.sh`). Deferred: `inv_active_routes_mature`
(needs a Quint cardinality var + active-set-filter restructure), Apalache
step-harness, full automated slither campaign (impractical under project-wide
via_ir).

**Scope:** Restricting *unhealthy* oracle pools (thin / immature / fake) from
entering the Disco-voted active set, and from being used at price-read time —
plus a governance gate (§14) for changing an asset's **quote** token.

Companion docs:
- `AUTONOMOUS_COLLATERAL.md` §7 — route voting & auto-selection (the path this hardens).
- `quint/solidity_lift/onboarding_oracle_voting.qnt` — Quint module encoding the
  route-voting rules; this doc adds survivor-filtering + new invariants to it.
- `SPEC_MAP.md` — register the new invariants here once the Quint module is updated.

Source code touched: `contracts/lib/V3PoolSelector.sol`, `contracts/Oracle.sol`,
`contracts/LtvDisco.sol`.

---

## §1 Problem

The Disco route-voting path (`AUTONOMOUS_COLLATERAL.md` §7) lets depositors vote
candidate 1–2-hop V3 routes; the top-5-by-vote-weight become the active set and
the asset's price is the **median TWAP** across them. Today the only validation
on a voted route is:

- `proposeRoute`: hop count ∈ {1,2} (`LtvDisco.sol:2254`).
- `voteRoute`: asset bootstrapped, route index valid, stake covers weight (`LtvDisco.sol:2266-2274`).
- `setRouteOracle`: caller is LtvDisco, ≤ 5 routes, `twapSecs ≥ MIN_TWAP_SECS` (`Oracle.sol:794-798`).

**Nothing validates the pool itself.** A route through a thin, brand-new, or
fake pool can be voted into the active set. The only downstream defense is
read-time graceful degradation: `getMedianRoutePrice` drops routes whose TWAP
reads as 0 and reverts `NoRouteSurvivors` only if *every* route fails
(`Oracle.sol:844-852`). A pool that returns a *valid-but-manipulable* price is
not caught.

The bootstrap path already does better — it filters candidates through
`routeHasMinObservationHistory` and ranks by `routeTvl` (`LtvDisco.sol:2710-2711`)
— but a route entering later **via voting** skips all of it. This doc closes
that asymmetry.

## §2 Threat model

An attacker does not pick the *average* pool; they pick (or create) the
**cheapest-to-manipulate** pool that clears every other gate, then vote it into
the active set (their stake bounds their vote weight, but a sufficiently-staked
adversary controls the set). With ≤ 5 routes the median moves once an attacker
controls a majority of survivors. Concretely they want a route that is:

1. **Thin** — low liquidity ⇒ cheap TWAP push. Defended by §4.
2. **Fresh** — a pool spun up shortly before the attack, with a TWAP buffer that
   is shallow / easy to seed. Defended by §5.
3. **Fake** — a contract mimicking `IUniswapV3Pool` that returns attacker-chosen
   `observe()` data. Defended by §5 (factory authenticity).

A note on **TWAP manipulation cost vs. liquidity**: "most pools are too expensive
to manipulate" is true for the *honest distribution* — but the gate exists for
the *adversarial tail*. Liquidity is what makes manipulation expensive; nothing
forces a voted pool to be deep, so a floor is what converts "usually safe" into
"guaranteed safe." Maturity and liquidity are **orthogonal** defenses — a
history gate set high actually *selects for* low-activity = thin pools, so both
are required together.

## §3 Design overview

| Gate | Mechanism | Where checked | Why there |
|---|---|---|---|
| **Liquidity floor** | quote-side harmonic-mean liquidity, TWAP-priced, compared to a USD threshold (§4) | **read + entry** | TOCTOU: liquidity drifts after a route is voted in, so it must be re-checked at the moment the price is used |
| **Maturity** | `observationCardinality ≥ MIN_CARDINALITY` (§5) | **entry only** | monotonic — cardinality only grows, cannot adversarially regress |
| **Authenticity** | V3 factory `getPool()` returns the route's pool (§5) | **entry only** | immutable once true |
| **Window coverage** | `observe([ROUTE_TWAP_SECS, 0])` succeeds | read (implicit in TWAP read) | required for the TWAP itself |

Failure semantics differ deliberately by location:

- **At entry** (`LtvDisco`), a failed gate **rejects the route** — safe default,
  keeps the existing active set, no liveness impact.
- **At read** (`Oracle`), a failed gate **drops the route from the median**; if
  that leaves zero survivors the read reverts `NoRouteSurvivors`, which the
  existing `getPrice` path already catches and **falls back to the legacy 2-tier
  oracle** (`Oracle.sol:393-407`). Liveness is preserved — the consumer never
  reverts solely because of the liquidity gate.

## §4 Liquidity floor (USD-denominated, circularity-resistant)

The floor must answer "is this route expensive enough to manipulate?" in a unit
comparable across assets — i.e. **USD**. The naive form (`L × route_price`) is
**circular**: it values a route's liquidity using that route's own (manipulable)
price, so a price manipulation distorts both the price and its own floor check.

The floor breaks circularity on two independent axes:

1. **Value the quote side, not the asset side.** Every route prices `asset` in a
   **quote token** (`quoteTokens`/`weth`, `LtvDisco.sol:2704-2705`). Quote tokens
   are major assets with their own **trusted, deep oracle** — not the thin asset
   under test. So the floor measures *trusted-quote-token depth backing the pool*
   and values it with the quote token's **exogenous** price. The asset's
   manipulable price never enters the floor.

2. **Where a pool-derived price is unavoidable** (converting raw V3 liquidity `L`
   → token amounts needs `sqrtPrice`), use the **1h TWAP `sqrtPrice`**, never
   spot. The TWAP is manipulation-resistant by construction. The only residual
   coupling is an attacker who has **already** moved the 1h TWAP — but that
   attacker has already paid the exact cost the floor exists to impose. The floor
   is not required to defend against someone who already did the expensive thing
   the floor makes expensive. This is a fixed point at the security boundary, not
   a circularity bug.

**Floor definition:**
> min-across-hops harmonic-mean in-range liquidity, converted to a quote-token
> amount at the route's 1h-TWAP price, valued in USD by the **quote token's
> trusted oracle**, compared against a **per-quote-token** USD threshold.

Notes:
- **Harmonic mean**, not arithmetic — it heavily penalizes any window in which the
  pool went thin, so an attacker who drains liquidity for part of the window to
  cheapen the push fails the floor.
- **In-range liquidity** (`secondsPerLiquidityCumulativeX128`) is exactly the
  liquidity that resists a price push — the correct quantity, not total TVL.
- **`min` across hops** (not `routeTvl`'s average) — the shallowest leg is the
  manipulation bottleneck. `routeTvl` (average) is retained for *ranking*; the
  floor uses `min` for *safety*. Different jobs.
- **Per-quote-token threshold** (not per-asset): there are only a handful of
  quote tokens, each with a trusted price, so one USD threshold per quote token
  is both robust and low-config.
- **2-hop caveat:** an `asset → WETH → quote` route's bridge leg pulls in WETH's
  trusted price too — acceptable (WETH is a quote token with a trusted oracle),
  but the helper makes this dependency explicit.

**Library helper** (`V3PoolSelector`), riding the `observe()` already issued in
`_hopTwap` (which currently discards the 2nd return array, `V3PoolSelector.sol:329`):

```solidity
// Returns (route TWAP, min-across-hops harmonic-mean liquidity). (0,0) on any
// failure ⇒ caller's survivor filter drops the route.
function getRouteTwapAndLiquidity(Route memory route, uint32 secondsAgo)
    internal view returns (uint256 price, uint128 harmonicLiq);
```

Per-hop harmonic-mean liquidity (Uniswap `OracleLibrary.consult` formula):

```solidity
unchecked { splDelta = secondsPerLiqX128[1] - secondsPerLiqX128[0]; } // V3 wraps by design
if (splDelta == 0) return (price, 0);  // FAIL-CLOSED — div-by-zero guard
uint128 harmonicLiq = uint128((uint256(secondsAgo) << 128) / splDelta);
```

**Cost:** the dominant cost (`observe()` binary search) is already paid on every
read; extracting liquidity from the returned array is ~150–300 gas/route — low
single-digit % of an already tens-of-thousands-gas read. Cheap at *both* the
entry and read sites for the same reason.

## §5 Maturity & authenticity (entry-only)

True calendar age cannot be proven on-chain via `observe(largeSecondsAgo)`: a
busy pool's observation ring buffer (≤ 65,535 slots, ≤ 1 write/block) spans only
~9 days at every-block activity, so a long lookback **reverts for the deepest,
most-active pools** — the opposite of the intent. A 90-day `observe` requirement
would admit only quiet, thin pools.

Instead, maturity uses **`observationCardinality`** (4th field of `slot0()`,
already read in `routeVolProxy`, `V3PoolSelector.sol:288`):

- `observationCardinality` (the *populated* count) advances **one slot per
  write, ≤ one write per block**, inside the pool's `write()`. Reaching
  cardinality `N` therefore requires the pool to have been touched across **≥ N
  distinct blocks** over its life.
- It **cannot be fast-forwarded**: `observationCardinalityNext` (the target) can
  be raised in one tx, but the populated count only fills with real per-block
  activity.
- ⇒ `observationCardinality ≥ MIN_CARDINALITY` is a **non-forgeable lower bound
  on distinct active blocks** = a real "not freshly spun up" proof. At ~12s/block,
  `N = 300` ≈ ≥ 1h of activity; `N = 7,200` ≈ ≥ 1 day; ceiling ~65,535 ≈ ~9 days.

Limitation: it proves a *lower bound*. Mature pools nobody extended read low and
**fail closed** — acceptable, since those also lack the robust buffer a TWAP
oracle needs. For true calendar age, index the factory's `PoolCreated` event
off-chain (out of scope for an on-chain gate).

**Authenticity:** confirm each hop's pool equals the canonical CREATE2 pool the
V3 **factory** returns for `(token0, token1, fee)` — rejects a contract that
merely mimics `IUniswapV3Pool` and returns attacker-chosen `observe()` data.

Both gates are **entry-only** (monotonic / immutable) — no point re-checking on
the hot read path something that cannot adversarially regress.

## §6 Read path — drop-with-fallback

Most of the machinery already exists: `getMedianRoutePrice` drops 0-TWAP routes
and `getPrice` catches `NoRouteSurvivors` → legacy 2-tier path. "Drop thin routes
with fallback" = **extend the survivor predicate** from `price > 0` to
`price > 0 && liquidityUsd ≥ floor`. When the floor knocks out every route, the
existing fallback fires unchanged.

Shared collector so the view path and the event path (§7) cannot diverge:

```solidity
function _scanRoutes(bytes32 asset) internal view returns (SurvivorScan memory s);
// s.prices/s.n   — survivors (price>0 AND liquidityUsd>=floor)
// s.droppedLowLiq, s.droppedBroken, s.liqByRoute[5] — drop detail for events
```

`getMedianRoutePrice` (view, **unchanged external behavior** — still reverts
`NoRouteSurvivors`) and `getPrice` (**unchanged** — already falls back) both call
`_scanRoutes`. The floor simply makes "no survivors" trigger more often.

## §7 Observability — the view-cannot-emit constraint

`getPrice` / `getMedianRoutePrice` are `view` (consumers staticcall them). **A
`view` function cannot emit events**, so read-time drops are physically
unloggable at read time — there is no EVM workaround.

The non-view heartbeat is **`commitMedianPrice`** (`Oracle.sol:869`,
permissionless, `nonReentrant`, already advances the deviation anchor). A keeper
already calls it; that is where drop events live:

```solidity
event RouteDroppedLowLiquidity(bytes32 indexed asset, uint8 routeIndex, uint256 liquidityUsd, uint256 floorUsd);
event MedianDegraded(bytes32 indexed asset, uint8 survivors, uint8 total, bool fellBackToLegacy);
```

`commitMedianPrice` runs the same `_scanRoutes` and emits one
`RouteDroppedLowLiquidity` per dropped route + `MedianDegraded` when
`survivors < count` (with `fellBackToLegacy = survivors == 0`). Drops become
trackable at commit cadence — the same operational stance already documented for
`OracleRouteSyncFailed` ("monitors observe and retry"). Entry-time rejections
(§8) are non-view and emit directly.

## §8 Entry gates (LtvDisco)

Mirror bootstrap's validation into the vote path. Gate at **active-set entry**
(`_recomputeActiveSet`, when building the pushed set) so a route that goes thin
*after* proposal cannot sit in the active set, plus a cheap pre-check in
`proposeRoute` for UX. Per-route checks: `routeHasMinObservationHistory` (window
coverage), `observationCardinality ≥ MIN_CARDINALITY`, factory authenticity, and
`getRouteTwapAndLiquidity(...).harmonicLiq` valued ≥ floor.

```solidity
event RouteRejectedLowLiquidity(bytes32 indexed asset, uint256 routeIdx, uint256 liquidityUsd);
event RouteRejectedImmature(bytes32 indexed asset, uint256 routeIdx, uint64 observationCardinality);
```

## §9 Parameters

| Param | Location | Suggested | Notes |
|---|---|---|---|
| `minQuoteLiqUsd[quoteToken]` | Oracle | per-quote, set by governance/bootstrap | `0` ⇒ gate disabled (back-compat) |
| `MIN_CARDINALITY` | constant | TBD (≈ a few hundred → days) | tune to "not freshly spun up" |
| `ROUTE_TWAP_SECS` | LtvDisco | **1h (unchanged)** | floor is the new manipulation-cost lever, not a wider window |
| `MIN_OBS_HISTORY` | constant | `ROUTE_TWAP_SECS` (1h) | window coverage, not calendar age |

## §10 Edge cases

| Case | Behavior |
|---|---|
| `splDelta == 0` | route dropped (fail-closed), no div-by-zero |
| all routes < floor | `NoRouteSurvivors` → legacy fallback; `MedianDegraded(...,true)` on commit |
| floor = 0 (unset quote) | gate disabled — existing behavior exactly |
| 2-hop, one deep one thin | `min` ⇒ dropped (thin leg is the attack surface) |
| flash-inflated spot liquidity | unaffected — harmonic mean is over the window, not flashable |
| liveness grief (push all routes thin) | falls back to legacy; consumer never reverts |
| mature pool, cardinality never extended | fails closed at entry (acceptable) |

## §11 Quint changes (`onboarding_oracle_voting.qnt`)

- Reuse the opaque adversarial `route_tvl` var (`onboarding_oracle_voting.qnt:43`)
  as the time-weighted USD liquidity measure; add opaque `route_cardinality`.
- Add constants `MIN_HARMONIC_LIQ_USD`, `MIN_CARDINALITY`.
- Replace `active_twaps` with `survivor_twaps` — drop routes where
  `get_twap(...) == 0` OR `get_tvl(...) < MIN_HARMONIC_LIQ_USD`; `median_price`
  medians the survivors. `median_price == 0` is the "collapse → legacy fallback"
  signal (the composition routes 0 to the 2-tier path).
- Add a `Vote`/`RecomputeActive` precondition mirroring the entry gates (route
  must meet floor + cardinality to enter `active_routes`).
- New invariants:
  - `inv_median_only_over_liquid_routes` — every TWAP entering the median comes
    from a route with `tvl ≥ MIN_HARMONIC_LIQ_USD` (else result is 0/fallback).
  - `inv_active_routes_mature` — every active route has
    `cardinality ≥ MIN_CARDINALITY`.
- The existing adversarial `UpdateTvl` action (`onboarding_oracle_voting.qnt:338`)
  already lets Apalache drive liquidity to 0 mid-run — exercising the TOCTOU /
  liveness case for free.

## §12 Verification plan (per the formal-verification gate)

- **Foundry property:** a route below floor never appears in
  `getMedianRoutePrice` output; `getPrice` never reverts *solely* because of the
  liquidity gate (legacy fallback always available).
- **Halmos/symbolic:** `_hopTwapAndLiq` over the `splDelta` wrap + div-by-zero.
- **Quint/Apalache:** `inv_median_only_over_liquid_routes`,
  `inv_active_routes_mature`, plus the existing `safety` conjunction.
- **Mutation:** flip `>=`→`>`, `min`→`max`, drop the `splDelta==0` guard, drop
  the cardinality check — confirm each mutant is killed.

## §13 Open decisions

- `MIN_CARDINALITY` value (maps to the "minimum age" intent).
- `minQuoteLiqUsd` initial thresholds per quote token.
- Whether the entry-time gate lives in `_recomputeActiveSet` (re-checked each
  vote) vs. `proposeRoute` only (decided: active-set entry, with a propose-time
  pre-check).

---

# §14 Quote-asset switch governance

**Status:** IMPLEMENTED + tested (gated by `LtvDisco.routeHealthGateEnabled`; quote
governance only engages once an asset's allowed-quote set is non-empty — seeded at
bootstrap). Decisions locked 2026-06-28. Code: `V3PoolSelector.routeTerminalQuote`;
`LtvDisco.{_allowedQuotes,_maybeOpenQuoteWindow,voteQuoteSwitch,resolveQuoteWindow,
_adoptQuote}`; `Oracle.{quoteHasExogenousPrice,resetMedianAnchor,_normalizedRoutePrice}`.
Tests: `test/Stream1/QuoteGovernance.t.sol` (11/11) + targeted mutation
`scripts/targeted-mut-quotegov.sh` (4/4 killed). Quint module
`onboarding_quote_governance.qnt` typechecks + passes `safety` under randomized
model-checking — and it **caught a real bug**: `inv_pending_quote_not_active`
failed because `resolveQuoteWindow` changed the allowed-quote set without
re-filtering the active set, so a SWITCH left routes priced in the now-disallowed
old quote active until the next vote. Fixed by re-running `_recomputeActiveSet`
on adoption (see the FORMAL-MODEL FIX marker in `resolveQuoteWindow`).

## §14.1 Motivation
The §4 floor and the median are denominated in a **quote** token (USDC at genesis). The
protocol may want to migrate an asset's quote — USDC → CDT (its own stablecoin) or USDT —
or allow several quotes at once. Re-basing the pricing unit is higher-stakes than adding a
same-quote route, so it is gated by a capital-at-risk vote rather than raw route weight.

## §14.2 Trigger — no explicit "open" call
A window opens **only when a route whose terminal quote ∉ `allowedQuotes[asset]` would
otherwise enter the top-5 active set** (it already cleared votes + the §4/§5 health gate).
Such a route does NOT become active — it cannot be priced in an un-allowed unit. Instead
`_recomputeActiveSet` opens a 2-week `QuoteSwitchWindow(asset, newQuote)` if none is open
for the asset. **At most one window per asset** at a time; a second new quote simply does
not open a window until the first resolves.

- **terminal quote** = the non-bridge token of the route's LAST hop (1-hop: the non-asset
  token; 2-hop `asset→WETH→quote`: the final token, NOT WETH). Distinct from the §4 hop-0
  `trustedToken`. New helper `V3PoolSelector.routeTerminalQuote(route)`.
- `allowedQuotes[asset]` is seeded at bootstrap with the bootstrap route's quote.

## §14.3 The three-way vote
Disco stakers in `asset` cast weight (each ≤ their Disco-slot stake in the asset) to any of:
- **ADD** — allow `newQuote` alongside existing quotes (multi-quote).
- **SWITCH** — make `newQuote` the SOLE allowed quote (removes the others).
- **VETO** — reject `newQuote` outright.

ADD and SWITCH are **non-exclusive**: a voter may place weight on BOTH (decision locked
2026-06-28). VETO is the opposing camp. Weights are mutable until resolution (re-vote /
withdraw); each per-option weight is capped by the voter's stake.

## §14.4 Quorum + resolution
`quorumBase` = snapshot of total asset Disco-slot stake **at window open** (grief-resistant).
VETO may resolve EARLY the moment it crosses; ADD/SWITCH are evaluated at the deadline:

```
1. vetoTotal   >= 10% * quorumBase   -> REJECT  (newQuote not allowed; route stays inactive)
2. else switchTotal >= 33% * quorumBase -> SWITCH (allowedQuotes = {newQuote}; reset anchor)
3. else addTotal    >= 33% * quorumBase -> ADD    (allowedQuotes += newQuote; reset anchor)
4. else                              -> NOT ADOPTED (newQuote not allowed)
```

SWITCH precedes ADD — the more decisive action wins when both clear 33%.

## §14.5 Multi-quote median normalization (consequence of ADD)
Once an asset has >1 allowed quote, route TWAPs are in different denominations
(`asset/USDC` vs `asset/CDT`) and **cannot be median'd raw**. `getMedianRoutePrice` must
normalize each surviving route to USD before the median:

```
price_usd_i = routeTwap_i * quoteUsdPrice_i   (quoteUsdPrice from the quote's OWN exogenous
                                               oracle — the same trusted price §4 uses)
median over { price_usd_i }
```

Single-quote assets are unaffected (one shared scale factor doesn't move the median), but
normalize unconditionally for uniformity. **Precondition:** a quote cannot be ADDED/
SWITCHED-to unless it has an exogenous USD source in `Oracle` (checked at resolution; else
NOT ADOPTED). Ties §14 to the §4 trusted-price requirement.

## §14.6 Anchor migration
SWITCH — and any resolution that changes the median set / pricing unit — re-bases the
numeric price, so reset `Oracle.lastGoodMedian[asset]` / `lastGoodMedianAt` or the §6
deviation gate rejects the first post-switch read. Cross-organ call from LtvDisco at
resolution.

## §14.7 State + entries (LtvDisco)
```solidity
mapping(bytes32 => mapping(address => bool)) public allowedQuote;        // per asset
struct QuoteWindow {
    address quote; uint64 deadline; bool open;
    uint256 quorumBase; uint256 addTotal; uint256 switchTotal; uint256 vetoTotal;
}
mapping(bytes32 => QuoteWindow) internal _quoteWindow;                    // one per asset
mapping(bytes32 => mapping(address => Vote)) internal _quoteVote;         // per voter (mutable)

function voteQuoteSwitch(bytes32 asset, uint256 addW, uint256 switchW, uint256 vetoW) external;
function resolveQuoteWindow(bytes32 asset) external;   // permissionless; after deadline OR veto crossed
// trigger: inside _recomputeActiveSet, when a new-quote route would enter the top-5.
```

## §14.8 Invariants (`quint/solidity_lift/onboarding_quote_governance.qnt`)
- `inv_pending_quote_not_active` — a route whose terminal quote ∉ allowedQuotes is never active.
- `inv_window_unique_per_asset` — ≤ 1 open window per asset.
- `inv_veto_blocks` — vetoTotal ≥ 10%·base ⇒ outcome REJECT regardless of add/switch.
- `inv_switch_requires_33` — SWITCH ⇒ switchTotal ≥ 33%·base ∧ veto < 10%·base.
- `inv_add_requires_33` — ADD ⇒ addTotal ≥ 33%·base ∧ switch < 33%·base ∧ veto < 10%·base.
- `inv_quote_vote_bounded_by_stake` — each per-option weight ≤ voter stake.
- `inv_allowed_quotes_priceable` — every allowed quote has an exogenous USD source.

## §14.9 Locked knobs
- quorumBase **snapshot at open** (not live).
- **one window per asset**; a 2nd new quote waits.
- VETO **early-resolution** allowed; ADD/SWITCH only at deadline.
- ADD/SWITCH threshold **33% of quorumBase**; VETO **10%**.

## §15 V3 price units and decimal normalization

V3 ticks encode the ratio of token **atomic units**. Before rounding, the
selector converts that ratio to whole output tokens per whole input token,
scaled by `1e18`, using each pool token's `decimals()` value (`uint8`). The
same `_sqrtToPriceCanonical` conversion is used for TWAP ticks and the spot
`sqrtPriceX96` sampled by `routeVolProxy`; `getRouteTwap` and `evalRoute` thus
agree on the canonical price used by Oracle and the route-health gate. No
assumption is made that either token has 18 decimals.

Metadata reads use a fixed 50,000-gas `staticcall` per getter and accept only an
exactly one-word ABI response. Reverting, gas-exhausting, oversized, truncated,
or out-of-range metadata fails closed. The full-precision conversion supports
all `uint8` decimal counts and applies decimal scaling before its single final
floor; a zero-rounded or `uint256`-unrepresentable price returns zero, which
the route scan drops. Two-hop prices compose as `p1 * p2 / 1e18` through an
overflow-checked full-precision ratio; an invalid or overflowing composition
also returns zero without reverting the scan.

Regression coverage: `test/V3RouteDecimalNormalization.t.sol` checks mixed
6/8/18-decimal routes and orientations, two-hop composition, exact fractional
references, decimal values through 255, malformed and hostile metadata,
unrepresentable prices, spot/TWAP parity, and product overflow. The oracle
route-health decision remains port-only; this test does not claim a new Quint
review.
