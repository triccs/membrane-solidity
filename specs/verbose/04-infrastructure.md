# Spec: Infrastructure Layer

> Tama / Verity verbose spec — the second of three artifacts (code, spec,
> proof). Tool-agnostic. Cross-cited to Solidity `file:line`, Lean theorem
> names, and the Rust source where parity is required.

---

## 0. Scope

This document specifies the **infrastructure layer** of the Membrane
Solidity port: the contracts and libraries that every "organ"
(`Cdp`, `LtvDisco`, `Transmuter`, `Auction`, `RevenueDistributor`,
`LiqQueue`, `LiquidationEngine`, `Staking`, `Governance`, `Acquisition`,
`Debt`, `Vesting`, `SystemDiscounts`, `PointsSystem`) imports.

The five concrete artifacts in scope:

| Artifact | File | Role |
|---|---|---|
| `Oracle` | `contracts/Oracle.sol` | 2-tier UV3-TWAP + operator-fallback price oracle. |
| `TwalOracle` | `contracts/TwalOracle.sol` | Time-weighted average **liquidity** oracle (ring buffer). |
| `Collateral` | `contracts/Collateral.sol` | Per-asset registry; the only place `assetExists`, `temp_ltv`, `onboarding_window_end` live. |
| `MembraneAccessControl` | `contracts/lib/AccessControl.sol` | Two-role split + 14d+2d timelocked config changes. |
| `MembraneMath` | `contracts/lib/Math.sol` | The 7 Lean-proved arithmetic helpers. |
| `MembraneConstants` | `contracts/lib/Constants.sol` | Code-immutable hard caps and time floors. |
| `MembraneToken` + `Tokenfactory` | `contracts/lib/Tokenfactory.sol` | Mint/burn-able ERC20 with role gating; safe send/pull helpers. |
| `IPhaseD.sol` | `contracts/interfaces/IPhaseD.sol` | Canonical cross-organ interface bundle. |

The infrastructure layer enforces three top-level invariants for the
whole protocol:

1. **Price safety** — no consumer of `Oracle.getPrice` proceeds without
   the price passing the per-asset `whenPriceSafe(asset)` guard.
2. **Hard caps** — every admin-set parameter validates against
   `MembraneConstants.MAX_*` at the call site. The hard caps are
   `constant` (not `immutable`, not storage), so an admin cannot rewrite
   them. Reference: `specs/CAPITAL_LOSS_SURFACE.md`, mitigation tag
   `Mit_HardCap`.
3. **Owner / governance distinct** — `owner != governance` enforced at
   `_initAccessControl` (Solidity `lib/AccessControl.sol:106`) and on
   every owner-or-governance update (`lib/AccessControl.sol:121, 149`),
   matching `quint/lib/access_control.qnt:inv_owner_governance_distinct`.

The infrastructure layer is the **only** layer that has the right to
revert based on configuration; organs delegate validation upward.

---

## 1. `Oracle`

### 1.1 Mission

Resolve a per-asset spot price (18-decimal fixed point) AND certify that
the price is safe to consume in a state-changing call. The certification
half is the load-bearing surface — getting a number is cheap; gating on
its trustworthiness is the safety property.

Resolution drops Chainlink per port directive
(`Oracle.sol:11-16` NatSpec). The protocol routes through:

```
        ┌──────────────────────────────────────────────┐
        │ Tier 1 (primary): Uniswap V3 TWAP            │
        │   pool.observe([twapSecs, 0])                │
        │   "fresh" by construction                    │
        ├──────────────────────────────────────────────┤
        │ Tier 2 (fallback): operator-supplied price   │
        │   bounded by fallbackStalenessS              │
        │   ≤ MembraneConstants.MAX_ORACLE_STALENESS_S │
        └──────────────────────────────────────────────┘
                          ↓
                    `whenPriceSafe`
                    asset gate (per-call)
                          ↓
                resolved 18-decimal price
```

### 1.2 State

| Field | Type | Source | Semantics |
|---|---|---|---|
| `sources` | `mapping(bytes32 => OracleSource)` | `Oracle.sol:74` | Per-asset source config. `uniswapPool == 0` ⇔ unconfigured. |
| `fallbackPrices` | `mapping(bytes32 => PriceTuple)` | `Oracle.sol:75` | Operator-published `(price, updatedAt, valid)`. |
| `circuitBreaker` | `mapping(bytes32 => bool)` | `Oracle.sol:76` | Per-asset trip flag. `true` ⇒ `whenPriceSafe` reverts. |
| `oracleFactory` | `address` | `Oracle.sol:86` | PORT-ONLY (autonomous adapter-wiring, AAW-A1). The canonical `OracleTemplateFactory`; `setAdapterSource` accepts ONLY adapters this factory minted (`isAdapter`). Owner-set, launch-window only (dies at renounce). See §1.11 and `specs/AUTONOMOUS_COLLATERAL.md` §12. |
| `adapterSource` | `mapping(bytes32 => address)` | `Oracle.sol:91` | PORT-ONLY (AAW-A2). Per-asset AUTHORITATIVE adapter price source (share-wrapped 4626 collateral). When set, `getPrice`/`isPriceSafe` delegate to it and DO NOT fall through to routes/legacy — fail-closed (memo R2). |
| `fallbackStalenessS` | `uint256` | `Oracle.sol:82` | Window after which the fallback is unusable. |
| `maxDeviationPct` | `uint256` | `Oracle.sol:83` | Max allowed cross-tier disagreement before `OracleSourcesDisagree`. |
| `cbTripThresholdPct` | `uint256` | `Oracle.sol:84` | Threshold above `maxDeviationPct` at which the circuit breaker auto-trips. |
| `MIN_TWAP_SECS` | `uint32 constant = 300` | `Oracle.sol:153` | Floor on `OracleSource.twapSecs` (OR-7 fix). |
| `MIN_TICK` / `MAX_TICK` | `int24 constant` | `Oracle.sol:145-146` | Verbatim from `TickMath`. |

The `OracleSource` struct (`Oracle.sol:55-61`):

```solidity
struct OracleSource {
    IUniswapV3Pool uniswapPool;   // REQUIRED. address(0) ⇒ unconfigured.
    uint32 twapSecs;              // ≥ MIN_TWAP_SECS
    bool uniswapInverted;         // quote ordering
    uint8 decimals;               // asset native decimals
    bool isUsdPar;                // caps resolved price at $1 (1e18)
}
```

The `PriceTuple` struct (`Oracle.sol:64-68`):

```solidity
struct PriceTuple {
    uint256 price;
    uint256 updatedAt;
    bool valid;
}
```

### 1.3 Entry points

| Function | Visibility | Auth | Side effects |
|---|---|---|---|
| `addAsset(asset, src)` | external | `onlyOwner` | Inserts `sources[asset] := src`. |
| `editAsset(asset, src)` | external | `onlyOwner` | Replaces `sources[asset]`. |
| `removeAsset(asset)` | external | `onlyOwner` | `delete sources[asset]`. |
| `setFallbackPrice(asset, price)` | external | `onlyGovernance` | Updates `fallbackPrices[asset]`; auto-trips circuit breaker on `dev > cbTripThresholdPct`. |
| `tripCircuitBreaker(asset, _hint)` | external | none (permissionless) | Trips only if **on-chain UV3** deviates from cached fallback by `> cbTripThresholdPct`. |
| `resetCircuitBreaker(asset)` | external | `onlyGovernance` | Clears `circuitBreaker[asset]`. Does NOT clear the fallback. |
| `forceClearFallback(asset)` | external | `onlyGovernance` | OR-6 escape — wipes `fallbackPrices[asset]`. |
| `setRouteOracle(asset, Route[5] active)` | external | `onlyLtvDisco` | **Stream 1.** Stores top-5 V3 routes for autonomously-onboarded assets. Re-validates `twapSecs ≥ MIN_TWAP_SECS` per route. (`Oracle.sol:687`.) |
| `setLtvDisco(addr)` | external | `onlyOwner` | **Stream 1.** Wires the `onlyLtvDisco` caller for `setRouteOracle`. |
| `setOracleFactory(factory)` | external | `onlyOwner` | **PORT-ONLY (AAW-A1, `Oracle.sol:249`).** Wires the canonical adapter factory. Reverts `ZeroAddress`. Launch-window only. |
| `setAdapterSource(asset, adapter)` | external | `onlyOwner` | **PORT-ONLY (AAW-A2, `Oracle.sol:259`).** Wires a factory-minted adapter as the AUTHORITATIVE source for `asset`. Reverts `FactoryNotSet` if no factory, `NotFactoryAdapter(adapter)` if `!factory.isAdapter(adapter)`. Launch-window only. |
| `_applyConfigChange(fieldId, bytes)` | internal override | `executeConfigChange` flow | Three fields: `oracle.fallback_staleness_s`, `oracle.max_deviation_pct`, `oracle.cb_trip_threshold_pct`. |
| `getPrice(asset)` | external view | `whenPriceSafe` | Returns `(price, freshestTimestamp)`. **STEP GP-0.5 (`Oracle.sol:427-437`):** if `adapterSource[asset] != 0`, delegate to `IOracleSource(adapter).readPrice`; `ok == false` ⇒ `revert PriceUnavailable` (fail-closed, NO fallthrough). Else dispatches to `getMedianRoutePrice` (routes) then the legacy tier. |
| `getMedianRoutePrice(asset)` | public view | none | **Stream 1.** Median TWAP across the 5 active routes for `asset`. (`Oracle.sol:730`.) |
| `getRawPrices(asset)` | external view | none | Returns `(uv3PriceTuple, fbPriceTuple)`. |
| `isPriceSafe(asset)` | external view | none | The non-revert version of `whenPriceSafe`. **STEP IPS-0.5 (`Oracle.sol:526-533`):** if `adapterSource[asset] != 0`, return the adapter's `ok` bool directly (no fallthrough). |

The `whenPriceSafe(asset)` modifier (`Oracle.sol:181-184`) is the
load-bearing safety surface. It dispatches to `_enforcePriceSafe`
(`Oracle.sol:413-432`), which enforces:

```
require ¬circuitBreaker[asset]                  ── else CircuitBreakerTripped
require _isConfigured(sources[asset])           ── else UnknownAsset
let (uv3, fb) := _readAllTiers(asset)
let fbUsable  := fb.valid ∧ _isFresh(fb.updatedAt, now, fallbackStalenessS)
require uv3.valid ∨ fbUsable                    ── else PriceStale
require ¬(uv3.valid ∧ fbUsable) ∨
        _deviationPct(uv3.price, fb.price) ≤ maxDeviationPct  ── else OracleSourcesDisagree
```

### 1.4 The 3-tier (actually 2-tier) fallback as a `pure` function

Per the port directive, Chainlink is dropped. The resolver
`_resolvePrice` (`Oracle.sol:394-407`) is therefore 2-tier and `pure`:

```
_resolvePrice(uv3, fb, nowTs, fallbackStaleness) =
    if uv3.valid                                            then uv3.price
    else if fb.valid ∧ _isFresh(fb.updatedAt, nowTs, ...)    then fb.price
    else revert PriceUnavailable
```

The function is `pure` (zero storage reads); it operates on already-read
tuples passed by `_readAllTiers`. This separation is deliberate: it lets
the verification framework reason about the resolver in isolation from
the storage layout. The proof obligation is:

```
∀ uv3 fb nowTs s.
  uv3.valid → _resolvePrice(uv3, fb, nowTs, s) = uv3.price
  ¬uv3.valid ∧ fb.valid ∧ _isFresh(fb.updatedAt, nowTs, s)
        → _resolvePrice(uv3, fb, nowTs, s) = fb.price
  ¬uv3.valid ∧ (¬fb.valid ∨ ¬_isFresh(...))
        → _resolvePrice(...) reverts PriceUnavailable
```

The "fresh by construction" property of UV3 is the conceptual core:
`_readUniswap` (`Oracle.sol:444-499`) sets `out.updatedAt = block.timestamp`
in the same call that it sets `out.valid = true`, so any caller that
sees `uv3.valid = true` has an `updatedAt` equal to `now`. There is no
stale-UV3 path; UV3 either revert-swallows inside the `try/catch`
(yielding `valid = false`) or returns a fresh observation.

### 1.5 Three distinct deviation errors

Per `Oracle.sol:34-37` NatSpec, the contract carefully distinguishes:

| Error | Where it fires | Predicate |
|---|---|---|
| `FallbackPriceJumpTooLarge` | `setFallbackPrice` | `prev.valid ∧ _deviationPct(price, prev.price) > maxDeviationPct` |
| `DeviationBelowTripThreshold` | `tripCircuitBreaker` | `_deviationPct(uv3.price, prev.price) ≤ cbTripThresholdPct` (refuses a trip with insufficient evidence) |
| `OracleSourcesDisagree` | `whenPriceSafe` runtime | UV3 and fallback both fresh, drift `> maxDeviationPct` |

The semantic gap between `cbTripThresholdPct` and `maxDeviationPct` is
the **trip headroom** — the disagreement must exceed `maxDeviationPct`
(otherwise the consumer modifier would already revert) AND exceed
`cbTripThresholdPct` (otherwise we don't have enough confidence to trip
the breaker permanently). The constraint
`cbTripThresholdPct ≥ maxDeviationPct` is enforced at the constructor
(`Oracle.sol:169-171`), at `setFallbackPrice`-driven auto-trip implicitly,
and at every `_applyConfigChange` write
(`Oracle.sol:327-329, 335-337`).

### 1.6 OR-5 fix — `tripCircuitBreaker` re-reads UV3 on-chain

The original signature `tripCircuitBreaker(asset, observedPrice)` let any
caller fabricate `observedPrice` and trip the breaker at zero cost,
producing an indefinite DoS on any asset. The fix
(`Oracle.sol:230-286` NatSpec + body):

1. The `observedPrice` parameter is kept for ABI compatibility but
   renamed `_unusedObservedPriceHint` and never read.
2. The function re-reads UV3 inside the call via `_readUniswap`.
3. If UV3 is down (`!uv3.valid`), revert `NoUniswapObservation` —
   without an on-chain attested observation, no trip can be justified.
4. Deviation is computed against the cached fallback (which must exist
   — `prev.valid` required).

The new attestation chain: caller → contract → UV3 pool → tick math →
`_deviationPct` → trip. The caller is no longer a trust root.

### 1.7 OR-6 fix — `forceClearFallback`

After a real ≥10% market move, the per-update deviation gate in
`setFallbackPrice` blocks a correctly re-anchored price. The escape
(`Oracle.sol:296-310`):

- Governance calls `forceClearFallback(asset)`.
- `fallbackPrices[asset]` deleted ⇒ next `setFallbackPrice` treated as
  first-time set (no deviation gate).
- Circuit breaker is independently reset via `resetCircuitBreaker` so
  the governance committee can sequence (clear → publish → reset).

### 1.8 OR-7 fix — `MIN_TWAP_SECS = 3600` (Phase O Stream 1)

A 1-second TWAP collapses into a spot read (flash-loan-manipulable).
`_validateSource` (`Oracle.sol:611-612`) enforces:

```
require src.twapSecs != 0           ── else InvalidTwapWindow
require src.twapSecs ≥ MIN_TWAP_SECS ── else TwapWindowBelowMin
```

Bumped 300 → **3600** (1 hour) in Phase O Stream 1
(`Oracle.sol:156`). The proof obligation post-bump is invariance
under window extension: `_readUniswap` is monotone-correct for any
`twapSecs ≥ MIN_TWAP_SECS`.

### 1.9 Route-mode pricing (Phase O Stream 1 — unified cascade)

`Oracle.getPrice(asset)` is a single entry-point with a three-step
cascade. Phases O.1.A and O.1.B are now **landed**; O.1.C-revisit-if-needed
is the only remaining tracked item.

**Cascade order** (`Oracle.sol:365-421`):

1. **Median-of-survivor-routes.** If a route set exists
   (`_routeSets[asset].count > 0`) the resolver calls `_tryMedian` —
   an external self-call wrapper around `getMedianRoutePrice` that
   catches the `NoRouteSurvivors` revert. The wrapped call iterates
   the 5 active routes and collects only those whose TWAP read is
   non-zero (`getRouteTwap > 0`). A new error `NoRouteSurvivors(asset)`
   fires iff every route reverts; `_tryMedian` swallows it and the
   resolver falls through.

2. **Deviation gate against `lastGoodMedian`.** When `_tryMedian`
   succeeds AND `lastGoodMedian[asset] != 0`, the new median is
   compared against the anchor via `_deviationPct`. A drift exceeding
   `maxDeviationPct` forces the resolver to fall through to the legacy
   path rather than return a freshly-manipulated reading. The anchor
   is bootstrapped to 0 (so the first successful read always returns
   the live median) and advanced by the permissionless
   `commitMedianPrice(asset)` mutator (`Oracle.sol:861`).

3. **Legacy 2-tier path.** If the median path is empty, missing, or
   blocked by the deviation gate, `getPrice` falls through to the
   pre-Stream-1 single-source path: `_enforcePriceSafe` + `_resolvePrice`
   over `(uv3, fallback)`. For genesis / owner-configured assets this
   is the only path. For route-mode assets it is the fallback.

4. **Tail-end revert distinction.** When neither path produces a
   usable price the resolver distinguishes:
   - `UnknownAsset(asset)` — no route set AND no legacy source
     configured (true config bug).
   - `PriceUnavailable(asset)` — at least one path was configured but
     none resolved (transient oracle failure that may recover).
   External callers can switch on the error type to decide whether to
   retry or alert operators.

**Cross-organ pricing entry-points** (Phase O.1.A / O.1.B):

- `setRouteOracle(asset, Route[5] activeRoutes, uint32 twapSecs) external onlyLtvDisco`
  (`Oracle.sol:781`) — LtvDisco pushes the top-5 active routes after
  every vote-driven recompute. Each route's `twapSecs ≥ MIN_TWAP_SECS`
  is re-validated on receipt.
- `getMedianRoutePrice(asset) public view returns (uint256)`
  (`Oracle.sol:831`) — median TWAP across the **surviving** routes.
  Reverts `NoRouteSurvivors` when a route set exists but every route's
  TWAP read failed.
- `commitMedianPrice(asset) external nonReentrant`
  (`Oracle.sol:861`) — permissionless updater that advances
  `lastGoodMedian[asset]` + `lastGoodMedianAt[asset]`. Used as the
  deviation anchor in `getPrice` / `isPriceSafe`.
- `lastGoodMedian` / `lastGoodMedianAt` public maps
  (`Oracle.sol:753-754`) — bootstrapped to 0; updated only via
  `commitMedianPrice`. A 0 anchor means "no prior reading" — the
  deviation gate becomes a no-op for first reads.
- `isPriceSafe(asset)` — no-revert mirror of the unified cascade.
  Returns `true` iff either the median path is available within the
  deviation gate, or the legacy 2-tier path would not trip
  `_enforcePriceSafe` (`Oracle.sol:454-482`).

**Genesis-asset graduation (Phase O.1.B):**
constructor-onboarded genesis assets are not bootstrapped on Disco by
default — their oracle path is owner-configured single-pool. Owner can
flip them to votable via `Collateral.markGenesisAssetsVotable(assets)`
(`Collateral.sol:314`), which forwards to
`LtvDisco.markAssetsBootstrapped(assets)` (`LtvDisco.sol:2638`).
Idempotent — already-bootstrapped assets are silently skipped.

**Tests landed:** `test/Stream1/UnifiedPricePath.t.sol` exercises the
five canonical branches: survivor-median, all-routes-fail-legacy-fresh,
all-routes-fail-legacy-stale, deviation-gate-falls-through, and
genesis-graduates-to-median-after-vote.

**Tracked:** `audit/STREAM1-O1AB.md`. Pending follow-up is O.1.C-revisit:
the `oracleSyncDiverged` flag + `pokeOracleSync` retry path landed in
Phase O.1.C; if monitoring reveals operational gaps we revisit.

### 1.9 Cross-organ consumption (the `IOracleMin` interface)

The CDP / LtvDisco / Auction consume the Oracle through a minimal
interface declared locally inside `Cdp.sol`:

```solidity
function getPrice(bytes32 asset) external view returns (uint256, uint256);
function isPriceSafe(bytes32 asset) external view returns (bool);
```

Consumption pattern (`Cdp.sol:1639`):

```solidity
if (!oracle.isPriceSafe(denom)) revert PriceUnsafe(denom);
```

Defensive try/catch pattern (`Cdp.sol:1893-1900`, `_creditPriceForController`):

```solidity
try oracle.isPriceSafe(denom) returns (bool safe) {
    if (!safe) return 0;
    // …
} catch {
    return 0;  // oracle reverted → treat as unsafe, don't propagate
}
```

The `_safeDiscoLtv` (`Cdp.sol:1942`) pattern is the same shape applied
to Disco's `queryAverageLTV` — a malformed remote view never reverts the
CDP path; it falls back to a conservative value.

### 1.10 Oracle invariants

Sourced from `contracts/invariants/OracleInvariants.sol`.

| ID | Statement | Cost class | Fail mode |
|---|---|---|---|
| `inv_staleness_capped` | `0 < fallbackStalenessS ≤ MAX_ORACLE_STALENESS_S` | cheap | revert |
| `inv_max_deviation_capped` | `maxDeviationPct ≤ MAX_PRICE_DEVIATION_PCT` | cheap | revert |
| `inv_trip_threshold_at_least_max_deviation` | `cbTripThresholdPct ≥ maxDeviationPct` | cheap | revert |
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | revert |
| `inv_no_unilateral_capital_loss_path_OR` | conjunction of the four above | composite | revert |

All four are configuration-level invariants — they are preserved by
construction at every owner/governance write that touches the relevant
field. No runtime check is needed inside `getPrice`.

### 1.11 Autonomous oracle-adapter stack (AAW — PORT-ONLY)

**PORT-ONLY.** No Rust counterpart. Design memo of record:
`docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md` (2026-08-23); canonical spec
`specs/AUTONOMOUS_COLLATERAL.md` §12; registered in
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`. This stack prices yield-bearing
"unwrap" collateral (sUSDS / syrupUSDC / scrvUSD) that has NO deep UniV3 pool of
its own, as `share-rate × underlying-USD-price` — the underlying leg is routed
through the EXISTING Oracle path (§1.9), only the share exchange-rate is read
from the venue.

**Contracts** (`contracts/oracle/`):

| Contract | Role |
|---|---|
| `Adapter4626Base` (abstract, `IOracleSource`) | The pricing primitive. Two abstract venue hooks (`_readRawRateWad`, `_probeRealizable`); everything else — growth clamp, anchor, underlying-price assembly — lives here. `readPrice(asset)` is `view` (consumers staticcall `Oracle.getPrice`); permissionless `poke()` heartbeat advances the clamp anchor and emits. `sourceKind() == 3` (4626 share-unwrap). |
| `Erc4626UnwrapAdapter` (concrete) | Standard ERC-4626 vault. Rate = `convertToAssets(1 share)` normalised to 1e18; realizability probe compares vs `previewRedeem(1 share)` within `redeemDivergenceToleranceWad`. All params immutable; `_initAnchor()` is the last constructor line. |
| `ExpirySeriesAdapter` (concrete, ESA) | Prices ONE Pendle PT as `ptToAssetRate(market, twapDuration) × Oracle.getPrice(underlyingDenom)`. Pre-expiry the rate must sit inside the linear-discount band `[ONE − maxImpliedRatePerSecWad·t, ONE − baselineRatePerSecWad·t]` (`t` = seconds to `ptExpiry`); a read outside the band is `(0, false)` — FAIL CLOSED, never clamped-and-served (ESA-A1, ESA-R1/R2 — kills both the Notional-Exponent overvalued-PT direction and the Morpho PT-reUSD implied-rate-crush direction). Post-expiry the band is OFF — `getPtToAssetRate` is Pendle's own syIndex-adjusted redemption accounting (ESA-R3). Base-class identification: `maxYieldPerSecondWad := maxImpliedRatePerSecWad` (the pull-to-par slope, ESA-R6); `redeemDivergenceToleranceWad := 0` (unused — realizability is `getOracleState` cardinality/readiness, ESA-R6). `isMember(denom, boundSy)` is the R10(iii) curated family-membership predicate (raw staticcall, `returndata.length == 32` gated, decode only after — ESA-A2, ESA-R5). `sourceKind() == 4`; `canBePrimary() == true`. |
| `OracleTemplateFactory` (`IOracleTemplateFactory`) | Mints adapters from a template set sealed by a one-way `freezeRegistration()` latch. **REGISTERING** a template kind is owner launch-wiring (dies at freeze); **DEPLOYING** through a registered template is PERMISSIONLESS. `deployErc4626Unwrap` takes DATA-only params. `deployExpirySeries(market)` (ESA-R4/R7) takes ONLY the market address: the SY/PT are machinery-resolved off `market.readTokens()`, `PENDLE_PY_LP_ORACLE` / `MIN_TWAP_SECS` / `MAX_IMPLIED_RATE_PER_SEC_WAD_CAP` are template-fixed constants, and the band `{underlyingDenom, twapDuration, baselineRatePerSecWad, maxImpliedRatePerSecWad}` is CURATED per-SY via the freeze-gated, owner-only `setSeriesBandConfig` (reverts `NoBandConfig(sy)` if the SY has no curated entry) — DFK-17: no ESA-A1 safety parameter is ever caller-supplied. Deploy then runs the freshly minted adapter's OWN `isMember` on the resolved PT and reverts `MachineryCheckFailed(pt)` on failure (ESA-R7 deploy-time self-check; documented residual: a fake market naming a REAL PT still deploys, contained today by owner-reviewed `Oracle.setAdapterSource` wiring, AAW-A2 WIN). Every mint is recorded in `isAdapter`, the gate `Oracle.setAdapterSource` consults. Owner is a single immutable admin whose only powers all precede the freeze. `ExpirySeries` (`TemplateKind` value 1) is the renamed, now-deployable former `PtLinearDiscount` reserved slot. |

**Interfaces** (`contracts/interfaces/`): `IOracleTemplateFactory` (the
`isAdapter` gate), `IOracleView` (the read-only `getPrice`/`isPriceSafe` slice
adapters consult for the underlying leg), `IERC4626Rate` (hand-declared 4626
read surface — an L0 UNVERIFIED-ASSUMPTION boundary, every read try/catch'd).
`contracts/interfaces/pendle/`: `IPPYLpOracle` (`getPtToAssetRate`,
`getOracleState` — typed try/catch, TRUSTED deploy-verified infra per
ESA-R4), `IPMarketMinimal` (`readTokens`), `IPPrincipalTokenMinimal`
(`expiry`, `isExpired`) — the last two are also consulted raw-staticcall-only
inside `isMember` per ESA-R5/R10(iii) (§1.11.1).

### 1.11.1 `ExpirySeriesAdapter` — band model, trust tiers, deploy self-check (ESA)

Design record: `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md` (ESA-R1..R7, 2026-08-25).
Loss rows: `specs/CAPITAL_LOSS_SURFACE.md` §ESA (ESA-A1 band/window params,
ESA-A2 curated SY binding + vendor-selector data). Parent rulings:
`docs/DFK-D1-DECISION-BRIEF.md` (option C), `docs/DISCO-FAMILY-KEYING-DESIGN.md`
R7–R10 + DFK-17.

**Band (ESA-R1/R2).** `price = ptToAssetRate(market, twapDuration) ×
Oracle.getPrice(underlyingDenom)`. Pre-expiry, `ptToAssetRate` must lie in
`[floorWad, ceilingWad]` where `ceilingWad = ONE − baselineRatePerSecWad·t`,
`floorWad = ONE − maxImpliedRatePerSecWad·t`, `t = ptExpiry − block.timestamp`
(edges saturate to 0 on underflow, not revert). A breach returns `(0, false)`
— for an adapter-sourced asset `Oracle.getPrice`/`isPriceSafe` have no
fallthrough (STEP GP-0.5/IPS-0.5, §1.9), so both borrows AND liquidations
halt until the band clears. Serving a clamped price was explicitly rejected
(ESA-R2): a floored price still exceeds what a liquidator could realize, and
a ceiling-clamped price still accepts an overvalued PT for new debt.

**Post-expiry (ESA-R3).** Band is OFF; `getPtToAssetRate` is redemption
accounting (stored `pyIndex`, syIndex-adjusted) and is served as-is, since the
t=0 floor of `ONE` would wrongly force a syIndex-degraded SY to par. Member
retirement off `isExpired()` (probe failure ⇒ reports expired, fail toward
retired) is core-side (DFK-11).

**Trust tiers (ESA-R4, R9-am).** TEMPLATE-FIXED CODE: the 5-address Pendle
yield-contract factory allowlist (`FACTORY_LEGACY`/`V3`–`V6`,
`ExpirySeriesAdapter.sol:116-120`, verified against
`pendle-core-v2-public deployments/1-core.json` 2026-08-25) and
`PENDLE_PY_LP_ORACLE` (deterministic cross-chain address, factory constant).
CURATED DATA: `seriesBandConfig[sy]` — owner-seeded pre-freeze via
`setSeriesBandConfig`, never caller-supplied at `deployExpirySeries` time.

**`isMember` under R10(iii) (ESA-R5, ESA-A2).** `isMember(denom, boundSy)`
checks `token.SY() == boundSy` ∧ `token.factory() ∈ allowlist` ∧
`factory.isPT(token)`, EVERY probe a raw `staticcall` with an explicit
`returndata.length == 32` gate, decoded only after — NOT typed try/catch,
which would not catch a returndata-decode failure from a malicious fallback.
A malformed 32-byte payload reverts the whole predicate (fail-closed: the
binding simply cannot complete). Min-only aggregation (R10(i)) and
first-member-inherits-nothing (R10(ii)) are registry/core-side, not this
adapter.

**Deploy self-check + residual (ESA-R7).** `deployExpirySeries` runs the
fresh adapter's own `isMember` against the market-resolved PT before setting
`isAdapter[adapter] = true`; a caller-supplied fake market naming a fake PT
reverts `MachineryCheckFailed(pt)`. RESIDUAL (documented, not fixed this
branch): a fake market naming a REAL PT still deploys with attacker-steered
(band-bounded) rate reads — contained by owner-reviewed `setAdapterSource`
wiring (AAW-A2 WIN) until permissionless wiring adds a
`marketFactory.isValidMarket` gate.

**Invariants.**
- Band breach (pre-expiry) ⇒ `_readRawRateWad` returns `(0, false)`; never a
  clamped/served price outside `[floorWad, ceilingWad]`.
- `isMember` returns `false` (never reverts on ordinary bad input) except on
  a malformed-but-length-32 decode failure, which reverts by design.
- `setSeriesBandConfig` and `registerTemplate(ExpirySeries)` both die at
  `freezeRegistration()` — no curated safety parameter or template kind can
  be introduced post-freeze.
- `deployExpirySeries` never sets `isAdapter[adapter] = true` unless the
  adapter's own `isMember` accepted the resolved PT.

Cross-references: §1.9 (adapter fail-closed consumption), §1.11 (adapter
family table), §12 `ADP-3`..`ADP-6` (verification obligations), Appendix B
(file index).

**Safety model** (mirrors the Oracle median-anchor pattern): (1) GROWTH CLAMP —
the share rate may rise no faster than `lastAcceptedRate × (1 +
maxYieldPerSecondWad × elapsed)`; a donation/inflation spike is clamped to the
ceiling (never reverts); DOWNWARD moves pass instantly (under-pricing is the
safe direction, liquidation-safe). (2) REALIZABILITY PROBE — `previewRedeem`
must track `convertToAssets` within `redeemDivergenceToleranceWad`, else
`readPrice` returns `ok = false` (the same skip-never-zero contract
`IOracleSource` defines). (3) VIEW/HEARTBEAT SPLIT — the view path clamps LIVE
against the stored anchor; `poke()` advances it (and won't advance while the
probe is failing).

**Trust model (memo R1).** Factory MINTING is permissionless; adapter WIRING
(`Oracle.setAdapterSource` / `setOracleFactory`) is owner launch-gated and dies
at renounce. A wired adapter is authoritative and fail-closed (memo R2, STEP
GP-0.5/IPS-0.5, §1.3). This reconciles `DISCO-FAMILY-KEYING-DESIGN.md` DFK-17:
caller-supplied clamp params are owner-reviewed at wire time precisely because
wiring is owner-gated; DFK-17 binds the FUTURE permissionless `setAdapterSource`
of the family-keying workstream, not this launch build.

---

## 2. `TwalOracle`

### 2.1 Mission

Maintain a **time-weighted average liquidity** estimate for each
registered asset, sampled piggy-back from routine writes against the
configured Uniswap V3 pool. The output is consumed by Collateral
borrow caps, LtvDisco discount calibration, and Auction sizing — never
as a price.

The Quint spec (`quint/shared/twal_oracle.qnt:89-107`) uses an
arithmetic-mean simplification with a per-pool unbounded list. The
Solidity port upgrades to a **true time-weighted average** over a
**bounded circular buffer**.

### 2.2 Port-decision diffs vs Quint

Per `TwalOracle.sol:31-58` NatSpec, the port makes five decisions:

1. **Buffer cap 1440 → 48.** 24h at 30-min buckets. Tuned for on-chain
   storage cost; 30-day windows are not an L1 use case.
   `TwalOracle.sol:67 BUFFER_CAP = 48`.
2. **Two-write rotation.** `recordObservation` advances `head[asset]`,
   writes `_observations[asset][head]`, marks `count[asset]` (saturating
   at `BUFFER_CAP`).
3. **True time-weighted average.** Per sample, weight =
   `next.timestamp − this.timestamp` (final sample weighted by
   `now − last.timestamp`), clipped at `cutoff = now − lookbackSeconds`.
4. **Registered-writer auth.** Owner-managed set; bucket-dedup is the
   spam guard.
5. **No rate-assurance hook.**

### 2.3 State

| Field | Type | Semantics |
|---|---|---|
| `BUFFER_CAP` | `uint256 constant = 48` | Ring-buffer capacity. |
| `SAMPLE_BUCKET_S` | `uint256 constant = 1800` | 30-min bucket. Dedup granularity. |
| `DEFAULT_TWAL_WINDOW_S` | `uint256 constant = 30 days` | Default lookback for `queryTwal`. |
| `_observations` | `mapping(bytes32 => Observation[48])` | The ring. |
| `head` | `mapping(bytes32 => uint256)` | Index of most-recent write. |
| `count` | `mapping(bytes32 => uint256)` | Saturating slot occupancy ≤ `BUFFER_CAP`. |
| `assetRegistered` | `mapping(bytes32 => bool)` | Asset must be registered before any append. |
| `isWriter` | `mapping(address => bool)` | Registered-writer set. |

The `Observation` struct (`TwalOracle.sol:88-91`):

```solidity
struct Observation {
    uint64 timestamp;
    uint192 liquidity;   // packed into a single 32-byte slot
}
```

### 2.4 Entry points

| Function | Visibility | Auth | Side effects |
|---|---|---|---|
| `registerAsset(asset)` | external | `onlyOwner` | Sets `assetRegistered[asset] := true`. |
| `addWriter(writer)` | external | `onlyOwner` | Adds to `isWriter`. |
| `removeWriter(writer)` | external | `onlyOwner` | Removes from `isWriter`. |
| `recordObservation(asset, liquidity)` | external | `isWriter[caller] ∨ caller == owner ∨ caller == governance` | Appends; bucket-dedup no-op if same bucket. |
| `getTimeWeightedAverageLiquidity(asset, lookback)` | external view | none | Returns TWAL or reverts on unregistered / zero lookback. |
| `queryTwal(asset)` | external view | none | Defaulted at `DEFAULT_TWAL_WINDOW_S`. |
| `observationAt(asset, i)` | external view | none | Inspect a single slot. |
| `latestObservation(asset)` | external view | none | `(head.ts, head.liq)` or `(0, 0)`. |
| `_applyConfigChange(_)` | internal pure override | — | Always reverts `UnknownConfigField` — no timelocked fields. |

### 2.5 TWAL math (proof-relevant)

The `_twal(asset, nowTs, cutoff)` helper (`TwalOracle.sol:301-344`)
walks newest→oldest:

```
let h := head[asset]; let c := count[asset]
let weightedSum := 0; totalWeight := 0; nextTs := nowTs
for i in 0..c:
    idx := (h + BUFFER_CAP - i) mod BUFFER_CAP
    o   := _observations[asset][idx]
    if o.ts ≥ nextTs: continue          ── defensive against clock skew
    startTs := max(o.ts, cutoff)
    dt      := nextTs - startTs
    if dt > 0:
        weightedSum += o.liquidity * dt
        totalWeight += dt
    if o.ts ≤ cutoff: break             ── older entries outside window
    nextTs := o.ts
if totalWeight == 0: return 0
return weightedSum / totalWeight
```

Verification obligations:

- **TWAL-1 (well-formed):** for any monotone-timestamp ring,
  `_twal` returns a value ≤ `max_{i in window} liquidity_i`.
- **TWAL-2 (zero on empty):** `count[asset] == 0 → _twal(...) = 0`.
- **TWAL-3 (windowing):** for any `cutoff ≥ nowTs`, `totalWeight = 0`
  ⇒ result is 0 (no in-window samples).
- **TWAL-4 (overwrite safety):** after `BUFFER_CAP + k` writes, the
  ring's oldest `k` writes are correctly overwritten and the head
  pointer is `(BUFFER_CAP + k - 1) mod BUFFER_CAP`.

### 2.6 Bucket-dedup property

The append loop (`TwalOracle.sol:199-236`):

```
if c > 0:
    let last := _observations[asset][head[asset]]
    if last.timestamp / SAMPLE_BUCKET_S == nowTs / SAMPLE_BUCKET_S:
        emit ObservationSkipped; return
```

Invariant: for all `i ≠ j` valid slot indices,
`observations[asset][i].timestamp / SAMPLE_BUCKET_S ≠ observations[asset][j].timestamp / SAMPLE_BUCKET_S`.

This is the Solidity port of
`quint/shared/twal_oracle.qnt:163-169 inv_at_most_one_sample_per_bucket`.

### 2.7 Invariants

Lifted from `quint/shared/twal_oracle.qnt:159-180`. Note the
`contracts/invariants/TwalOracleInvariants.sol` file is not yet present;
the port plan lifts the four properties directly from the Quint module:

| ID | Statement | Source | Cost class |
|---|---|---|---|
| `inv_buffer_capped` | `∀ asset. count[asset] ≤ BUFFER_CAP` | `twal_oracle.qnt:159-160` | cheap (saturating arithmetic) |
| `inv_at_most_one_sample_per_bucket` | per §2.6 | `twal_oracle.qnt:163-169` | quadratic — FV only |
| `inv_owner_governance_distinct` | `owner ≠ governance` | `twal_oracle.qnt:172-173` | cheap |
| `inv_amount_withdrawn_under_amount` | (intentionally vacuous on TwalOracle — it owns no balances) | — | structural |
| `inv_no_unilateral_capital_loss_path_VS` | conjunction of above (the "value-stream" version of the unilateral-capital-loss invariant for non-balance organs) | `twal_oracle.qnt:175-178` | composite |
| `inv_schedule_withdrawn_under_total` | vacuous on TwalOracle | — | structural |
| `inv_total_allocation_under_cap` | vacuous on TwalOracle (`count ≤ BUFFER_CAP` is the only allocation-like field) | — | structural |

The "value-stream" group (`amount_withdrawn_under_amount`,
`schedule_withdrawn_under_total`, `total_allocation_under_cap`) is the
standard CAPITAL_LOSS_SURFACE quartet applied to TwalOracle. Because
TwalOracle does not custody capital, the three balance-flavored
invariants are vacuous; we still surface them in the proof set so the
verifier can mechanically check "no capital can flow out" at every
contract.

---

## 3. `Collateral`

### 3.1 Mission

The single source of truth for "what is a registered collateral asset"
and "what are its onboarding-window parameters". Every other organ
consults `Collateral` through the `ICollateral` interface
(`IPhaseD.sol:278-294`).

`Collateral.sol` implements `AUTONOMOUS_COLLATERAL.md` enhancements
#1 (LTV from Disco), #2/#3 (90-day hard no-withdraw lock), and
#4 (borrow cap during onboarding).

### 3.2 The `AssetParams` struct

`Collateral.sol:39-46`:

```solidity
struct AssetParams {
    bytes32 denom;
    uint256 temp_ltv;                // bootstrap LTV; ≤ MAX_LTV_HARD_CAP
    uint256 max_threshold_to_delay;  // CDP liquidation delay threshold
    address oracle_source;           // per-asset oracle (may differ per cAsset)
    bool    enabled;                 // DISPLAY-ONLY (ruled 2026-09-06) — see below
    uint64  onboarding_window_end;   // 0 = genesis; block.timestamp+90d = autonomous
}
```

Recorded under the `assets[denom]` mapping AND mirrored into a
boolean `assetExists[denom]`. The mirror is necessary because Solidity
mapping reads always return zero-initialized structs — we need a
distinguished "no record" state.

**`enabled` is DISPLAY-ONLY, NOT a delisting lever** (owner ruling 2026-09-06;
KNOWN-BY-DESIGN "`Collateral.enabled` is display-only"). No protocol path
branches on it — its only reader is `FrontendLens._paramsFor`
(`contracts/lens/FrontendLens.sol:231-234`, UI surfacing). Risk gating for a
souring asset lives in the levers that actually bind: dynamic LTV via LtvDisco
(§3.5), deposit-voted supply caps (HP-41), and onboarding windows (§3.7).
Post-renounce the flag freezes at `true` forever (`updateAsset` is owner-direct
and deliberately OFF the timelocked config path, `Collateral._applyConfigChange`
`Collateral.sol:449-453`). Parity/security audits must not flag `enabled` as a
missing-enforcement bug.

### 3.3 The two onboarding paths

#### Path 1 — `addAssetAtInstantiate`

`Collateral.sol:112-116`. Owner-only. Stamps
`onboarding_window_end = 0`, i.e. the asset behaves as fully onboarded
from day one. Reverts `InvalidParams` if the caller passes a non-zero
window.

#### Path 2 — `maybeOnboard` (Phase O Stream 1 — REPLACES `addAssetAutonomous`)

`Collateral.sol:158`. **`onlyLtvDisco`** (intra-protocol callback).
Idempotent: returns silently if `asset` is already registered (lets
`Transmuter.enterVault` call `bootstrapAssetIfNeeded` cheaply on every
deposit). Permissionless via the LtvDisco bootstrap path — anyone who
makes a Disco deposit for an unknown asset triggers onboarding
atomically with the deposit.

Stamps `onboarding_window_end = block.timestamp + 90 days` and
`temp_ltv = startingLtv`. Validates:

- `startingLtv ≤ MAX_STARTING_LTV` (`4e17`, 40%)
- `startingLtv ≤ MAX_LTV_HARD_CAP` (defense-in-depth)
- `windowEnd == block.timestamp + 90 days` (caller-supplied for
  determinism, re-verified)

`addAssetAutonomous` (the previous Phase B owner-gated path) is
**deleted**. Tests that used it now `vm.prank(address(disco))` and
call `maybeOnboard` directly.

### 3.4 The post-registration immutability constraint

`updateAsset` (`Collateral.sol:133-146`) is the *only* mutator for
already-registered assets. It rejects writes to:

- `onboarding_window_end` (revert `WindowEndImmutable`)
- `temp_ltv` (revert `TempLtvImmutable`)

The other three fields (`max_threshold_to_delay`, `oracle_source`,
`enabled`) are owner-mutable in place — but note `enabled` is DISPLAY-ONLY
(§3.2): mutating it changes no protocol behaviour, only the FrontendLens
readout, and it freezes at `true` post-renounce.

Proof obligation (**COL-1**): for any post-registration trace,
`assets[denom].temp_ltv` and `assets[denom].onboarding_window_end` are
constant after the first write. This is the Solidity port of
`quint/organs/collateral.qnt:inv_onboarding_end_immutable` plus an
analogous `temp_ltv` clause. Both are checked **structurally** at the
mutator entry point — no runtime invariant is needed.

### 3.5 `currentMaxLTV(asset)` — the dynamic LTV view

`Collateral.sol:165-181`. The protocol's max-LTV is **computed**, not
stored:

```
currentMaxLTV(asset) =
    require assetExists[asset]                       ── else AssetNotRegistered
    let p := assets[asset]
    if now < p.onboarding_window_end                  then p.temp_ltv
    else if discoOracle == address(0)                 then p.temp_ltv
    else
        let ltv := discoOracle.queryAverageLTV(asset)
        if ltv == 0                                   then p.temp_ltv
        if ltv > MAX_LTV_HARD_CAP                     then MAX_LTV_HARD_CAP
        else                                              ltv
```

The hard cap is the post-Disco failsafe. Even if Disco's averaged LTV
goes wild, the protocol consumes ≤ 90%.

> **Deploy-wiring note (2026-09-02).** The `discoOracle == address(0)` branch was
> LIVE in production deploys until 2026-09-02: `DeployFullSystem` passed
> `initialize(address(0), disco)`, so every asset was permanently pinned to
> `temp_ltv` (dynamic LTV dead, unfixable post-renounce). Fixed to
> `initialize(disco, disco)` and now asserted in `_assertConformance` — the
> branch is henceforth reachable only in partial deployments
> (`DeployLiquidationCore`, which deliberately has no LtvDisco). Paired with the
> `MIN_DISCO_LTV_SUPPLY` floor in LtvDisco (see `02-tranche-disco-revenue.md`
> LTV-M-03) because wiring the oracle without a supply floor would let a 1-wei
> MBRN deposit peg a fresh asset to the 90% hard cap.

### 3.6 `isValidCollateral(asset)` — the P-20 view

`Collateral.sol:205-210`. Track 2.B remediation: the Transmuter's
`_requireValidCollateralAsset` (mirrors Rust
`validate_collateral_denoms`,
`contracts/transmuter/src/contract.rs:1652-1673`) consumes this so
callers cannot mint ghost tranches or siphon revenue against unknown
asset IDs.

```
isValidCollateral(asset) ≡ assetExists[asset]
```

The zero-denom case is excluded by construction — `_registerAsset`
rejects `bytes32(0)` (`Collateral.sol:149`).

### 3.7 Onboarding-window enforcement

#### `requireWithdrawAllowed(asset)` — `Collateral.sol:214-220`

Reverts `AssetInOnboardingWindow` while `now < onboarding_window_end`.
The CDP / Transmuter / LtvDisco call this BEFORE processing any
withdrawal. Per `AUTONOMOUS_COLLATERAL.md §2`, this is the **hard
no-withdraw lock**: junior, senior, lender — every exit path reverts
during the window.

#### `requireBorrowAllowed(asset, totalBorrowedSoFar, requestedAmount, lentIntoTranche)` — `Collateral.sol:229-242`

The CDP calls this on `IncreaseDebt`. While in the onboarding window:

```
require totalBorrowedSoFar + requestedAmount ≤ lentIntoTranche
        else BorrowExceedsTrancheCap
```

Post-window the cap is lifted.

### 3.8 `assetExists` mapping — the lookup pattern

`assetExists[denom] == false` is the canonical "no such asset" state.
Every external view that touches an asset performs:

```
if !assetExists[asset] then revert AssetNotRegistered(asset)
```

except `isAssetInOnboarding` (`Collateral.sol:187-190`) which returns
`false` on unknown asset (deliberate — no information leak about
registration via a revert).

### 3.9 The `IDiscoOracle` hookup

`Collateral.sol:13-16` declares the interface; `setDiscoOracle`
(`Collateral.sol:248-252`) is the owner-only wiring. Until the oracle
is set, `currentMaxLTV` falls back to `temp_ltv` per §3.5. This deferred
wiring lets the Solidity port deploy Collateral *before* LtvDisco
without breaking CDP — useful in the Phase-A → Phase-D rollout.

### 3.10 Collateral invariants

Sourced from `contracts/invariants/CollateralInvariants.sol`. That file's
`MAX_LTV_HARD_CAP` is bound to `MembraneConstants.MAX_LTV_HARD_CAP = 9e17`
(90%) — the same constant `Collateral` enforces at runtime — rather than
restating the value as a literal.

> **Historical note.** This file previously carried a local
> `MAX_LTV_HARD_CAP = 99e16`, justified as "proof-side margin-of-error."
> That rationale does not hold for a safety oracle: a ghost predicate
> that is *looser* than the production cap cannot witness a violation of
> it. Concretely, any `max_LTV` in the (90%, 99%] band broke the real cap
> enforced at `Collateral.sol:241-242` while `inv_max_ltv_hard_cap`
> returned `true`. Margin-of-error slack is sound when you are trying to
> *establish* a bound; it is unsound when the predicate's job is to
> *assert* one. The constant is now bound at compile time so the two can
> never diverge again, and the binding is pinned by
> `test/invariants/CollateralInvariants.t.sol`.

| ID | Statement | Cost | Fail mode |
|---|---|---|---|
| `inv_max_ltv_bounded` | `∀ a ∈ basket. a.max_LTV ≤ max_ltv_cap` | expensive | revert |
| `inv_max_ltv_hard_cap` | `∀ a ∈ basket. a.max_LTV ≤ MAX_LTV_HARD_CAP` | expensive | revert |
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | revert |
| `inv_no_unilateral_capital_loss_path_COL` | conjunction | composite | revert |
| `inv_instantiate_assets_bypass_onboarding` | history witness — only path-1 assets have `window_end == 0` | ghost | log |
| `inv_autonomous_windows_in_future_when_created` | history witness — every path-2 asset's `window_end` was `> creationTime` | ghost | log |
| `inv_onboarding_end_immutable` | structural — enforced at `updateAsset` precondition | cheap | revert |

---

## 4. Shared libraries

### 4.1 `MembraneMath` (`lib/Math.sol`)

The seven Lean-proved arithmetic helpers. Pinned Mathlib commit:
`d7317655e2826dc1f1de9a0c138db2775c4bb841`. Per `specs/LEAN_STATUS.md`,
7/7 theorems verify clean.

Constants exposed:

| Constant | Value | Use |
|---|---|---|
| `DECIMAL_FRACTIONAL` | `1e18` | fixed-point scale |
| `ONE_PERCENT_RAW` | `1e16` | one percent in fixed-point |
| `SECONDS_PER_YEAR` | `31_536_000` | interest accrual divisor |
| `DEFAULT_VT_PER_BASE` | `1_000_000` | seed VT/base ratio for empty vault |

#### 4.1.1 `mulRatio(n, num, den) → floor(n * num / den)`

`Math.sol:53-55`. Delegates to OZ `Math.mulDiv` (512-bit intermediate,
Euclidean floor).

- **Lean theorem:** `DecimalMulRatio.multiplyRatio_le`
  (`specs/lean/MembraneSpec/Arithmetic/DecimalMulRatio.lean:28`):
  ```
  ∀ n num den. multiplyRatio n num den ≤ n * num / den
  ```
  Also: `multiplyRatio_eq_div` (line 18) and `multiplyRatio_eq_iff_div`
  (line 37).

#### 4.1.2 `feeSplit(d, n) → (fee, remainder)`

`Math.sol:71-77`. `fee = mulDiv(n, d, 1e18)`; `remainder = n - fee`
(unchecked).

- **Lean theorem:** `FeeSplit.fee_split_exact`
  (`specs/lean/MembraneSpec/Arithmetic/FeeSplit.lean:45`):
  ```
  ∀ d ≤ DECIMAL_FRACTIONAL, ∀ n. fee + (n - fee) = n
  ```
  Also: `fee_le_input` (line 26) and `out_amount_eq` (line 52).

The precondition `d ≤ DECIMAL_FRACTIONAL` is enforced by the caller
(every hard-cap in `MembraneConstants` is ≤ `1e18`); the helper itself
is branch-free for performance.

#### 4.1.3 `accrueInterest(principal, ratePerYear, elapsed)`

`Math.sol:93-100`. `floor(principal * ratePerYear * elapsed / (1e18 * SECONDS_PER_YEAR))`.

- **Lean theorem:** `InterestAccrual.accrued_additive`
  (`specs/lean/MembraneSpec/Arithmetic/InterestAccrual.lean:33`):
  ```
  ∀ p r a b. accrue(p, r, a) + accrue(p, r, b) ≤ accrue(p, r, a+b)
  ```
  Also: `accrued_zero` (line 56) and `accrued_mono_elapsed` (line 62).

Sub-additivity matters because the CDP accrues in two windows
(`peg_rate_segments` and `rate_segments`); the proof ensures we never
*over*-charge by summing windows.

#### 4.1.4 `isqrt(n)`

`Math.sol:114-116`. Delegates to OZ `Math.sqrt` (Newton's method).

- **Lean theorems:**
  - `IsqrtMonotone.isqrt_le_isqrt` (line 21):
    `∀ a ≤ b. isqrt a ≤ isqrt b`
  - `IsqrtMonotone.isqrt_bounds` (line 26):
    `isqrt(n)^2 ≤ n < (isqrt(n)+1)^2`
  - `IsqrtMonotone.isqrt_strict_mono_lower_bound` (line 38)

Used by Governance quadratic voting. For capital-at-risk votes
(`P_carg` class, see `00-protocol-architecture.md` §3.8), vote
weight = `sqrt(usdValueAtRisk × timeStaked)` where
`usdValueAtRisk = transmuterTvlUSD + ltvDiscoTvlUSD` is oracle-priced.
The `isqrt` monotonicity proof prevents non-monotone weight inversions.

#### 4.1.5 `liqFeeCap(callerFee, protoFee, repay, coll) → (capped, clipped)`

`Math.sol:136-152`. Computes:

```
protoTake     = mulDiv(protoFee, repay, 1e18)
headroomColl  = max(coll - protoTake, 0)
maxCallerFee  = mulDiv(headroomColl, 1e18, repay)
capped        = min(callerFee, maxCallerFee)
clipped       = (capped < callerFee)
```

- **Lean theorem:** `LiqFeeCap.liq_fee_cap_safe`
  (`specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean:71`):
  ```
  capped.mulRatio(repay, 1e18) + protoFee.mulRatio(repay, 1e18) ≤ coll
  ```
  Supporting private lemmas: `decimal_fractional_pos` (line 23),
  `collRatio_mul_repay_le` (line 29), `onePct_capped_mul_repay_le` (line 49).

The proof guarantees that after capping, both fees combined are
payable from `coll` — no liquidation can be over-fee'd into bad debt.

#### 4.1.6 `calcVT` / `calcBase` (vault-token roundtrip)

`Math.sol:166-188`.

- `calcVT(base, vtSupply, vaultBalance)`:
  - `vaultBalance == 0` → `vt = base * DEFAULT_VT_PER_BASE`
  - else → `vt = mulDiv(base, vtSupply, vaultBalance)`
- `calcBase(vt, vtSupply, vaultBalance)`:
  - `vtSupply == 0` → `base = vt / DEFAULT_VT_PER_BASE`
  - else → `base = mulDiv(vt, vaultBalance, vtSupply)`

- **Lean theorem:** `VTRate.roundtrip_le`
  (`specs/lean/MembraneSpec/Arithmetic/VTRate.lean:36`):
  ```
  ∀ x s v. calcBase(calcVT(x, s, v), s, v) ≤ x
  ```
  Also: `roundtrip_identity_at_unit_rate` (line 67) and
  `mint_empty_pool` (line 82).

The inner `mulDiv` floor is what makes the round-trip safe — there is
no path to round up and mint VT worth more base than the depositor
put in.

#### 4.1.7 `trancheWaterfall(amount, junior, senior) → (juniorLoss, seniorLoss)`

`Math.sol:209-220`.

```
juniorLoss = min(amount, junior)
seniorLoss = min(amount - juniorLoss, senior)
```

- **Lean theorem:** `TrancheWaterfall.waterfall_bounds`
  (`specs/lean/MembraneSpec/Arithmetic/TrancheWaterfall.lean:27`):
  ```
  amount ≤ junior + senior →
      juniorLoss + seniorLoss = amount ∧
      juniorLoss ≤ junior ∧ seniorLoss ≤ senior
  amount > junior + senior →
      juniorLoss + seniorLoss = junior + senior  (overflow lost; caller's job)
  ```
  Also: `waterfall_nonneg` (line 59) and the helper defs
  `juniorLoss` (line 18) and `seniorLoss` (line 21).

The "overflow lost" branch is the entry point for the bad-debt
waterfall step 5 (senior haircut claim) per `BAD_DEBT_WATERFALL.md`.

#### 4.1.8 `satSub` — saturating subtraction

Lives in `lib/CdpInternal.sol:92-96`, not in `Math.sol`, because it is
CDP-internal. Returns `max(a - b, 0)`. Mirrors
Quint `sat_sub` from `lib/money.qnt`. No Lean theorem — the property is
trivially `a ≤ b ⇒ satSub(a, b) = 0` and `a > b ⇒ satSub(a, b) = a - b`.

### 4.2 `MembraneConstants` (`lib/Constants.sol`)

All values declared `internal constant` (not `immutable`, not storage)
per `specs/CAPITAL_LOSS_SURFACE.md`. The choice matters: a `constant`
is baked into bytecode and cannot be rewritten by any admin; an
`immutable` could be set at constructor time by an untrusted deployer.

Source of truth: `quint/lib/access_control.qnt:51-80`.

#### Hard caps (admin can never set a parameter above these)

| Constant | Value | Spec field |
|---|---|---|
| `MAX_LTV_HARD_CAP` | `9e17` (90%) | `access_control.qnt:51` |
| `MAX_USAGE_FEE` | `5e16` (5%) | `access_control.qnt:52` |
| `MAX_REVDIST_PERCENTAGE` | `5e17` (50%) | `access_control.qnt:53` |
| `MAX_MAX_MGT_FEE` | `1e18` (100%) — Solidity-port lift of `access_control.qnt:54` (Quint baseline 25%). Per-manager INCREASE-TIMELOCKED flow in `LtvDisco.requestManagerFeeChange` (decrease instant; increase requires `managerFeeChangePeriod + executionWindow`) is what protects depositors; the global ceiling is intentionally permissive. | `access_control.qnt:54` |
| `MAX_LIQ_FEE` | `1e17` (10%) | `access_control.qnt:55` |
| `MAX_INTEREST_RATE_BPS` | `1e18` (100%/yr) | `access_control.qnt:66` (Amendment 5 raised ceiling) |
| `MAX_COMPARATIVE_RATE` | `1e18` (100%/yr) | `access_control.qnt:67` |
| `MAX_AFFILIATE_FEE` | `5e16` (5%) | `access_control.qnt:69` |
| `MAX_PRICE_DEVIATION_PCT` | `1e17` (10%) | `access_control.qnt:74` |
| `MAX_DAILY_BORROW_PCT` | `1e17` (10%/day) | `access_control.qnt:79` (Amendment 5) |
| `MAX_STARTING_LTV` | `4e17` (40%) — **Phase O Stream 1.** Cap on the Disco-derived bootstrap LTV stamped on a newly autonomously-onboarded asset. Hard cap; cannot be raised by governance — `Collateral.maybeOnboard` validates against this AND `MAX_LTV_HARD_CAP`. (`Constants.sol:134`.) | `specs/AUTONOMOUS_COLLATERAL.md §7` |

#### Time-period floors (admin cannot set below)

| Constant | Value | Spec field |
|---|---|---|
| `MIN_SWITCHING_PERIOD_S` | `7 days` | `access_control.qnt:70` |
| `MIN_UNSTAKING_PERIOD_S` | `7 days` | `access_control.qnt:71` |
| `MIN_UNBONDING_PERIOD_S` | `7 days` | `access_control.qnt:72` |
| `MAX_ORACLE_STALENESS_S` | `1 hours` | `access_control.qnt:73` |
| `DAILY_WINDOW_S` | `1 days` | `access_control.qnt:80` |
| `REVENUE_DISPERSAL_WINDOW_S` | `1 days` (Phase O Stream 3.D) — RevenueDistributor `distribute()` throttle. Promoted from a per-deploy storage slot to a code-immutable constant once the autonomous-control discipline of Phase O removed all governance retuning of cross-organ throttles. | `Constants.sol` |

#### Recommended timelock defaults

| Constant | Value | Use |
|---|---|---|
| `DEFAULT_TIMELOCK_REQUEST_S` | `14 days` | Window before a ConfigChangeRequest is executable |
| `DEFAULT_TIMELOCK_EXECUTE_S` | `2 days` | Window within which it must be executed before expiry |
| `DECIMAL_FRACTIONAL` | `1e18` | mirrored from `MembraneMath` for callers that only import Constants |

#### Founder vest + revenue share (PORT-ONLY, no Rust analogue)

| Constant | Value | Use |
|---|---|---|
| `FOUNDER_VEST_RATIO` | `9e16` (9%) | Vesting founder proportional vest ceiling — 9% of the non-founder supply basis at full vest (`03-auxiliary-economic.md` §3.7). Pinned as a constant so governance cannot retune the founder entitlement. |
| `FOUNDER_REVENUE_RATIO` | `1e16` (1%) | RevenueDistributor STEP D-2.5 off-the-top founder skim (`02-tranche-disco-revenue.md` §1.3/§2.3.2). |
| `FOUNDER_VEST_DURATION_S` | `1460 days` (126_144_000 s = 4 × 365d) | Founder vest duration AND the revenue skim's lifetime (`founderRevenueExpiry = founderVestStart + this`). |

Pinned in `test/Constants.t.sol::test_FounderConstants_MatchSpec`. Spec
mirrors: `quint/organs/vesting.qnt` (`FOUNDER_VEST_RATIO`,
`FOUNDER_VEST_DURATION_S`), `quint/solidity_lift/founder_flows.qnt`
(`FOUNDER_REVENUE_RATIO`).

Verification obligation **CONST-1**: every owner/governance-writable
field validates against the corresponding constant at the call site.
The audit catalogue in `CAPITAL_LOSS_SURFACE.md` tags every such
write with `Mit_HardCap` and pins the validator location.

### 4.3 `MembraneAccessControl` (`lib/AccessControl.sol`)

Two-role split (owner ≠ governance) plus 14d+2d timelocked config
changes. Mirrors `quint/lib/access_control.qnt` and is the canonical
implementation of the `gov_or_timelock_satisfied` predicate.

#### 4.3.1 State

| Field | Type | Source | Semantics |
|---|---|---|---|
| `owner` | `address` | line 23 | Owner role. |
| `governance` | `address` | line 24 | Governance role. |
| `pendingOwner` | `address` | line 28 | 2-step transfer target. |
| `pendingChanges` | `mapping(bytes32 => ConfigChangeRequest)` | line 47 | At most one pending change per `fieldId`. |

The `ConfigChangeRequest` struct (`AccessControl.sol:35-42`):

```solidity
struct ConfigChangeRequest {
    bytes32 fieldId;
    bytes   newValue;
    address proposer;
    uint64  createdAt;
    uint64  unlockTime;   // = createdAt + 14d
    uint64  expireTime;   // = unlockTime + 2d
}
```

#### 4.3.2 Modifiers

`onlyOwner` (`AccessControl.sol:82-85`) — reverts `NotOwner` if
`msg.sender != owner`.

`onlyGovernance` (`AccessControl.sol:87-90`) — reverts `NotGovernance`
if `msg.sender != governance`.

`onlyOwnerOrGovernance` (`AccessControl.sol:92-95`) — reverts
`NotOwnerOrGovernance` if `msg.sender ∉ {owner, governance}`.

#### 4.3.3 The 14d+2d timelock flow

The lifecycle of a config change:

```
   t=0       requestConfigChange(fieldId, newValue)   [onlyOwner]
              │
              ▼
   pendingChanges[fieldId].createdAt   = 0
                          .unlockTime  = createdAt + 14d
                          .expireTime  = unlockTime + 2d

   t<unlock   executeConfigChange(fieldId)            → TimelockNotElapsed
   unlock≤t≤expire
              executeConfigChange(fieldId)            ✓ runs _applyConfigChange
                                                       deletes pendingChanges entry
   t>expire   executeConfigChange(fieldId)            → TimelockExpired

   any time   cancelConfigChange(fieldId)             [onlyOwner]
                                                       deletes pendingChanges entry
```

`executeConfigChange` (`AccessControl.sol:191-202`) is **permissionless**
— anyone can pay gas to push it through inside the 2-day window. This
matches the Rust spec's "anyone-executes" pattern; the proposer doesn't
have to be the executor.

The mandatory single-pending-change-per-field rule
(`AccessControl.sol:163`):

```
if pendingChanges[fieldId].createdAt != 0
    revert ChangeAlreadyPending(fieldId)
```

prevents a malicious owner from racing two values for the same field.

**Lifetime: the timelock is launch-window-only.** Both entry points to
this flow — `requestConfigChange` and `cancelConfigChange` — are
`onlyOwner`. Owner is a launch-only role that is **renounced to
`address(0)`, never transferred to governance** (INV-6, frozen core).
So the diagram above describes a mechanism that is reachable only
between `initialize(...)` and `renounceOwnership()`:

```
   initialize()        ─── owner alive ───        renounceOwnership()
        │         requestConfigChange ✓                  │
        │         cancelConfigChange  ✓                  │
        │         executeConfigChange ✓ (permissionless) │
        ▼                                                ▼
   ┌─────────────────── LAUNCH WINDOW ────────────────────┬── FOREVER ──┐
   │  timelocked fields are tunable (≥16d per change)     │  FROZEN     │
   └──────────────────────────────────────────────────────┴─────────────┘
                                                    requestConfigChange → NotOwner
                                                    cancelConfigChange  → NotOwner
                                                    executeConfigChange → still open,
                                                      but only for a request that was
                                                      already pending, and now
                                                      uncancellable
```

After renounce, **every field reachable only via `_applyConfigChange` is
permanently frozen at its renounce-time value** on every one of the 21
inheriting contracts. This is intended, not a defect: the owner gate is
what guarantees the path cannot outlive launch, satisfying the rule that
no ongoing path may be owner-gated. Parameters that must keep moving
post-launch are capital-aware (LtvDisco, adaptive rates, cap
controllers), not admin-set. Widening these gates to
`onlyOwnerOrGovernance` would break the rule, not fix a bug.

Two runbook obligations follow (see `script/DeployFullSystem.s.sol`
items F/G):

- Any field whose intended launch value differs from its constructor
  default must complete a full 14d+2d cycle **before** renounce.
- The pending set must be empty at renounce. A pending request survives —
  `executeConfigChange` is permissionless and `cancelConfigChange` is
  gone — so it remains landable by anyone inside its 2-day window with no
  way to stop it.

**Governance has no generic bypass.** `_govOrTimelock`
(`AccessControl.sol`, the `gov_or_timelock_satisfied` mirror) would grant
governance an immediate Category-A bypass, but it has **zero callsites in
`contracts/`** — the Category-A setters it was written for were folded
into one-shot `initialize(...)` during the frozen-core pivot. It is kept
only for Quint parity. Governance's real post-renounce surface is the
hand-written `onlyGovernance` functions listed in
`00-protocol-architecture.md` §4.1, all of which are circuit breakers
rather than parameter setters.

#### 4.3.4 `_applyConfigChange(fieldId, newValue)` — the per-contract hook

Pure abstract (`AccessControl.sol:208`). Each inheriting contract
overrides it to:

1. switch on `fieldId`,
2. decode `newValue` per the field's expected type,
3. validate against the appropriate `MembraneConstants` cap,
4. write the field,
5. emit a typed update event,
6. revert `UnknownConfigField(fieldId)` on the default branch.

Example: `Oracle.sol:317-344` decodes
`oracle.fallback_staleness_s`, `oracle.max_deviation_pct`, and
`oracle.cb_trip_threshold_pct`, validates each, and re-enforces the
cross-field constraint `cbTripThresholdPct ≥ maxDeviationPct`.

`Collateral._applyConfigChange` (`Collateral.sol:255-259`) and
`TwalOracle._applyConfigChange` (`TwalOracle.sol:351-355`) deliberately
have NO timelocked fields — they always revert `UnknownConfigField`.
Onboarding-window-end and temp-ltv are immutable per asset (§3.4); the
ring buffer geometry is `constant`.

#### 4.3.5 Owner transfer (2-step)

Mirrors Rust `ownership_transfer: Option[Addr]`. Flow:

```
   proposeOwnerTransfer(addr)    [onlyOwner]
   acceptOwnerTransfer()         [pendingOwner]
   cancelOwnerTransfer()         [onlyOwner]    optional
```

Defense: the proposed owner must NOT be the current governance
(`AccessControl.sol:121, 129`). This enforces
`inv_owner_governance_distinct` across transfers.

#### 4.3.6 Governance update

`updateGovernance(addr)` (`AccessControl.sol:147-153`) is immediate,
governance-only, and re-asserts `inv_owner_governance_distinct`:

```
require newGovernance ≠ 0
require newGovernance ≠ owner
governance := newGovernance
```

There is no 2-step for governance — that role is assumed to be a
multisig already, so a defensive "accept" step adds no security.

#### 4.3.7 `_govOrTimelock(fieldId)` — the Quint predicate

`AccessControl.sol:221-227` ports
`quint/lib/access_control.qnt:gov_or_timelock_satisfied`:

```
gov_or_timelock_satisfied(fieldId) ≡
    msg.sender == governance
  ∨ (pendingChanges[fieldId].createdAt ≠ 0
       ∧ now ≥ pendingChanges[fieldId].unlockTime
       ∧ now ≤ pendingChanges[fieldId].expireTime)
```

Used by Category-A action callsites that don't go through
`executeConfigChange` (one-shot Cat-A actions with values in calldata
rather than stored config fields).

#### 4.3.8 Errors

`ZeroAddress` (line 72) is declared HERE and inherited by every
contract that imports `MembraneAccessControl`. Per **Track 1.B fix**,
duplicate `ZeroAddress` declarations across organs were removed —
every contract now uses the inherited definition. This is why
`Auction.sol:898`, `LiquidationEngine.sol:1306`, `Cdp.sol:586`, and
`Collateral.sol:215` all use `revert ZeroAddress()` without local
declaration.

Other errors: `NotOwner`, `NotGovernance`, `NotOwnerOrGovernance`,
`NotPendingOwner`, `OwnerGovernanceCollision`, `ChangeAlreadyPending`,
`NoPendingChange`, `TimelockNotElapsed`, `TimelockExpired`.

### 4.4 `Tokenfactory` (`lib/Tokenfactory.sol`)

#### 4.4.1 `IMintableBurnableERC20`

`Tokenfactory.sol:17-20`. The minimal interface:

```solidity
interface IMintableBurnableERC20 is IERC20 {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
}
```

This is the Solidity mapping of the Quint
`Msg_Tokenfactory_Mint({denom, to, amount})` and
`Msg_Tokenfactory_Burn({denom, from, amount})` — the
denom-string keying collapses to a concrete contract per token.

#### 4.4.2 `MembraneToken`

`Tokenfactory.sol:32-47`. Concrete OZ ERC20 + OZ AccessControl with two
roles:

| Role | Selector | Granted to |
|---|---|---|
| `DEFAULT_ADMIN_ROLE` | OZ-builtin | constructor `admin` arg |
| `MINTER_ROLE` | `keccak256("MINTER_ROLE")` | CDP / Vesting / Acquisition / Auction at deploy |
| `BURNER_ROLE` | `keccak256("BURNER_ROLE")` | same set |

`mint(to, amount)` is gated `onlyRole(MINTER_ROLE)`;
`burn(from, amount)` is gated `onlyRole(BURNER_ROLE)`. Role grants are
governance-only via the inherited `DEFAULT_ADMIN_ROLE`.

#### 4.4.3 `Tokenfactory` library

`Tokenfactory.sol:56-88`. Wrapper helpers using `SafeERC20`:

| Helper | Body | Use |
|---|---|---|
| `mint(token, to, amount)` | reverts `MintAmountZero` if `amount == 0`; casts to `IMintableBurnableERC20` and calls `mint`. | Centralizes the cast — single audit touchpoint. |
| `burn(token, from, amount)` | reverts `BurnAmountZero` if `amount == 0`; casts; calls `burn`. | Same. |
| `send(token, to, amount)` | no-op on zero amount; `safeTransfer`. | Quint `Msg_BankSend`. |
| `pull(token, from, to, amount)` | no-op on zero amount; `safeTransferFrom`. | Pull-style transfers. |

Per the library NatSpec (line 53-56), callers MUST use the library —
not call `IMintableBurnableERC20.mint` directly — so the audit
surface is a single file.

### 4.5 `V3PoolSelector` (`lib/V3PoolSelector.sol`) — Phase O Stream 1

REMEDIATION (Stream 1 / Phase O). Library for permissionless V3-pool
route discovery + pricing.

#### 4.5.1 The `Route` struct

```solidity
struct Route {
    address[] pools;     // 1 or 2 entries (2-hop max per spec §7)
    uint24[] fees;       // matches pools length
    bool[] zeroForOne;   // per-hop direction
    uint8 length;        // 1 or 2
}
```

Dynamic arrays so the same shape works in calldata (`proposeRoute`)
and storage push.

#### 4.5.2 Library functions

| Function | Purity | Returns |
|---|---|---|
| `enumerateCandidateRoutes(asset, quoteTokens, weth)` | view | `Route[]` — 1-hop direct pairs + 2-hop routes through WETH |
| `routeTvl(route)` | view | uint256 — **average** of per-pool TVLs across the route (per spec §7; not sum — averaging captures the bottleneck-hop) |
| `routeHasMinObservationHistory(route, minSecs)` | view | bool — every pool in route must have observation cardinality covering `minSecs` |
| `getRouteTwap(route, secondsAgo)` | view | uint256 — multiplies per-hop TWAPs to get end-to-end price |

#### 4.5.3 Interface declaration site

Solidity forbids nested interface declarations inside a library.
`V3PoolSelector.sol` declares minimal `IUniswapV3Factory.getPool`
and `IUniswapV3Pool.observe / slot0 / liquidity` interfaces at FILE
SCOPE, not inside the library. Documented as deliberate.

### 4.6 `DecimalNormalizer` (`lib/DecimalNormalizer.sol`) — Phase O Stream 1

REMEDIATION (Stream 1 / Phase O). Pure helpers to handle non-18
decimal tokens (USDC/USDT are 6; WBTC is 8; most DeFi tokens are 18).

| Function | Purity | Behavior |
|---|---|---|
| `toCanonical(amount, decimalsT)` | pure | Scales `amount` from `decimalsT` to 18-decimal canonical form. |
| `fromCanonical(canonicalAmount, decimalsT)` | pure | Inverse. |

Tokens with `decimals == 18` are pass-through (no-op). Tokens with
`decimals > 18` scale down (rare; 24-decimal handled in tests).

The DECIMALS CACHE itself lives on the consuming contract
(`LtvDisco._decimalsCache`); the library is stateless.

### 4.7 `CarryWithdrawalWindow` (`lib/CarryWithdrawalWindow.sol`)

Reusable storage state machine for the Carry bond and lender-bridge withdrawal
timing policy. A request snapshots its eligible amount and opens a fourteen-day
cooldown followed by the half-open two-day execution interval
`[unlockTime, unlockTime + 2 days)`. `consume` caps execution by both the
remaining snapshot and caller-supplied live excess, then subtracts only the
amount actually withdrawn from the original snapshot. A temporary live-floor
increase therefore caps the current transfer without permanently relocking the
remainder. `capTo` is the required
same-transaction hook for a slash or other balance reduction: it can only lower
or clear eligibility, so later capital cannot inherit the old cooldown.

At expiry, `executable` returns zero without a state-changing crank. Any caller
may clean stale storage, and a new request may overwrite an expired one. The
library deliberately owns no authorization, custody, denomination, or floor
formula. It is now wired twice to the production `CuratorBondEscrow`: bond and
bridge requests have separate share epochs and withdrawal state. Execution
rechecks the requester's live pro-rata claim and that ledger's excess above its
current floor; bond loss debits apply `capTo` before reducing custody
(`contracts/lib/CarryWithdrawalWindow.sol:7-136`;
`contracts/vaults/CuratorBondEscrow.sol:345-468`;
`test/CarryWithdrawalWindow.t.sol:35-278`;
`test/CuratorBondEscrow.t.sol`).

### 4.8 `CuratorBondEscrow` (`vaults/CuratorBondEscrow.sol`)

Every paired-asset CuratorVault created by the primary factory receives one
immutable escrow bound to that predicted vault, its Registry, and its paired
asset. CDT vaults receive no escrow. Bond and live bridge refills are exact
native-token pulls into separate `totalBonded` and `bridgeAvailable` ledgers.

Each mints nontransferable pro-rata shares to the curator active at contribution
time. Permissionless third-party contributions are therefore gifts to that
curator; a later curator does not acquire either kind of earlier share claim
(`contracts/CuratorVaultFactory.sol:145-164`;
`contracts/vaults/CuratorBondEscrow.sol:50-81,130-208`).

The one-argument `contributeBridge` executable is a live-backing refill: each exact
receipt mints active-curator bridge shares and increases `bridgeAvailable`, but
never reduces `bridgeDeficit`. A lender-yield debit alone increases that
aggregate deficit. This prevents one contribution from both creating a new
physical share claim and repaying a historical recovery claim
(`contracts/vaults/CuratorBondEscrow.sol:160-208,299-342`;
`test/CuratorBondEscrowLenderYieldDebit.t.sol:162-193,282-297`). The separate
owner-approved `CLAIM_REPAYMENT` route has an unactivated executable candidate.
It accepts exact native paired units, funds a complete bounded FIFO page up to
the remaining deficit, refunds only excess above that cap, and reserves funded
value in `historicalCustody` without minting shares or raising `bridgeAvailable`.
It requires exact escrow-deficit/ledger-due and escrow-custody/ledger-backing
equality before and after funding; old counter-only journal funding is rejected.
The one-argument refill remains for compatibility. Historical payout, R46
ownership on later advances, bridge-floor treatment, source provenance, and
atomic activation remain open (`contracts/vaults/CuratorBondEscrow.sol`;
`test/CuratorBridgeRecoveryBO1.t.sol`).

The overload returns gross `received`, live `sharesMinted`, historical `funded`,
and exact `refunded` paired units. It emits `BridgeClaimRepaid` for the claim
route. Its repayment key includes the escrow and contributor, so another caller
cannot consume that contributor's identity. Exact replay reverts; inexact
receipt, refund, FIFO page, or ledger callback rolls all custody and books back
(`contracts/vaults/CuratorBondEscrow.sol:165-295`;
`contracts/interfaces/ICuratorBondEscrow.sol:31-39,160-187`).

The 32-lot page is only an execution bound; final installment aggregation and
fragmentation remain unsettled.

The owner-ratified reserve constant is `MAX_PHI_WAD = 5e14`. For canonical AUM
`A` and paired scale `s`, the minimum native bond is
`ceil(ceil(A × MAX_PHI_WAD / 1e18) / s)`. For declared annual rate `r`, the
minimum native bridge is
`ceil(ceil(A × r × 14 / (1e18 × 365)) / s)`. The implementation preserves the
fractional-year remainder before the first ceiling; a zero AUM or zero rate
requires zero bridge. `backedBond` and `backedBridge` return their ledgers only
after proving physical custody covers their sum plus `historicalCustody`.
`enforceCoverage` additionally
proves the Registry still names this exact escrow as canonical, then enforces
both independent floors (`contracts/vaults/CuratorBondEscrow.sol:470-560,754-761`).
Registry AUM admission and Transmuter draw both use that view, and a zero or
code-less escrow fails closed. This is an always-on reserve gate. The escrow
implements a Registry-only `debitPhi` primitive with
nonzero incident, amount, and recipient checks; a φ-specific latch separate from
loss incidents; exact sender/recipient deltas; an ordinary-bond-only pro-rata
debit across unchanged owner shares; and a combined backing recheck. It leaves
bridge custody unchanged and does not invoke the vault recapitalization callback
(`contracts/vaults/CuratorBondEscrow.sol:689-731`;
`test/CuratorBondEscrow.t.sol:396-534,687-703`). Production Registry, Engine,
facet, and RevenueDistributor integration is live: a qualifying assignment
charges the ordinary bond, writes the declaration and redemption-only rank,
opens the twelve-hour decrease lock, and carries an underfunded remainder as
`owedPhi`. New draws and ordinary-bond withdrawal stay blocked until
permissionless paired-asset repayment; the bridge remains untouched.

Bridge withdrawals use their own share epoch and an independent fourteen-day
cooldown plus half-open two-day execution window. Execution rechecks both the
requester's bridge claim and live bridge excess, so later bridge funding cannot
inherit an earlier request (`contracts/vaults/CuratorBondEscrow.sol:405-468`).
Bridge advances, receivables, automatic recovery, and downstream lender
allocation remain unimplemented.

Loss debits are Registry-only and incident-idempotent. They reduce the escrow
share price pro rata, recapitalize the impaired vault by its exact received
paired-asset delta, and cap every outstanding withdrawal request before the
balance falls (`contracts/vaults/CuratorBondEscrow.sol:647-687`).

### 4.9 Primary CuratorVault declared-rate notice

`CuratorRegistry.declareRate` gives every primary CuratorVault the same
asymmetric user protection. An ordinary increase remains pending for seven days
while the old active rate continues to govern obligations. A later increase
replaces it and restarts the deadline. A declaration at or below the active rate
clears it: equality leaves the active rate unchanged, and a decrease applies
immediately only when the φ downward lock permits it. A φ incident may still
force the declaration to the avoidance snapshot immediately. Pending storage is
keyed by vault, so curator succession does not cancel the notice
(`contracts/CuratorRegistry.sol:816-860`;
`contracts/CuratorPhiFacet.sol:58-90,261-271`;
`contracts/lib/CuratorPhiStorage.sol:20-28`).

`applyPendingRate` is permissionless, and the normal allowance, settlement,
observed-rate refresh, and redemption checkpoint paths also materialize a
matured notice. Merely staging, replacing, cancelling, or applying before
maturity changes none of `lastAllowanceCheckpoint`, `accruedAprAllowance`, or
`aprAllowanceRemainder`. A late materialization accounts the old rate through
the stored `validAt` and the new rate afterward, preserving one carried
remainder and exact saturation. This declared obligation remains separate from
the observed-funded inputs used for rank
(`contracts/CuratorRegistry.sol:1094-1122,1150-1170,1374-1420`;
`contracts/CuratorPhiFacet.sol:93-118`).

---

## 5. Interface bundle (`interfaces/IPhaseD.sol`)

The cross-organ interface contract. Each Phase D contract implements
the interface(s) it serves and casts to the interface(s) it calls.
Defining them centrally prevents signature drift between contracts
written in parallel.

The bundle declares **22 interfaces** spanning the bad-debt cascade,
RevDist routing, auction interplay, and read views.

The paired-bond ABI is separate in `interfaces/ICuratorBondEscrow.sol`. It
exposes bond and live bridge share ledgers, the unactivated historical custody
view and explicit contribution route, independent delayed live withdrawals,
loss debit, reserve and backing reads, and canonical `enforceCoverage`.
Registry and Transmuter share this interface.

| Interface | Lines | Abstracts | Caller | Implementer |
|---|---|---|---|---|
| `ICdpAuctionShortfallHandler` | 17-19 | `handleAuctionShortfall(asset, shortfall)` | `Auction` (at termination) | `Cdp` (re-enters cascade step 3) |
| `ICdpBadDebtSink` | 24-26 | `recordPendingBadDebt(asset, amount)` | `LiquidationEngine` | `Cdp` |
| `ILtvDiscoQueueAuction` | 36-38 | `queueAuction(asset, residual) → reservedCdt` | `Cdp` (cascade step 2) | `LtvDisco` |
| `ILtvDiscoMbrnSink` | 44-46 | `sendMBRNForSale(asset, mbrn, buyer)` | `Auction` (on `BuySuppliedMBRN`) | `LtvDisco` |
| `IDiscoOracle` | 49-51 | `queryAverageLTV(asset) → ltv` | `Collateral.currentMaxLTV` | `LtvDisco` |
| `ILtvDiscoRateView` | 63-66 | `comparativeSupply(asset)`, `queryAverageLTV(asset)` | `Cdp._refreshAdaptiveRate` | `LtvDisco` |
| `IDiscoExcessYield` | 71-73 | `addExcessYield(asset, amount)` | `RevenueDistributor` (when `lendersFor[asset] == 0`) | `LtvDisco` |
| `ITransmuterJuniorAbsorber` | 83-85 | `absorbFromJunior(asset, amount) → absorbed` | `Cdp` (cascade step 3) | `Transmuter` |
| `ITransmuterSeniorAbsorber` | 91-95 | `absorbFromSenior(asset, amount) → (absorbed, residual)` | `Cdp` (cascade step 4) | `Transmuter` |
| `ITransmuterRefill` | 101-103 | `refillSeniorClaim(asset, seniorPortion) → consumed` | `RevenueDistributor.distribute` | `Transmuter` |
| `ITransmuterAddRevenue` | `RevenueDistributor.sol:81-83` | `addRevenue(asset, junior, amount)` | `RevenueDistributor.distribute` / `flushHeld` (via `_creditTrancheRevenue`) | `Transmuter` (real `addRevenue`, `Transmuter.sol:1311`) |
| `ITransmuterAcquisitionView` | 131-133 | `acquisitionDepositTotal() → uint256` | `Acquisition._assertAcquisitionRateAssurance` | `Transmuter` |
| `ITransmuterAssignBadDebt` | 138-140 | legacy assignment hook | `LiquidationEngine` direct path | `Transmuter` |
| `IDebtBurnAgainstBadDebt` | 156-158 | `burnAgainstBadDebt(amount)` | `Auction.fulfillBadDebt` | `Debt` |
| `IRevDistReserveAbsorber` | 168-170 | `absorbFromReserve(amount) → absorbed` | `Cdp` (cascade step 1) | `RevenueDistributor` |
| `IRevDistRecordRevenue` | 181-183 | `recordRevenue(asset, amount)` | `Auction.swapForFee` (after AUC-D-01 remediation) | `RevenueDistributor` |
| `ILiqQueueLiquidate` | 192-196 | `liquidate(asset, maxAmount, sentAmount, owner)` | `LiquidationEngine` (premium walk) | `LiqQueue` |
| `ILiquidationEngine` | 200-202 | `liquidate(positionId, owner)` | `Cdp` | `LiquidationEngine` |
| `ICdpView` | 210-212 | `totalBorrowedAgainst(asset)` | `Acquisition` (rate-assurance) | `Cdp` |
| `ICdpRepay` | 223-226 | `repay(positionId, owner, amount, borrowAsset)` | `Transmuter.repayUserDebt` | `Cdp` |
| `IEmissionsVoting` | 238-240 | `hasAnyVotes(user) → bool` | `LtvDisco.requestUnstake` | `EmissionsVoting` (separate contract) |
| `ILiquidationEngineLastLiq` | 249-251 | `getLastLiquidationTimestampForAsset(asset) → ts` | `LtvDisco.completeUnstake` | `LiquidationEngine` |
| `IPointsAwardable` | `PointsSystem.sol:22-47` | `awardManagerFee(mgr, fee)`, `awardAffiliateFee(aff, fee)` | `LtvDisco.claimRevenueForUser` (try/catch, `LtvDisco.sol:1352`/`:1383`) | `PointsSystem` |
| `ILtvDiscoMbrnYield` | 269-271 | `addDepositTokenRevenue(asset, amount)` | `Auction` (MBRN surplus path) | `LtvDisco` |
| `ICollateral` | 278-294 | `requireWithdrawAllowed`, `requireBorrowAllowed`, `currentMaxLTV`, `isAssetInOnboarding`, `isValidCollateral` | Phase D organs | `Collateral` |

Note: the user prompt's list includes `ILiquidationEngine`,
`ILtvDiscoRateView`, `ITransmuterJuniorCredit`, `ITransmuterSeniorCredit`,
`ICdpRepay`, `ICollateral`, `IDebtBurnSite`, `IDebtBurnAgainstBadDebt`,
`IRevDistRecordRevenue`, `IRevDistRevenueRouter`, `IPointsAwardable`,
`IStaking`, `IDiscoOracle`. Several of those names are intent labels
from the port plan that map to `IPhaseD.sol` declarations under
slightly different names (e.g. the never-implemented tranche-credit labels
`ITransmuterJuniorCredit`/`ITransmuterSeniorCredit` are now the single real
`ITransmuterAddRevenue.addRevenue(asset, junior, amount)`; the points hook
is the real `IPointsAwardable.awardManagerFee/awardAffiliateFee`
(`PointsSystem.sol`), NOT the port-plan `IPointsSystem.givePointsFor*`;
`IDebtBurnSite` ≡ `IDebtBurnAgainstBadDebt`; `IRevDistRevenueRouter` is
folded into `IRevDistRecordRevenue` + `IRevDistReserveAbsorber`).
`IStaking` is not in `IPhaseD.sol`; the Staking contract has no
cross-Phase-D callees beyond what `IEmissionsVoting` covers for vote
checks.

### 5.1 `ICarryCoverage.sol` — legacy vault observer surface (PORT-ONLY N4)

`contracts/interfaces/ICarryCoverage.sol` remains a small observer interface
implemented by `DeploymentVaultBase` and `CuratorVault`. Its `coverageOf` and
`depositPrincipal` views describe vault-local ledgers, but Cdp no longer consumes
them as interest authority. The removed `ICanonicalVenueSource` interface and its
factory-authored `canonicalVenue` predicate have no replacement.

The sole carry-interest amount authority is
`CuratorAllocator.principalOf(user, vault)`. Cdp reads it through a fixed-gas
staticcall and treats any failure as zero coverage, so the error lands on the
charge side. Vault-local principal remains useful to bound recall liquidity and
account realized exits.

### 5.2 CS-3 allocator containment (`DeploymentVaultFactory`, `CuratorAllocator`, Cdp)

DeploymentVaultFactory now owns template identity only:

- `registerImplementation` approves audited implementation code for a class;
- `createVault` records `isFactoryVault[vault]`;
- `implementationOf`, `vaultFor`, and `allVaults` expose provenance.

Factory listing/provenance is not a permissioned per-vault approval and does not
decide interest coverage. The removed `canonicalTarget`,
`canonicalCoverageVault`, curator-registry wire, and `canonicalVenue` surfaces
must not be reintroduced as coverage authority.

`CuratorAllocator.allocate(positionId, vault, amount)` validates the factory
provenance and the vault's immutable asset/CDT/allocator wiring, measures actual
principal, and calls `Cdp.bindCuratorAllocation` atomically. Cdp accepts this
callback only from the set-once allocator, requires positive
`principalOf(user, vault)`, enforces position authority, the active venue ban, a
maximum of three recall pointers, and one position binding per `(user, vault)`.
Borrower manual register/deregister entrypoints are removed.

Allocator-authenticated burns call `syncCuratorPrincipal`. A partial burn updates
the informational `deployedAmount`; the final principal burn releases the stamp
and removes the bounded `deployedTo` pointer. LiquidationEngine uses that pointer
for `retrievableCdt` / `repayUserDebt` recall and measures the actual CDT balance
delta. `retrievableCdt` is a liquidity probe only; it is not an admission or
interest-amount oracle.

A failed recall sets a **12-hour operational ban keyed by venue address**. During
the ban the engine skips recall and allocator binding rejects increases. Existing
allocator principal remains deployed, so Cdp retains the pointer, binding, and
0%-interest coverage. The pointer and binding disappear only when allocator
principal reaches zero.

Deploy conformance asserts the factory templates, factory provenance, and
reciprocal Cdp/CuratorAllocator wiring. The stateful
`CoverageContainmentInvariants` suite exercises measured-principal conservation,
bounded and unique bindings, partial/final burns, ban retention, and rebind after
zero principal.

### 5.2.1 Direct immutable venue-family provenance (dormant)

`IDirectVenueFamilyBinding.Binding` is an identity record containing factory,
family ID/version, venue, terminal/intermediate/bridge assets, capabilities,
finality-profile hash, and configuration hash. The configuration hash is
domain-separated and intentionally excludes factory identity so it names the
semantic family configuration; selected-factory canonicality is a separate
predicate (`contracts/interfaces/IDirectVenueFamilyBinding.sol:4-31,35-65`).

| Contract | State | Construction / entry points | Preconditions and postconditions |
|---|---|---|---|
| `DirectVenueFamilyFactory` | Immutable nonzero family ID, version, capabilities, finality-profile hash; `_bindingFor`; reverse config and runtime-codehash maps; append-only `allBindings` | Constructor; `createBinding`; `predictBinding`; `configurationHash`; mapping, recognition, and length views | `createBinding` is permissionless, rejects an existing semantic config, deploys embedded child code directly with CREATE2, and writes all provenance state only after construction succeeds (`contracts/vaults/DirectVenueFamilyFactory.sol:17-25,37-76,79-135`). |
| `DirectVenueFamilyBinding` | Immutable factory, family, venue/assets, capabilities, finality-profile hash, and semantic configuration hash | Constructor; individual getters; `binding`; `conforms` | Family ID/version/capabilities/finality hash are nonzero. Venue and terminal asset must have code; nonzero intermediate/bridge assets must have code. `conforms` compares every immutable fact but grants no canonical status (`contracts/vaults/DirectVenueFamilyBinding.sol:9-24,26-64,66-91`). |

The exact canonicality predicate for a consumer-selected factory is: its
`bindingFor(configurationHash)` names the candidate; the candidate's immutable
`factory` names that selected factory; and its current `codehash` equals the
factory's post-constructor `bindingRuntimeCodehash`. `isFactoryBinding` enforces
the mapping and runtime legs, while the immutable child fact is directly
inspectable. Semantic-hash equality and `conforms` alone are insufficient:
another identical family factory has the same semantic configuration, and a
direct-constructor lookalike can self-attest its own deployer
(`contracts/vaults/DirectVenueFamilyFactory.sol:122-130`;
`contracts/vaults/DirectVenueFamilyBinding.sol:81-86`;
`test/DirectVenueFamilyFactory.t.sol:176-211,248-287`).

This is an unwired identity foundation. Neither contract has custody, venue
execution, arbitrary-call, fallback, receive, proxy, clone, owner/admin,
initializer, upgrade, or `delegatecall` behavior. No deployment script or
production organ constructs, selects, or consumes it. Actual deployment and
wiring, concrete family IDs, capability/selectors, finality profiles, and
custody-bearing direct family implementations are deferred
(`test/DirectVenueFamilyFactory.t.sol:38-58,458-524`).

### 5.2.2 Synchronous terminal ERC-4626 family (dormant)

`ISynchronousTerminal4626` extends ERC-4626 with immutable direct-family facts
and an ABI-compatible authenticated-inner-share view derived from outer
`totalSupply()`. Its configuration hash fixes a
single venue and terminal asset while encoding zero intermediate and bridge
assets (`contracts/interfaces/ISynchronousTerminal4626.sol:6-60`).

| Contract | State | Construction / entry points | Preconditions and postconditions |
|---|---|---|---|
| `SynchronousTerminal4626Factory` | Immutable family/version/capability/finality facts; exact config, reverse-config, runtime-codehash maps; append-only terminals | Constructor; permissionless `createTerminal`; prediction/configuration/provenance views | Deploys the embedded child directly with CREATE2 and records provenance only after construction. Selected-factory canonicality is the conjunction of exact factory mapping, the child's immutable factory, and unchanged registered/current runtime codehash (`contracts/vaults/SynchronousTerminal4626Factory.sol:7-24,34-93`). |
| `SynchronousTerminal4626` | Immutable factory/venue/terminal asset; zero intermediate/bridge; nontransferable outer ERC-20 supply; `authenticatedInnerShares()` derives that supply | ERC-4626 views plus `deposit`, `withdraw`, `redeem`; `mint` unsupported | The child is the custodian. Exact terminal-token and inner-share balance deltas authenticate every transition; venue allowance is cleared to zero; measured venue deltas are the only mint/burn source; raw terminal/inner-share donations are inert (`contracts/vaults/SynchronousTerminal4626.sol:14-16,43-139,199-368`). |

The child forwards only fixed ERC-4626 view selectors through a 30,000-gas
`staticcall` and accepts exactly one 32-byte word. `convertToShares`,
`previewDeposit`, and `previewWithdraw` use their matching inner selectors, so
immediate previews bound the measured mint/burn even when venue donations create
rounding. `withdraw` requires exact
requested assets or reverts atomically. `redeem` burns exactly the requested
inner rights and may succeed for a proven zero terminal value. A reverting,
malformed, or gas-griefed quote instead closes issuance/liquidity or reverts
before any rights retire; quote failure is never interpreted as zero
(`contracts/vaults/SynchronousTerminal4626.sol:151-199,241-301,398-414`;
`test/SynchronousTerminal4626Family.t.sol:295-387`).

This family has no production deployment, CuratorVault admission, or consumer.
Its provenance conjunction authenticates the child code/configuration but does
not authenticate the external venue's economics, finality, or failure behavior.
Funded/fork candidate conformance remains an activation prerequisite. The 7/7
derivation and 13/13 family tests cover exact ABI, measured-delta supply and
beneficiary accounting, callback/event boundaries, physical-backing loss,
donation/rounding, zero-value retirement, quote failure, rollback, reentrancy,
and nontransferability. The stored mirror's independent arbitrary-storage and
future-bug detector is deliberately lost. Cold direct gas is 13,731 for
`maxWithdraw` and 94,144 for `withdraw`; child runtime is 9,350 bytes. Gas is
diagnostic only. Parent verification passes the focused 7/7 and family 13/13
suites, exact normalized ABI, fresh five-slot layout, pre/post 30/30 mutation,
Stage-5 composition 11/11 at 10,000 fuzz runs, provenance 30/30, and the
279-shape/live dormancy checks. Fresh independent refutation found no defect for
the exact implementation on fresh direct deployments. The proof does not cover
arbitrary storage corruption, future mint/burn writers, or a candidate venue's
live economics. The layout/codehash/CREATE2/initcode change is
fresh-deployment-only
(`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-423`;
`test/SynchronousTerminal4626Family.t.sol:185-519`).

### 5.2.3 Push-only auction-streaming ERC-4626 family (dormant)

`IAuctionStreaming4626` binds a controller to one venue and terminal asset, with
zero intermediate/bridge assets and an exact native `start`/`rekick`/`status`/
`attemptState` profile. A stable work root owns a monotone cumulative-paid
counter across fresh per-attempt IDs; only that counter delta can authenticate a
receipt (`contracts/interfaces/IAuctionStreaming4626.sol:6-74`;
`contracts/interfaces/IAuctionStreamingVenue.sol:4-14`).

| Contract | State | Construction / entry points | Preconditions and postconditions |
|---|---|---|---|
| `AuctionStreaming4626Factory` | Immutable family/profile plus exact creation-code shard lengths/codehashes; child config/runtime registries | Constructor; permissionless `createTerminal`; prediction/configuration views | Reconstructs exact child creation code from two immutable STOP-prefixed code stores, validates the complete template hash, appends constructor arguments, then deploys with CREATE2 (`contracts/vaults/AuctionStreaming4626Factory.sol:7-185`). |
| `AuctionStreaming4626` | Authenticated active inner shares; one active ticket/root/attempt; remaining units, cumulative paid, deadline, permanent root/attempt retirement, inert terminal excess | Controller `deposit`/`startExit`; permissionless `checkpointExit`/`rekickExit` | START retires exact inner rights. CHECKPOINT accepts monotone cumulative payment and objective remaining-work progress. REKICK preserves root/payment/remaining state while retiring the old attempt and opening a fresh ID. Settlement requires `terminal`, zero current attempt, and zero remaining units (`contracts/vaults/AuctionStreaming4626.sol:212-608`). |

`totalAssets` values authenticated active inner shares only; pending receipts and
inert terminal excess are excluded, and controller deposits remain live during
an auction. Exact token/share deltas, fixed-gas exact-shape venue calls, and
`nonReentrant` mutation boundaries make taxed delivery, callbacks, malformed
returns, contradictory status, invalid attempt transitions, and external-state
movement revert atomically. External venue calls are bounded; token behavior
remains a candidate-conformance caveat, and controller integration requires its
own in-flight guard (`test/AuctionStreaming4626Family.t.sol:411-704`).

The 22/22 family tests plus 256 fuzz runs pass. Cold gas is
691,892/147,275/155,216 for start/checkpoint/re-kick. Child/factory runtime is
16,560/3,496 bytes; creation bytecode is 25,198/29,714 bytes. The
family is unwired and undeployed. The source gate permits only declarations,
tests, factory-local construction mechanics, and child-private ledger
open/record/settle/re-kick calls; every production construction or consumer is
forbidden (`scripts/check-carry-dormant-boundaries.py`;
`test/AuctionStreaming4626Family.t.sol:293-735`).

The stored `authenticatedInnerShares` word is removed. Its unchanged ABI getter
derives active rights from `totalSupply()`, and physical venue-share backing
remains a separate fail-closed check. A dedicated zero-origin ghost changes
active rights only by measured venue-share deltas, while pending shares, basis,
beneficiary, work root, current attempt, remaining units, cumulative paid,
receipts, deadline, and attempt history remain separate. Deposit and start
callbacks see physical venue-share movement before the later supply commit;
completed calls restore the derived getter, supply, and the independent ghost
to equality. Exact logs and opt-in instruction traces prove deposit writes no
removed slot 5, start writes shifted slot 5 exactly as `workEpoch`, and the
slot-2 supply write precedes outer transfer and terminal announcements. Start
replay/active/settlement state precedes
`ExitStarted`; terminal checkpoint settlement and clearing precede delivery and
`ExitCheckpointed`; re-kick's ledger update precedes local replay/active-state
commits and `ExitRekicked`. Checkpoint and re-kick never write supply
(`contracts/vaults/AuctionStreaming4626.sol:278-315,330-581,598-608`;
`test/AuctionAuthenticatedSharesDerivationEquivalence.t.sol:492-792,1565-1701`).

The frozen focused post-edit proof passes 34/34 plus 256 fuzz runs, and its
serial compile-valid mutation campaign kills 103/103 controls with zero
survivors or errors. The proof covers immediate, partial, and terminal
starts/checkpoints, re-kick
attempt retirement and value neutrality, counter-versus-physical receipt
authority, donations, callbacks, rollback, active-share loss with pending
recovery, replay, controller authorization, share nontransferability, runtime
identity, exact ABI/layout/size, direct CREATE2 provenance including rejection
of an unregistered lookalike, and both STOP-prefixed stores. Source inspection
establishes permissionless checkpoint and re-kick entry; the focused suite
establishes their lifecycle behavior. The layout/codehash/initcode/CREATE2
change is fresh-deployment-only and does not activate or wire the family
(`scripts/targeted-mut-auction-authenticated-shares-post.sh`;
`mutation_campaign/AuctionAuthenticatedSharesDerivationPost/REPORT.md`).

### 5.2.4 Intermediate-settlement ERC-4626 family (dormant)

The factory fixes one controller, venue, converter, intermediate asset, terminal
asset, native request/claim/status ABI, and objective native-finality profile.
The child permits controller-only deposit/request and permissionless claim and
conversion, with one live request and wrapper-only native progress
(`contracts/interfaces/IIntermediateSettlement4626.sol:39-98`;
`contracts/vaults/IntermediateSettlement4626Factory.sol:17-128`).

Native terminal state and intermediate exhaustion are distinct. The child
records pull receipts without classifying them, blocks conversion until native
terminal, and requires one aggregate conversion of the exact full outstanding
amount. This closes caller-selected floor partitioning. It then proves exact
input consumption, output and return equality, controller delivery, converter
asset binding/runtime, and ledger recording before settlement; objectively
realized zero output is a terminal loss. Active NAV remains reserve-aware and
live deposits remain available during the request
(`contracts/vaults/IntermediateSettlement4626.sol:237-341,355-559`).

The stored native-terminal mirror has been removed. The unchanged
`nativeTerminal()` interface is implemented by an ABI-compatible getter that
derives `activeTicketId != 0 && activeRemainingClaim == 0`; request opening,
strict claim progress, status consistency, same-call zero-intermediate clear,
outstanding-intermediate conversion, callback ordering, and atomic clear make
that identity exact in every reachable state
(`contracts/interfaces/IIntermediateSettlement4626.sol:77-82`;
`contracts/vaults/IntermediateSettlement4626.sol:99-107,206-208,395-568`;
`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-238`).

The unchanged `authenticatedInnerShares()` ABI now derives active rights from
`totalSupply()`. The stored mirror, paired deposit/request writes, and redundant
mirror-equality guards are removed. Physical venue-share backing remains an
independent fail-closed check, while pending shares, basis, beneficiary, native
identity and remaining work, intermediate receipts and custody, conversion
input/output, terminal delivery, and replay remain separate
(`contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`).
The removed word shifts slots 6–13 to 5–12. The post-edit focused suite passes
26/26 with two 256-run fuzz properties, the family passes 21/21 with two
256-run fuzz properties, and native-terminal passes 9/9. Stage-5 composition
passes 11/11 with four 10,000-run fuzz properties, provenance passes 30/30,
the 279-shape dormancy self-test plus live scan are green, and the frozen post
campaign kills 92/92 compile-valid mutants with zero survivors/errors. Two
redundant zero-clear mutations are excluded equivalents and are not counted as
kills. Fresh independent refutation found no remaining finding
(`test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol`;
`scripts/targeted-mut-intermediate-authenticated-shares-post.sh`;
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`;
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md`).

The family remains unwired and undeployed. Activation requires candidate venue,
proxy, callback, token, rollback, and wrapper-progress conformance plus canonical
direct-immutable fixed-policy converter provenance. Codehash cannot prove mutable
storage semantics; mutable-rate AMM/auction conversion requires a separately
owner-reviewed fixed policy. Narrow derivation evidence is focused 9/9, family
21/21 for the native-terminal change, exact normalized ABI and raw returndata,
frozen pre 17/17 and hardened post 17/17 native-terminal mutants, and clean
native-terminal fresh review
(`test/IntermediateSettlement4626Family.t.sol`;
`test/IntermediateNativeTerminalDerivationEquivalence.t.sol`;
`mutation_campaign/IntermediateNativeTerminalDerivationPre/REPORT.md`;
`mutation_campaign/IntermediateNativeTerminalDerivationPost/REPORT.md`;
`scripts/check-carry-dormant-boundaries.py`). After the authenticated-share
edit, selected-address cold gas is 221,788/529,413/212,910/220,185 for
deposit/request/claim/conversion. Child creation/runtime is 26,181/16,955 bytes;
factory creation/runtime is 30,746/3,545 bytes. Gas is diagnostic and never
overrides correctness. Removing the authenticated-share storage word changes
the concrete layout, so this dormant family can use it only in fresh
deployments; its exact STOP-prefixed creation-code stores must be rebuilt from
the eventual deployment build
(`contracts/vaults/IntermediateSettlement4626Factory.sol:7-14,40-47,65-104`).
These focused results are not full-system proof and make no activation, wiring,
economic-policy, deployment, or owner decision.

### 5.2.5 Cancellable pull-streaming ERC-4626 family (dormant)

The immutable factory/profile binds capability `0x05`, one controller, venue,
terminal asset, exact request/claim/cancel/status ABI, remaining-unit meaning,
family/version, creation template, configuration hash, and runtime codehash.
Only the controller deposits, requests, or cancels; progress is permissionless
(`contracts/interfaces/ICancellableStreaming4626.sol:6-84`;
`contracts/vaults/CancellableStreaming4626Factory.sol:18-162`).

Request opening retires exact active venue shares and permanently consumes its
native ID. Progress requires exact stored ACTIVE pre-state, strict native
remaining decrease, unchanged unrelated shares, and exact in-call terminal
receipt; objective SETTLED/zero state alone permits settlement. Cancellation
requires exact ACTIVE-to-CANCELLED/zero state, no terminal-asset movement, and
return of every still-pending venue share. Prior receipts remain on the ticket
and are classified only against fulfilled basis; returned shares restore the
remaining basis and controller ownership
(`contracts/vaults/CancellableStreaming4626.sol:299-459`).

Admission assumes returned venue shares remain par-valued. Haircuts, penalties,
terminal-asset returns, partial cancellation, or mixed returns require another
immutable profile; no timeout authorizes cancellation or finality. The family
contains no intermediate, push, reward, re-kick, cooldown, owner/admin/upgrade,
or production-wiring path. The gate permits only declarations/tests,
factory-local construction, and child-private ledger
`open`/`recordTerminalReceipt`/`settle`/`cancel`. The suite passes 24/24 plus 256
fuzz; the ledger passes 17/17 plus 10,000 fuzz. Post-derivation cold gas is
507,041/140,439/122,323; runtime is 14,160/3,496 bytes, creation is
22,728/27,244 bytes, and argument-inclusive initcode is 22,952/27,372 bytes
(`scripts/check-carry-dormant-boundaries.py`;
`test/CancellableStreaming4626Family.t.sol:338-850`). Direct immutable venue
policy and candidate lifecycle conformance remain activation prerequisites;
runtime codehash alone does not authenticate proxy implementation semantics.

The post-edit authenticated-share proof tracks active rights only from
measured venue-share deltas and keeps pending shares, basis, beneficiary,
native request ID, external key, remaining work, receipts, and cancellation
returns separate. It covers partial progress followed by exact remaining-share
return, callbacks, event and instruction order, rollback, donation exclusion,
physical active-share loss with pending recovery, objective settlement, exact
delivery, replay/provenance, runtime mutation, direct CREATE2 facts, and both
STOP-prefixed init-code stores. The focused suite passes 16/16 with
`CANCELLABLE_AUTH_ORDER_TRACE=1`; the frozen 80-mutant campaign has zero
survivors/errors. The unchanged getter ABI now derives active rights from
`totalSupply()`; the mirror word and paired deposit/request/cancel writes are
removed while physical backing and pending rights stay independent. The layout,
runtime codehash, factory creation code, initcode, and CREATE2 addresses change
for fresh deployments only
(`contracts/vaults/CancellableStreaming4626.sol:180-213,250-288,302-460,487-494`;
`test/CancellableAuthenticatedSharesDerivationEquivalence.t.sol`;
`mutation_campaign/CancellableAuthenticatedSharesDerivationPost/REPORT.md`).

### 5.2.6 Direct push-streaming ERC-4626 family (dormant)

The immutable factory binds capability `0x11` (`REQUEST_CLAIM | PUSH`), one
controller, venue, terminal asset, and the exact native request/status profile.
Only the controller deposits or requests an exit; `checkpointExit` is
permissionless. Request IDs are permanently consumed
(`contracts/vaults/PushStreaming4626Factory.sol:18-157`;
`contracts/vaults/PushStreaming4626.sol:120-188,256-267,309-400`).

The venue-native monotone `cumulativePaid(account, requestId)` value is the sole
receipt authority. It recognizes exact pushes during request and between any
number of checkpoints. A checkpoint may advance remaining work while paying
zero, but only objective `terminal && remainingUnits == 0` settles. Donations,
unrelated transfers, and counter-excess custody remain inert. Authenticated
active venue shares alone define live NAV, and controller deposits remain open
during a request (`contracts/interfaces/IPushStreamingVenue.sol:4-14`;
`contracts/vaults/PushStreaming4626.sol:191-295,400-461`).

Activation requires a direct immutable venue that atomically increments only
the exact request counter for each exact terminal payment, ignores all ambient
transfers, and freezes terminal/counter state permanently. ERC-20 balances do
not reveal sender provenance, and runtime codehash alone cannot authenticate a
proxy or mutable storage-backed policy. Candidate lifecycle, token, callback,
and rollback conformance remains required.

There is no timeout, claim call, cancellation, re-kick, deadline, intermediate
asset, reward path, owner/admin/upgrade path, or production wiring. The gate
pins factory `createTerminal` and child `requestExit`/`checkpointExit`, allowing
only factory-local construction and child-private ledger
`open`/`recordTerminalReceipt`/`settle`. The suite passes 21/21 plus 256 fuzz;
the ledger passes 17/17 plus 10,000 fuzz. Cold gas is 507,247/130,982;
child/factory runtime is 13,531/3,496 bytes, creation is 22,152/26,668 bytes,
and argument-inclusive initcode is 22,377/26,797 bytes
(`scripts/check-carry-dormant-boundaries.py`;
`test/PushStreaming4626Family.t.sol`).

### 5.3 Dormant vault lender-liability journal

`ICuratorYieldLiabilityLedger` and `CuratorYieldLiabilityLedger` define a
no-custody, per-vault journal in the liability asset's native units. The three
post-initialization mutators accept facts already selected by an upstream amount
authority: `recordRecognitions` appends exact recognized amounts,
`recordFunding` appends exact proven physical debits, and
`recordCancellations` appends exact permanent cancellation amounts. Independent
source keys and monotone cursors make each fact exact-once. `lenderYieldDue` is
the sole current aggregate: recognition adds to it, while funding and cancellation
subtract from it without choosing or iterating historical recognition lots.
Historical facts remain queryable, but no lifetime aggregate totals are stored;
a fully cleared maximum-value cycle therefore cannot block a later valid
recognition through historical-counter overflow
(`contracts/interfaces/ICuratorYieldLiabilityLedger.sol`;
`contracts/vaults/CuratorYieldLiabilityLedger.sol`).

The journal contains no APR, exposure-time, decimal conversion, gain-cap,
rounding-remainder, curator-tenure, priority, custody, or transfer logic. It does
not recompute an obligation and cannot novate vault-level debt to a curator.
Production Registry/Vault accounting remains the amount authority. There is no
production caller for recognition, funding, or cancellation, and cancellation
does not choose protocol-versus-curator priority. OP1 remains dormant until the
legacy `owedProtocol` path and the journal are switched atomically; the dormancy
gate covers initialization, all three journal mutators, construction, typed and
aliased calls, selectors, and exact low-level signatures
(`scripts/check-carry-dormant-boundaries.py`).

### 5.3.1 Bridge-recovery ownership facts and debit-side wiring

`IBridgeRecoveryLedger` and `BridgeRecoveryLedger` define the no-custody BO1
fact boundary needed after the live lender bridge is depleted. Ownership
changes append per-owner checkpoints under the current epoch. A positive
source-keyed debit stores that epoch, the current checkpoint, the exact
total-share denominator, and the native debit amount before an optional full
depletion closes the epoch. Closing advances the live epoch without deleting
the old per-owner histories. A successor's refill therefore starts from zero
live shares in the new epoch and cannot acquire an earlier recovery lot
(`contracts/interfaces/IBridgeRecoveryLedger.sol`;
`contracts/vaults/BridgeRecoveryLedger.sol`).

Recovery funding is a record of already-authenticated allocations to explicitly
named lots. It reduces current recovery due, increases segregated recovery
backing, and increases each lot's cumulative funded prefix without mutating any
live-share fact. The owner view uses `Math.mulDiv` over that cumulative prefix
and the immutable checkpoint, so installment partition cannot change its final
floor-rounded target. The ledger does not assign the remaining native atom.
Owner lookup is `O(log owner checkpoints)`; batch funding and target reads are
capped at 32 caller-supplied lot IDs and never enumerate owners or all lots.

The satellite exposes no custody, claim, payment, withdrawal, admin-owner, or upgrade
path. The historical-owner notice API in §5.3.2 is clock-only and PENDING verification. For each new paired vault, the factory creates a pinned clone before the
escrow, binds the escrow to it, then initializes the clone after vault deployment.
The escrow is its sole production fact writer: contribution and withdrawal
journal share changes; lender-yield debit journals the actual clipped amount
before a full-depletion epoch reset; zero debits consume their source identity.
Journal failure reverts the custody/share transaction. The production vault has
no lender-yield debit caller yet, so this wiring does not activate the lender
payment path. T39's deficit cap and excess refund, T40's neutral atom residue,
and T41's unfunded notice timing are settled. The unactivated voluntary
`CLAIM_REPAYMENT` escrow candidate measures paired custody and funds FIFO lots.
Source-linked provenance, physical historical payout, aggregate bridge-floor
treatment, R46 later-advance ownership, and final installment fragmentation
remain open. The unchanged boundary gate explicitly rejects the candidate's
production recovery-funding call. It permits only factory initialization and
escrow ownership/debit fact calls; no conformant production activation or
native verification is claimed. The original
ledger-focused evidence is 15/15 plus a 256-run installment-partition property;
factory/escrow integration evidence is in `test/CuratorBridgeRecoveryBO1.t.sol`
and `test/CuratorVaultFactory.t.sol` (`scripts/check-carry-dormant-boundaries.py`;
`docs/CS3-BRIDGE-RECOVERY-LEDGER.md`).

### 5.3.2 T41 historical-owner notice implementation (PORT-ONLY; final formatted scoped native PASS)

Owner T41 (2026-10-15) permits notice before funding. Citations below refer to the tested implementation. The two mappings append after `_outstandingNext`; no existing field moves (`contracts/vaults/BridgeRecoveryLedger.sol:53-54`).

| State / API | Current behavior and verification boundary |
|---|---|
| `_noticeClocks[lotId][owner]` | `CarryWithdrawalWindow.State`, isolated clock and immutable historical maximum. |
| `_noticeRequestedAt[lotId][owner]` | `uint64` request timestamp, stored after library timestamp validation. |
| `requestRecoveryNotice(lotId)` | Direct historical-owner call; floor(debitedNative × historical shares / checkpoint total) must be positive. Unfunded former owners may request; unknown/zero/successor-without-history/rounded-zero entitlement rejects. Active requests reject; expired request starts a fresh 14-day cooldown. Returns ready/expiry and emits `RecoveryNoticeRequested` (`contracts/vaults/BridgeRecoveryLedger.sol:345-355`; `contracts/interfaces/IBridgeRecoveryLedger.sol:26-39`). |
| `recoveryNotice(lotId, owner)` | Returns requested/ready/expiry timestamps, historical maximum and None/CoolingDown/Open/Expired. Open means only the half-open `[14d,16d)` window; no funding, liquidity or payout eligibility is asserted (`contracts/vaults/BridgeRecoveryLedger.sol:357-373`; `contracts/interfaces/IBridgeRecoveryLedger.sol:10-24,42`). |

The notice mutator does not alter funding, reserve assets or debit a claim. Escrow-only fact authentication remains. Future physical payout needs actual recovered paired assets, current owner claims, aggregate live bridge floors and persistent downward caps, and remains inactive. V-BRL-6/7 track these obligations.

Parent verified final formatted receipt `6893a34c…`: 153 tests across eight suites/seven roots, actual local `DeployFullSystem` exit 0, nine runtime/eight static argument-inclusive initcode checks. BO1 fuzz ran 10,000 cases and five properties 256 each, seed 0x5c3. No broadcast occurred. BridgeRecoveryLedger runtime 6472, CuratorVault 24192 margin 384. Tested source is base `168ff968` plus staged full diff `0c975b5a…`, before a notice commit is assigned. The memo records full receipt/parent bindings and historical evidence. No full CI, formal completion, new gas result or production activation follows.

The revised `solidity_lift/bridge_recovery_notice.qnt` passes parent-verified typecheck, four deterministic scenarios and configured 200×30 random run exit 0 without reported violation (TypeScript backend, seed 41031; tool output truncated and complete trace not retained); seven independent well-typed seeded controls fail their intended scenarios. Parent receipt is `/private/tmp/t41-notice-model-draft/PARENT_MODEL_VERIFICATION.json`, model SHA-256 `8efb97c4a33737ee98b96f17b4ef72fb5e491f5b66b4b8a150cfa8ccc94ab7a2`. It abstracts two valid lots, two historical owners and a zero-cap successor, assumes historical entitlement and bounds exact time to 32 days + 1 second. It supplies no ownership arithmetic, uint64 overflow, custody, payout, symbolic, Solidity-equivalence or L6 proof. Earlier T38 funding results/pins remain historical; at T41 validation the canonical registry had 88 machines, global pins unchanged. Six source mirrors exported, three changed. Parent seven machine tests/comparison passed. Full source check remains red 78 errors/62 warnings: old 78 errors/60 warnings plus two expected landed-ASSUMED warnings, all unwaived. All five forbidden entries have accurate enforced_by references. Global source pin 82d6ba69 remains historical. Machine remains ASSUMED, without repin, waiver, CURRENT or Stage-5 promotion. Dormant 7/drift 372 remain red and unwaived, with six old gas targets unremeasured (`docs/CS3-BRIDGE-RECOVERY-LEDGER.md`, notice implementation section; `specs/SPEC_MAP.md`, BRL.notice rows).

### 5.3.3 R46 historical-owner index (PORT-ONLY; scoped native verification passed)

Three appended fields preserve prior notice storage and `RecoveryLot`: `_historicalOwners` array, `_historicalOwnerSeen` membership and `_lotHistoricalOwnerCounts` immutable per-lot length (`contracts/vaults/BridgeRecoveryLedger.sol:53-58`). `recordBridgeOwnershipChange` automatically appends a first accepted positive owner after existing fact/authority/delta guards. Replays, zero ownership, burns and returns do not add duplicate entries (lines 86-116). `recordBridgeDebit` captures the array length only for a newly created positive lot, before any epoch closure; zero debit and replay create no new prefix (lines 134-171).

| API | Read boundary |
|---|---|
| `historicalOwnerCount()` | Global array length, no asset mutation (`contracts/vaults/BridgeRecoveryLedger.sol:306-308`). |
| `historicalOwnerAt(index)` | One array entry; index outside the current length reverts `InvalidHistoricalOwnerIndex(index, count)` (lines 310-314). |
| `lotHistoricalOwnerCount(lotId)` | Existing lot guard then immutable captured prefix, independent of later owners (lines 316-319). |

Clients bound their own pages and obtain weights from `ownerSharesAtLot`. Some prefix entries have zero weight in a lot. V-BRL-8 requires all positive historical owners be included exactly once and prefix weights sum to the checkpoint denominator, for ledgers indexed from initialization only. No migration/backfill or R46 reconciliation/payout is selected (`contracts/interfaces/IBridgeRecoveryLedger.sol:132-146`; `test/R46HistoricalOwnerIndex.t.sol`).

Parent verified session 88997 exit 0 after 344.851461 seconds: 160 exact raw-log/ABI cases across eight roots/nine suites, 208 current/snapshot compiler inputs, 424 outputs, 22 logs, nine test ABIs, eleven absent groups and all interface target selectors. BO1+R46 properties ran 10,000 each, five others 256, seed 0x5c3. Nine runtimes/eight static initcodes passed; BridgeRecoveryLedger 6879 bytes, CuratorVault 24192. RESULT SHA-256 `69852db11c795d9cde52e5b9d4959686f51a9047d3ed10c2708d049497a6cfec`. Proof and parent verifier: `/private/tmp/r46-historical-owner-index-native-20261031/PARENT_FINAL_NATIVE_VERIFICATION.json` and `parent_verify.py` there. FullSystem was NOT executed in this test/size packet: wiring unchanged and real factory suites passed. Earlier T41 FullSystem remains historical evidence only. No current index-source FullSystem result, physical historical-claim reconciliation, payout, R46 completion, formal/full-CI acceptance or activation follows. Parent verified 15 V2 bounded-model checks for adopted `specs/quint/solidity_lift/historical_owner_index.qnt`, SHA-256 `07bc0c0b829c03f78723182061cebd5a10de56daad784fb127adb30ab5a460f1`: typecheck, six scenarios, Rust-backend 10,000 samples × 40 steps at seed 460031 and six well-typed expected-QNT508 controls, including isolated reordering. Proof: `/private/tmp/r46-historical-owner-index-model-20261031/v2-ordering-20261031/PARENT_VERIFICATION.json`. V2 explicitly requires append-only ordering before the first loss; its reordering control passes V1 properties and fails the new ordering assertion. This closes a verification-coverage gap, not a code defect. V1 aa2dc49b and its thirteen parent checks remain historical. The model assumes fresh initialization and abstract checkpoints; it supplies no L6 replay, Solidity-equivalence, symbolic or full-formal proof, physical custody or payout result. Parent rehashed all 208 compiler inputs unchanged; native receipt 69852db1 remains the scoped code result. Current canonical/source registries contain 89 machines. All 88 previous machines and global pins are unchanged; the new owner-index machine has three states/six transitions, all ASSUMED. Parent seven machine tests and six-mirror comparison passed. Current source conformance remains red: 78 unchanged errors/68 warnings, comprising the prior 62 warnings plus six existing-API literal-trigger warnings. All diagnostics remain unwaived, without CURRENT promotion or global repin. Historical T41 canonical 88/model 78-errors62-warnings and recorded parser 370/dormant 7 baselines retain their original scope, with six old gas targets unremeasured. See the bridge-recovery memo index section for evidence boundaries. No activation or full Carry closure follows.

### 5.3.4 Inactive custody-free funding reconciliation facts (PORT-ONLY; bounded model and scoped native checks verified)

`BridgeFundingReconciler` binds one initialized ledger and its reported factory/vault/authorized recorder through immutable code-bearing identity pins. State includes one `activeJob` per lot, sealed funding/reserve, per-job immutable funding/lot snapshot plus cursor/weight/credit sums, and owner processed/staged-credit mappings (`contracts/vaults/BridgeFundingReconciler.sol:14-44`; `contracts/interfaces/IBridgeFundingReconciler.sol:8-18`). These checks do not authenticate canonical ledger/factory/kernel provenance; future integration must do so.

| Entry / view | Source behavior and verification obligation |
|---|---|
| `start(lotId)` | Permissionless, no caller amount/list. Rejects active job or no new/retreating funding; captures actual F1, sealed F0/R0, lot identity/checkpoint/denominator and owner prefix (lines 46-78). |
| `process(jobId, expectedCursor, count)` | Exact current cursor and next 1..32 canonical prefix entries; zero/oversized/duplicate/invalid-owner/weight/credit errors revert the call atomically. Only job staging changes (lines 80-116). |
| `seal(jobId)` | Complete prefix and weightSum==S required. Commits F1 and reserve R1, clears active job and approves output facts; no transfer or claim (lines 118-132). |
| `lotState`, `jobProgress`, `ownerAllocation` | Sealed lot facts vs staging are distinct. Owner facts require sealed/processed; processed zero weight/credit returns zero (lines 134-153; interface 78-88). |

For weights wi and denominator S, staged di=floor(F1*wi/S)-floor(F0*wi/S), available A=R0+(F1-F0), reserve R1=A-sum(di). Dependency checks retain lot identity/epoch/checkpoint/denominator/debit/prefix and old sealed F0/R0, while current funding may increase above fixed F1 (lines 94-129,163-180). No global revision/freeze is introduced. One active job per lot serializes facts only. V-BFR-1..4 document the obligations.

Per-call 32 bounds owner entries, not gas or total job work: every prefix entry, including zero-weight historical owners, is revisited by a funding job. Total catch-up cost/latency, coordinator scheduling and future canonical authentication are unverified integration work. No live Keeper incentive/payment/eligibility integration exists. Late-page dependency-failure rollback remains experimentally untested; reviewed prewrite rejection checks and structural EVM atomicity are the present scope.

Static review covers 15 tests (13 deterministic/two fuzz), independent bounded arithmetic and EACH job-owner/page outcome. Constructor/source/math reviews are conditional on an actual immutable indexed ledger, unique weights sum S, fresh sealed chain and monotone funding. Source/preparation/import-isolation checks passed; clean native V2 has scoped test/selector/size verification below. The original zero-phase resource failure stays historical. V2 bounded model 23 checks are parent-verified, within memo assumptions; no CURRENT promotion or production acceptance. Selector map classifies 13 interface functions against the standalone implementation, with parent-verified compiled selector matching but no wiring/provenance evidence. No physical claims/debits/payout/floors/residue spending/activation, full R46/Carry completion or economic change follows. Existing source/native/model proofs and red baselines retain their original scope.

Adopted V2 model `specs/quint/solidity_lift/funding_reconciliation.qnt`, SHA-256 `1e6538e4ebd533e73ce502d670adff6b79a5ec1a2a0118b93850c484f31c5365`, has 23 parent-verified expected-status checks: base typecheck, six scenarios, ten isolated well-typed negative-control detectors and Rust 10,000 samples × 40 steps at seed 460132. Proof: `/private/tmp/r46-funding-reconciler-model-20261031/v2-start-guards-20261031/PARENT_CURRENT_SOURCE_VERIFICATION.json`. Independent implementation/reference Start acceptance and oracle updates close V1 model 206af9c4 shared-Start coverage circularity; its nineteen passing parent checks remain dated history, not final V2 acceptance. This is bounded-model evidence, not compiler/native/full-width/L6/Solidity-equivalence or full formal proof.

Parent verified native V2 session 57563 exit 0 in 408.250921292 seconds: 175 tests/nine roots/ten suites, four 10,000 and five 256 properties at seed 0x5c3; 211 current/snapshot compiler inputs (prior 208 unchanged), 429 outputs, 24 logs, ten ABI/raw inventories, twelve absent groups. All thirteen new selectors and both interface targets match. Ten runtimes/nine static initcodes pass; reconciler runtime 5,683 bytes, ledger 6,879, CuratorVault 24,192. FullSystem was NOT run and wiring is unchanged. RESULT SHA-256 `29ec67a267abe4a10c4139cb23f52fd89190b39deb5638e75f92501e963449cc`; proof `/private/tmp/r46-funding-reconciliation-native-v2-20261031/PARENT_FINAL_NATIVE_VERIFICATION.json`.

Tested identity is base `2d4b5f0de1b49bdd17c1b41d6497566aeb7816e2` plus tracked full-index diff `5298b47d73a442c3791df640a466a93879045f734c0e21cf29eb40f0d99e4781` plus FROZEN `32666e43b1e8bb19830bd0e53fbc3c5603edb88c8c79ed4c2b6244ab7a2d643d` complete untracked-leaf and 211-input manifests. The tracked diff alone omits the three new Solidity/test files and adopted Quint, which were untracked at freeze. Actual task commit/publication is tracked on the shared Board. No full CI, production integration, physical claim/debit/payout, full R46/Carry or formal-completion claim follows.

Historical first native attempt 28291 failed prelaunch resource admission, not code execution: exit 2/INCONCLUSIVE after 2.064879333 seconds, `ValueError: insufficient prelaunch disk headroom`. RESULT SHA-256 `cf92fd12bea7a6a42671ac143fb2d2319747eba740fb6c9ea32364211981221d`; zero native phases/tests/invocations; no unresolved groups or outputs created. Proof: `/private/tmp/r46-funding-reconciliation-native-20261031/PARENT_FAILURE_VERIFICATION.json`. Original receipt/packet/manifests/guards stay immutable. The later clean V2 native result above supersedes retry-pending status, while this failed attempt remains immutable. No compiler, test, ABI or size result is inferred from this failure.

### 5.4 Dormant historical lender allocation interface

`ILenderYieldAllocationLedger` describes a no-custody per-vault satellite. Its
state consists of immutable-fact liabilities, settlement funding records,
historical allocation lots, per-user cursors, and aggregate whole-native plus
`1e36` fractional conservation counters
(`contracts/interfaces/ILenderYieldAllocationLedger.sol:7-74`). Mutations are
`initialize`, `recordLiability`, `recordFunding`, and `materializeUser`; only the
clone factory may initialize and only the bound vault may perform later
mutations. `preflightFunding`, `previewUser`, getters, replay lookups, and the
two conservation views are read-only external entrypoints
(`contracts/interfaces/ILenderYieldAllocationLedger.sol:76-137`;
`contracts/vaults/LenderYieldAllocationLedger.sol:121-419`).

The stored forms are now compact without changing that interface. Each
liability uses 5 storage words instead of 9, and each allocation lot uses 8
instead of 12. The split compaction moved each funding record 9 → 7 words;
origin derivation now moves it 7 → 6. The legacy rich tuples, selectors,
returndata layouts, replay values, and events remain exact. Liability split
fields derive from `totalDue` and
`fundedNative`. Funding deltas and junior/senior lot IDs derive in O(1) from
`cumulativeFundedAfter`, `amountNative`, and `firstLotId`. The two senior
aggregate roots are derived as complements, while the junior aggregate roots
remain stored to preserve per-liability 80/20 floors without global rerounding
(`contracts/vaults/LenderYieldAllocationLedger.sol:35-69,193-205,290-314,398-439,602-613`;
`contracts/interfaces/ILenderYieldAllocationLedger.sol:7-30,78-83,119-123`).

The 8-word `CompactAllocationLot` retains liability/funding/tranche identity,
the packed tranche/interval facts, `amountNative`, `totalShareSeconds`,
`indexWhole`, and `indexFraction`. Its getter reconstructs `indexedNative`,
`indexedFraction`, `unallocatedNative`, and `unallocatedFraction` through
overflow-safe `Math.mulDiv` and `mulmod`. The 6-word `CompactFundingRecord`
omits only the repeated origin; its public getter reconstructs `originVault`
from the immutable ledger `vault`. Events, funding hashes, replay,
materialization, conservation aggregates, and lifetime semantics are unchanged
(`contracts/vaults/LenderYieldAllocationLedger.sol:30-63,316-338,428-474,556-631,670-675`;
`contracts/interfaces/ILenderYieldAllocationLedger.sol:20-47,119-127`).

The interface deliberately carries opaque `trancheAsset` bytes. No production
factory or caller selects the origin-vault → Transmuter tranche key, and the
ledger neither holds nor transfers tokens. Historical interval allocation reads
SacrificeLedger share-time directly; it does not call the existing
current-supply paid-yield hooks. Funding uses fixed-liability junior
`floor(80%)`, senior complement, and LF1 cumulative-prefix deltas. Each lot
exposes its AR1 `unallocatedNative/unallocatedFraction` residue, while user
materialization is bounded by `MAX_LOTS_PER_CALL = 32`
(`contracts/vaults/LenderYieldAllocationLedger.sol:17-24,220-358,421-481`).
Before production activation, the coordinator must derive one allocation from
each canonical vault-liability record and prevent native-atom funding
fragmentation from creating an unbounded permanent lot backlog. These are
activation obligations; the dormant satellite deliberately does not choose the
source identity or installment aggregation policy.

Parent verification passed 10/10 derivation tests at 10,000 fuzz runs, 14/14
legacy tests at 10,000, 11/11 composition tests at 10,000, and 30/30 provenance
tests; exact ABI comparison was identical. Targeted negative controls killed
15/15 pre-refactor and 19/19 post-refactor mutants, and fresh source review was
clean (`test/LenderYieldAllocationDerivationEquivalence.t.sol:118-402,615-741`;
`mutation_campaign/LenderSplitDerivationPre/REPORT.md`;
`mutation_campaign/LenderSplitDerivationPost/REPORT.md`). Runtime/creation moved
9,645/9,691 → 9,713/9,759 bytes (+68/+68). Exact cold gas moved:
`recordLiability` 264,929 → 193,965 (-70,964), `recordFunding` 786,321 → 679,859
(-106,462), liability view 4,099 → 4,035 (-64), funding-record view 3,306 →
4,109 (+803), senior aggregate 828 → 1,000 (+172), and conservation 2,436 →
2,347 (-89). Gas was secondary evidence measured after correctness. Parked
lifetime/index/materialization semantics, tranche cardinality, activation, and
owner decisions remain unchanged.

The later allocation-result/origin gate passed 12/12 parent result tests at
10,000 fuzz runs, the prior 10/10 split suite at 10,000, 14/14 legacy tests at
10,000, 11/11 Stage-5 composition tests at 10,000, 30/30 provenance tests, an
exact 61/61 ABI comparison, and the 279-shape dormancy self-test plus live scan.
The pre/post targeted campaigns killed 18/18 and 22/22 mutants and fresh source
review was clean (`scripts/targeted-mut-lender-allocation-result-pre.sh`;
`mutation_campaign/LenderAllocationResultDerivationPre/REPORT.md`;
`scripts/targeted-mut-lender-allocation-result-post.sh`;
`mutation_campaign/LenderAllocationResultDerivationPost/REPORT.md`).
Runtime/creation fell 9,713/9,759 → 9,485/9,531 bytes (-228/-228). Parent paired
gas saved 51,261 on senior-only and junior-only `recordFunding`, 80,222 on both,
8,006 on each first allocation-lot shape and 6 on repeats, 21 on funding-record
reads, 16/2,016 on fresh/replay preflight, and 15 or 16 on replay write, paging,
and conservation. First/repeat means identical same-test ordering with
`vm.cool(address)`, not strict all-slot cold/warm proof. State gas is secondary
evidence; the satellite remains dormant and unwired.

### 5.4.1 Historical keeper-reserve getter optimization

The earlier processed-derivation optimization preserved the then-current
36-entry public ABI for a no-custody per-vault contribution, withdrawal, and
keeper-execution satellite. The measurements below describe that historical
baseline; the tenure-share accounting substrate adds an ABI and changes
withdrawal behavior as specified in §5.4.2.
Successful withdrawal and execution amounts are nonzero and permanent. Their
mappings therefore store only `amountNative`, moving each operation from 2
storage words to 1, while `withdrawalFacts` and `executionFacts` preserve the
exact raw `(uint256 amountNative, bool processed)` tuple by deriving `processed`
as `amountNative != 0` (`contracts/interfaces/IKeeperExecutionReserveLedger.sol:4-52`;
`contracts/vaults/KeeperExecutionReserveLedger.sol:35-36,126-198`).

Bound-vault auth, identity, nonzero amount, replay/conflict, reserve, and
write/event validation retain their order. Exact replay returns `false` after
full reserve depletion; conflicting reuse keeps its existing error and
precedence. Execution identity remains the full ordered
`keccak256(abi.encode(ticketId, executionId))` pair. Events, aggregate and
contributor/tenure accounting, contribution behavior, and conservation are
unchanged (`contracts/vaults/KeeperExecutionReserveLedger.sol:99-218`).

The focused proof passed 12/12 at 10,000 fuzz runs, the legacy ledger suite
13/13, Stage-5 composition 11/11 at 10,000, and provenance 30/30. Both pre- and
post-refactor targeted campaigns killed 25/25 mutants, and fresh review was
clean (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:145-489,587-650`;
`test/KeeperExecutionReserveLedger.t.sol:91-309`;
`mutation_campaign/KeeperProcessedDerivationPre/REPORT.md`;
`mutation_campaign/KeeperProcessedDerivationPost/REPORT.md`). The exact
same-source paired harness at `/private/tmp/keeper-processed-gas-measure` passed
13/13 on the parent rerun with identical digest `0x336645...bf17b`. First
`recordWithdrawal` moved 73,842 → 51,461 (-22,381), and first
`debitExecution` moved 74,639 → 52,258 (-22,381). Exact replay after depletion
moved 7,661 → 5,549 for withdrawal and 7,755 → 5,643 for execution (-2,112
each). First/cached `withdrawalFacts` moved 5,621/1,660 → 3,512/1,551
(-2,109/-109); `executionFacts` moved 5,722/1,764 → 3,613/1,655
(-2,109/-109). Creation/runtime size fell 3,121/3,075 → 2,981/2,935 bytes
(-140/-140). The `vm.cool` first/cached labels are a same-test paired
diagnostic, not proof that every slot was cold or warm. Gas is secondary
evidence and did not drive correctness. No production contract or deploy
script constructed or mutated this ledger in that historical optimization.
The compaction itself added no activation or wiring.

### 5.4.2 No-custody curator-tenure keeper reserve ledger

The current no-custody ledger credits every contribution, including third-party
sponsorship, to the active curator tenure reported by the bound
`CuratorCarryLedger`. Nontransferable shares represent each tenure's live claim;
productive keeper spending lowers share value pro rata. An exact-once
`(ticketId, executionId)` budget lock must cover a debit, and disabling
automation removes the configurable floor from withdrawal calculations without
releasing any existing lock. The old ownerless `recordWithdrawal` selector
always reverts. A vault-authenticated withdrawal requires a share request,
fourteen elapsed days, and execution before the following two days expire. It
burns shares at the current exchange rate, checks the live owner balance and
vault-wide excess over locks and the enabled floor, and leaves a partial
request's unburned shares eligible only within that same window. A request
also snapshots its maximum native value so mint rounding cannot make later
contributions withdrawable under the older cooldown.

Each execution records its pre-debit share epoch and owner-checkpoint sequence.
Historical per-tenure loss remains queryable after full depletion and a
successor refill, while division residue is neutral. This records facts for
future capped junior recovery; it does not pay recovery, hold assets, authenticate
venue productivity, or itself connect the reserve to custody. The manual adapter in §5.4.2a supplies that separate path. Historical focused
reserve tests passed 15/15 (four bounded fuzz cases at 256–257 runs each).
Getter compatibility passed 2/2 and dormancy self-tests passed 320 shapes.
Current factory and SupplyFacet paths wire manual contributions, configuration
and historical withdrawals. Source-fee routing and work spending remain absent.
The current production scan is red with seven unfinished activation edges.

### 5.4.2a Manual physical custody adapter (PORT-ONLY, scoped native verified 2026-10-31)

The no-token ledger now has a separate manual custody adapter. Vault→incentive forwarding has no preguard external/value effects; the four supply-facet entrypoints apply delegated/nonReentrant in vault context (`CuratorVault.sol:1129-1172`; `CuratorIncentiveFacet.sol:136-152`; `CuratorSupplyFacet.sol:115-178`). Factory-owned immutable `CuratorEscrowDeployer` holds both escrow creation bytecodes and permits only that factory, preserving factory policy/maps/salts (`CuratorVaultFactory.sol:219`; `CuratorEscrowDeployer.sol:9-28`). Factory construction pins the implementation/code hash, clones and maps the reserve ledger before vault CREATE2, then initializes the vault/Carry binding. The constructor reads that mapping into appended incentive storage (`CuratorVaultFactory.sol:166-214,240-264`; `CuratorVault.sol:609-620`; `CuratorIncentiveStorage.sol:114-116`).

| Entrypoint / state | Contract and obligation |
|---|---|
| `contributeKeeperReserve(amountNative)` | Vault→incentive→guarded supply path validates factory/ledger/Carry and active consenting tenure, lazily resolves canonical paired-token escrow, checks existing backing, exact sponsor debit/escrow credit, tenure stability, then ledger share credit (`CuratorSupplyFacet.sol:115-140,181-214`). No voluntary ownerlessness/admission/Tracker gate or eligibility benefit follows. |
| `configureKeeperReserve(enabled, floorNative)` | Active consenting curator only, through bound-vault ledger auth. Existing locks remain (`CuratorSupplyFacet.sol:143-149`; `KeeperExecutionReserveLedger.configureReserve`). |
| `requestKeeperReserveWithdrawal(tenureId, shares)` | Historical tenure curator only, with original share/native-value snapshot (`CuratorSupplyFacet.sol:151-156,217-222`; `KeeperExecutionReserveLedger.sol:255-271`). |
| `executeKeeperReserveWithdrawal(tenureId, amountNative)` | Historical owner, `[14d,16d)` window, current share value and original caps, locks/floor. Ledger debit precedes exact immutable escrow release, with atomic rollback (`CuratorSupplyFacet.sol:158-178`; `KeeperExecutionReserveLedger.sol:273-316`; `KeeperExecutionReserveEscrow.sol:34-49`). |
| Factory/ledger/nonce storage | Appended `keeperReserveFactory`, `keeperReserveLedger`, `keeperReserveOperationNonce`; IDs domain-separate contributions and withdrawals (`CuratorIncentiveStorage.sol:114-116`; `CuratorSupplyFacet.sol:244-245`). |
| Escrow immutable vault/token/ledger | One permanent lazy escrow per recognized actual CuratorVault. Resolve registry→Transmuter paired asset on funding, with no fallback. Prewiring creation remains possible. Withdrawals use the already pinned token, not current registry/admission/curator (`CuratorVaultFactory.sol:327-367`; `CuratorSupplyFacet.sol:225-241`). |

Raw paired native units apply even when the CuratorVault asset is CDT. V7 passed all nine custody tests, including the 10,000-run decimals 0..77 property with seed 0x5c3; ten other selected properties ran 256 times each. `held >= availableNative` preserves unbooked donations without ownership credit. Escrow funds do not enter vault NAV/buffer/principal/feeBuffer. Source-fee attribution, K2 coordinator, work-budget/payout integration, points and historical recovery remain separate (`docs/CS3-KEEPER-RESERVE-CUSTODY.md`; `test/KeeperReserveCustody.t.sol:testFuzz_ReserveRoundTripPreservesSegregation`). No Quint/Apalache/L6 or gas result is claimed. Historical failed sizes, current scoped evidence and unwaived gates are retained in the custody memo.

### 5.4.2b Protocol-payment delivery module (PORT-ONLY, V7 scoped native verified 2026-10-31)

`ITransmuteSwap` moved from CuratorVault's inline declaration to `contracts/interfaces/ITransmuteSwap.sol:11-13`, preserving name/signature. `CuratorIncentiveFacet.deliverProtocolPayment` is an existing-facet delivery module, not a new public vault method or fallback. No storage field or economic rule is added.

| Entrypoint | Guard, inputs, effects and obligations |
|---|---|
| `settleProtocolPayment()` | Permissionless, outer `nonReentrant`. Recognition, idle, arrears, curator priority and baseline math stay in CuratorVault. Positive actual calls typed delegate with canonical asset/CDT/Registry/tracker/distributor arguments (`CuratorVault.sol:961-1058`). |
| `deliverProtocolPayment(actual, asset, cdt, registry, tracker, revenueDistributor)` | `delegated`, no nested guard. In vault context, CDT transfer precedes Registry record. Paired branch preserves approval, transmute(false), approval zero, measured native debit, CDT transfer and Registry record. Return `(settledNative, paidCdt)` feeds vault accounting. Late failure must roll back all progress (`CuratorIncentiveFacet.sol:330-360`). |
| `_forwardKeeperReserve()` | Only four modifier-free terminal facades. Standard direct delegatecall, exact revert bubbling, selector-derived zero/32-byte return, short-return rejection. Supply leaf completes guard cleanup before terminal return (`CuratorVault.sol:1129-1172`; `CuratorSupplyFacet.sol:115-178`). |

V-CPD-1 in the architecture obligations covers guard/custody/order/rollback. Seven actual-vault/facet boundary tests use unit Registry/converter mocks and passed in V7. Two existing custody tests now require returned-ID ledger facts and exact reentrancy failure from a legitimate funded callback (`test/CuratorProtocolDeliveryBoundary.t.sol:113-202`; `test/KeeperReserveCustody.t.sol:214-219,460-496`). Current parent-verified evidence (2026-10-31) is 205 selected native tests (93 main + 112 legacy, 11 suites), both local deployment simulations exit 0, eight affected runtime and seven static argument-inclusive initcode checks pass, and CuratorVault runtime 24,192 bytes (384 margin). Dynamic construction is source-guard/tested factory-success/oversized-input evidence, not a universal numeric constructor bound. Source-only selectors exit 0 and six focused compiled pairs pass, without claiming the full repository compiled gate. The isolated guard baseline passes/comparison fails as intended, with production guard retained; no mutation percentage. Dormant scan seven edges and current default master-target precommit Rust drift 372 diagnostics (359 missing references + 13 history-selected metadata lines) stay red/unwaived. Historical v3–v6 size failures remain in `docs/CS3-KEEPER-RESERVE-CUSTODY.md`, alongside receipts and limits: no full CI/formal/new coverage/new gas/full Carry/Stage-5/deployment claim.

### 5.4.3 Dormant K2 work-root and stage-budget facts

`KeeperWorkRootLedger` binds one vault and records one immutable fee-funded
ceiling and four stage-base maxima per work root. Its stable action key includes
the vault, root, stage, and authenticated attempt/progress index, never quote
version. An exact venue/recognition pair may create only one source yield lot;
that lot's cumulative fee-derived credit is bounded by
`floor(grossYield * 500 / 10_000)`. Root-bound credits also consume the work
root's frozen fee ceiling and a stage budget. Credits explicitly identify
keeper-first job escrow, curator-owned reserve, or direct yield reward; all
three routes share the source-lot allowance. A curator-reserve contribution
may instead be recorded before any work root exists. This rootless fact charges
the same source allowance exactly once but consumes no root ceiling or stage
budget. Rootless and root-bound curator-reserve credits share one route total,
while distinct credit facts prevent replay across both forms. Route totals
preserve provenance without granting ownership or moving assets.
There is no untagged source-credit entry point. Voluntary base funding and
job-specific supplements are recorded separately without a source-lot charge.
A paid START requires the full configured FINALIZE base budget locked as a
separate fact, so PROGRESS and REKICK cannot spend it. Voluntary zero-reward
START/FINALIZE facts require no funding. Each action can be recorded as paid
only once even if a quote version
changes, and replayed credit IDs cannot alter their original kind, source,
action, amount, or route.

These facts are not physical custody or a payment authorization. The future
atomic coordinator must authenticate bounded exit demand, source yield,
productive work, real budget backing and reservation, quote/minimum reward,
senior fee priority, and asset transfers. A source credit already charged on
another funding rail cannot be charged again here. Route tags do not
authenticate fee origin, create nonwithdrawable escrow, mint actual reserve
ownership, or authorize payment. This journal does not perform later reserve
reimbursement: execution-to-later-lot linkage and source group sealing remain
owner decisions. Parent focused suite passes 13/13 with 256 fuzz runs; the
source-derived dormancy detector passes 323 activation shapes
and reports no production construction or mutation.

A test-only coordinator composes this journal with the separate curator-tenure
reserve ledger in one external transaction. Before a paid START it compares the
full configured FINALIZE amount with both the work fact lock and the reserve's
job-specific lock. An underfunded or overcommitted reserve lock rejects START;
if a later journal rejects, the earlier reserve debit rolls back. The test-only
source-credit path binds one credit ID across both journals and proves rollback
when either the source allowance or the active-tenure check rejects. Rootless
prefunding is recorded before any work root and atomically mints active-curator
tenure reserve shares in the fixture. Later budget locking uses the reserve's
actual available balance; the test-only stage facts do not establish a source-
to-job provenance assignment. The
coordinator asserts exact-once START/FINALIZE debits, reserve conservation, and
historical owner loss after changed tenure proportions and depletion/refill.
Its focused suite passes 14/14 (`test/KeeperWorkRootReserveComposition.t.sol`).
The fixture supplies no real tokens or venue proof, so it cannot establish
physical custody, productive execution, source authentication, or payout.

`KeeperCarrySourceReceipt` is a separate view-only verifier for an existing
positive Carry withdrawal observation. Given a caller-pinned Carry ledger and
expected vault, it checks the exact raw-lot index and full withdrawal receipt,
then derives domain-separated K2 lot and recognition IDs from the Carry address,
withdrawal batch/entry coordinates, and receipt hash. The derived amount is
the Carry ledger's own asset-native realized yield; the result includes that
asset address and does not convert it to the Transmuter paired asset or certify
a curator fee allowance. Zero-yield withdrawals have no positive raw lot.
Focused real-ledger tests pass 6/6 across partial, donated, batched, altered,
substituted-ledger, and zero-yield receipts. A production caller must pin the
canonical Carry address and separately prove source-to-fee eligibility and
exact paired-asset funding before any keeper credit is activated.

### 5.5 Dormant Stage-5 provenance view

`ICarryStage5FactoryView` describes the primary factory's five Carry satellite
implementations and per-vault mappings, its BO1 recovery implementation and
mapping, the bond escrow mapping, and the liability authority address plus
codehash. The factory creates these dormant ledgers and binds a paired vault's
recovery clone to its escrow; that construction does not activate Stage-5
payments (`contracts/interfaces/ICarryStage5ProvenanceManifest.sol:4-29`).

`CarryStage5ProvenanceManifest` pins the factory, Registry, Transmuter,
SacrificeLedger, paired-credit factory/clone/implementation/authority, five
Carry satellite implementations, and the BO1 recovery implementation at
construction. `verify(vault)` accepts only the
conjunction of fixed runtime codehash and two-sided
implementation/factory/vault identity for each EIP-1167 satellite, initialized
state and exact cross-ledger links, the published liability authority, canonical
Registry↔factory/Transmuter and Transmuter↔SacrificeLedger bindings, and the
vault's paired asset. For paired vaults, the recovery clone must also name the
factory, vault, and authorized escrow; the factory's escrow must point back to
that clone and name the same vault, Registry, and paired asset
(`contracts/vaults/CarryStage5ProvenanceManifest.sol:85-191,196-333`).
All probes use a 50,000-gas `staticcall` and require exactly 32 return bytes, so
revert and malformed returndata become `false` within the read-only boundary
(`contracts/vaults/CarryStage5ProvenanceManifest.sol:357-389`). The 41/41
focused tests establish read-only local evidence; runtime/creation size is
12,128/16,226 bytes. Factory-created dormant satellites exist, but no Stage-5
payment, recovery funding, or payout is activated, and no economic choice is
resolved (`test/CarryStage5ProvenanceManifest.t.sol:350-583`;
`scripts/check-carry-dormant-boundaries.py`).

### 5.6 Position-carry exposure facts and Carry UX lens (dormant)

`IPositionCarryExposureLedger` defines the E1 no-custody fact boundary for live
Transmuter exposure. Each permanent increment binds one borrower position,
source CuratorVault, original opaque-native exposure, and retired exposure.
Recovery names one exact increment. Original and retired lifetime counters are
stored at increment, position-vault, position, vault, and whole-ledger scope.
The increment live view was already derived; the four aggregate live mirrors
have now been removed, and the position-vault, position, vault, and global live
getters derive exact `original - retired`. Their ABI metadata and signatures are
unchanged (`contracts/interfaces/IPositionCarryExposureLedger.sol:4-69`;
`contracts/vaults/PositionCarryExposureLedger.sol:13-229`). Identical retries
return `false`; conflicting reuse, an unknown increment, over-retirement, or
checked-arithmetic failure reverts atomically. The ledger holds no assets and
makes no outgoing call (`test/PositionCarryExposureLedger.t.sol:90-309`). Four
storage roots and eight writes were removed; runtime/creation size fell from
3,662/3,855 to 3,263/3,456 bytes. The stored lifetime counters and cleared-max
blocker are unchanged, and repair semantics remain parked as owner choice 7
(`test/PositionCarryExposureLedger.t.sol:251-293`).

Equivalence evidence is complete for this dormant simplification: the
parent-focused suite passed 23/23 at 10,000 fuzz runs before the later
conservation expansion, and the final parent-run expanded suite passed 24/24 at
10,000. Exact ABI comparison was clean. The final parent-run targeted campaign
killed all 15 live-expression and conservation-tuple mutants, with no survivor,
runner error, or compile-only kill
(`test/PositionCarryExposureDerivationEquivalence.t.sol`;
`mutation_campaign/E1LiveDerivation/REPORT.md`). Exact pre-refactor bytecode
measurement saved 91,462 gas on one cold increment and 9,348 on one cold
recovery; four aggregate live reads cost 8,924 more, while four conservation
reads saved 9,090. Gas evidence remains subordinate to the equivalence and
mutation gates.

The immutable coordinator is only an access-control fact. This dormant
contract does not prove that coordinator's provenance, authenticate a draw or
recovery, or choose an ID derivation. E1 activation therefore requires one
canonical atomic coordinator that binds each write to the real Transmuter
value movement, borrower position, and source CuratorVault and derives
collision-free deterministic increment and recovery IDs from that lifecycle.
No production contract or deployment script constructs or mutates the ledger.
The Carry dormancy detector derives both mutators from the interface and rejects
production construction, typed and inherited-interface calls, import aliases,
selectors, and exact signature dispatch (`scripts/check-carry-dormant-boundaries.py`).

`CarryLens` is independent stateless read infrastructure. It aggregates current
Registry, rate-index, carry-ledger, escrow, CDP, allocator, and vault facts under
fail-contained calls and rechecks canonical bindings. False availability means
unknown and must never be rendered as economic zero. The result bounds borrower
destinations to three and redemption venues to ten. Stage-5 keeper-floor data
is explicitly unavailable through `keeperFloorAvailable == false`. The borrower
result exposes only current CDP coverage and current allocator destinations;
historical E1 increments/recoveries and a history-available claim are absent.
`rateHealth` separately reports the active declaration, pending declaration,
activation deadline, and deadline maturity. It does not promote either notice
field into observed-funded rank (`contracts/lens/CarryLens.sol:186-198,315-338`).
The lens has no storage authority, mutation, or production deployment wiring
(`contracts/lens/CarryLens.sol:147-298,300-637`;
`test/CarryLens.t.sol:411-701`).

---

## 6. The `IOracleMin` interface

Declared inline at the top of `Cdp.sol` (and equivalent file-scope
declarations in `LtvDisco.sol`, `Auction.sol`, `LiquidationEngine.sol`):

```solidity
interface IOracleMin {
    function getPrice(bytes32 asset) external view returns (uint256, uint256);
    function isPriceSafe(bytes32 asset) external view returns (bool);
}
```

(`Cdp.sol:35-37`)

### 6.1 Consumption patterns

#### Cdp._creditPriceForController — try/catch defense

`Cdp.sol:1893-1900`:

```solidity
function _creditPriceForController() internal view returns (uint256) {
    bytes32 denom = creditAssetDenom;
    try oracle.isPriceSafe(denom) returns (bool safe) {
        if (!safe) return 0;
        // … getPrice path
    } catch {
        return 0;
    }
}
```

A reverting oracle cannot tank the CDP — it returns a conservative
zero, and the caller's downstream logic treats that as "no price,
revert at the using site". The try/catch envelope is the proof obligation
that `Cdp` is **defensive against oracle revert paths**.

#### Cdp._safeDiscoLtv — same shape for Disco

`Cdp.sol:1942-…`:

```solidity
function _safeDiscoLtv(ILtvDiscoRateView view_, bytes32 denom) internal view returns (uint256) {
    try view_.queryAverageLTV(denom) returns (uint256 ltv) {
        return ltv;
    } catch {
        return 0;
    }
}
```

A misbehaving Disco does not revert the CDP path; it just returns 0
LTV, which `Collateral.currentMaxLTV` correctly treats as
"unavailable → fall back to `temp_ltv`".

### 6.2 The `whenPriceSafe` consume rule

Any state-changing CDP entry point that touches a price MUST:

1. Read `oracle.isPriceSafe(denom)` (or call a function modified by
   `whenPriceSafe(denom)`).
2. Revert with a typed error (`PriceUnsafe(denom)` —
   `Cdp.sol:1639`) on `false`.

The Oracle's `whenPriceSafe` modifier is the load-bearing single
checkpoint. No organ may read a price out-of-band of this gate.

---

## 7. State variables (per contract)

### 7.1 `Oracle`

```
sources                : mapping(bytes32 => OracleSource)      // line 74
fallbackPrices         : mapping(bytes32 => PriceTuple)         // line 75
circuitBreaker         : mapping(bytes32 => bool)               // line 76
oracleFactory          : address                               // line 86  (PORT-ONLY AAW-A1)
adapterSource          : mapping(bytes32 => address)           // line 91  (PORT-ONLY AAW-A2)
fallbackStalenessS     : uint256                                // line 82
maxDeviationPct        : uint256                                // line 83
cbTripThresholdPct     : uint256                                // line 84
MIN_TICK / MAX_TICK    : int24 private constant                 // 145-146
MIN_TWAP_SECS          : uint32 public constant = 300           // line 153
```

Plus inherited from `MembraneAccessControl`:

```
owner, governance, pendingOwner : address
pendingChanges                   : mapping(bytes32 => ConfigChangeRequest)
```

### 7.2 `TwalOracle`

```
BUFFER_CAP             : uint256 public constant = 48           // line 67
SAMPLE_BUCKET_S        : uint256 public constant = 1800         // line 71
DEFAULT_TWAL_WINDOW_S  : uint256 public constant = 30 days      // line 77
_observations          : mapping(bytes32 => Observation[48])    // line 100  (internal)
head                   : mapping(bytes32 => uint256)            // line 104
count                  : mapping(bytes32 => uint256)            // line 109
assetRegistered        : mapping(bytes32 => bool)               // line 116
isWriter               : mapping(address => bool)               // line 121
```

### 7.3 `Collateral`

```
ONBOARDING_WINDOW_DURATION : uint256 public constant = 90 days  // line 53
assets        : mapping(bytes32 => AssetParams)                 // line 56
assetExists   : mapping(bytes32 => bool)                        // line 60
discoOracle   : IDiscoOracle                                    // line 64
```

---

## 8. Entry points (per contract)

### 8.1 `Oracle`

| Function | Auth | Mutates |
|---|---|---|
| `addAsset` | `onlyOwner` | `sources[asset]` |
| `editAsset` | `onlyOwner` | `sources[asset]` |
| `removeAsset` | `onlyOwner` | `sources[asset]` |
| `setFallbackPrice` | `onlyGovernance` | `fallbackPrices[asset]`, optional `circuitBreaker[asset]` |
| `tripCircuitBreaker` | permissionless | `circuitBreaker[asset]` |
| `resetCircuitBreaker` | `onlyGovernance` | `circuitBreaker[asset]` |
| `forceClearFallback` | `onlyGovernance` | `fallbackPrices[asset] := zero` |
| `setOracleFactory` | `onlyOwner` (PORT-ONLY AAW-A1) | `oracleFactory` |
| `setAdapterSource` | `onlyOwner` (PORT-ONLY AAW-A2) | `adapterSource[asset]` |
| `requestConfigChange` | `onlyOwner` (inherited) | `pendingChanges[fieldId]` |
| `cancelConfigChange` | `onlyOwner` (inherited) | `pendingChanges[fieldId]` |
| `executeConfigChange` | permissionless (inherited) | one of `fallbackStalenessS`, `maxDeviationPct`, `cbTripThresholdPct` |
| `getPrice` | view, gated by `whenPriceSafe` | — |
| `getRawPrices` | view | — |
| `isPriceSafe` | view | — |

### 8.2 `TwalOracle`

| Function | Auth | Mutates |
|---|---|---|
| `registerAsset` | `onlyOwner` | `assetRegistered` |
| `addWriter` / `removeWriter` | `onlyOwner` | `isWriter` |
| `recordObservation` | writer/owner/gov | ring slot + `head` + `count` |
| `getTimeWeightedAverageLiquidity` | view | — |
| `queryTwal` | view | — |
| `observationAt` / `latestObservation` | view | — |

### 8.3 `Collateral`

| Function | Auth | Mutates |
|---|---|---|
| `addAssetAtInstantiate` | `onlyOwner` | `assets`, `assetExists` |
| `addAssetAutonomous` | `onlyOwnerOrGovernance` | `assets`, `assetExists` (window stamped) |
| `updateAsset` | `onlyOwner` | mutable fields only |
| `setDiscoOracle` | `onlyOwner` | `discoOracle` |
| `currentMaxLTV` | view | — |
| `isAssetInOnboarding` | view | — |
| `isValidCollateral` | view | — |
| `requireWithdrawAllowed` | view | reverts |
| `requireBorrowAllowed` | view | reverts |

### 8.4 (REMOVED) `VersionRegistry`

The `VersionRegistry` contract and its 5 per-organ `versionRegistry`
slots / `onlyRegisteredVersion` modifiers were deleted under the
frozen-core pivot (2026-05-15). See `00-protocol-architecture.md` §4
and `AUTONOMOUS_COLLATERAL.md` §9 for the replacement model
(frozen core + third-party extension contracts). There is no longer an
append-only registry of protocol versions; the substrate is deployed
once and frozen.

---

## 9. Invariants

### 9.1 `Oracle` (cited at `contracts/invariants/OracleInvariants.sol`)

| ID | Statement | Cost | Runtime status |
|---|---|---|---|
| `inv_staleness_capped` | `0 < fallbackStalenessS ≤ MAX_ORACLE_STALENESS_S` | cheap | enforced at every write |
| `inv_max_deviation_capped` | `maxDeviationPct ≤ MAX_PRICE_DEVIATION_PCT` | cheap | enforced at every write |
| `inv_trip_threshold_at_least_max_deviation` | `cbTripThresholdPct ≥ maxDeviationPct` | cheap | enforced cross-field at every write |
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | enforced at every owner/gov update |
| `inv_no_unilateral_capital_loss_path_OR` | conjunction | composite | composite of above |

### 9.2 `TwalOracle` (cited at `quint/shared/twal_oracle.qnt`)

| ID | Statement | Cost | Runtime status |
|---|---|---|---|
| `inv_buffer_capped` | `count[asset] ≤ BUFFER_CAP` | cheap | enforced by saturating arithmetic in `recordObservation` |
| `inv_at_most_one_sample_per_bucket` | bucket-dedup property §2.6 | quadratic — FV-only | enforced by the dedup branch |
| `inv_owner_governance_distinct` | inherited | cheap | inherited |
| `inv_amount_withdrawn_under_amount` | vacuous (no custody) | structural | n/a |
| `inv_schedule_withdrawn_under_total` | vacuous | structural | n/a |
| `inv_total_allocation_under_cap` | `count ≤ BUFFER_CAP` (the only allocation-like field) | cheap | folded into `inv_buffer_capped` |
| `inv_no_unilateral_capital_loss_path_VS` | conjunction | composite | composite |

### 9.3 `Collateral` (cited at `contracts/invariants/CollateralInvariants.sol`)

| ID | Statement | Cost | Runtime status |
|---|---|---|---|
| `inv_max_ltv_bounded` | `∀ a ∈ basket. a.max_LTV ≤ max_ltv_cap` | expensive | structural — `temp_ltv` checked at register |
| `inv_max_ltv_hard_cap` | `∀ a ∈ basket. a.max_LTV ≤ MAX_LTV_HARD_CAP` | expensive | structural — `_registerAsset` checks |
| `inv_owner_governance_distinct` | inherited | cheap | inherited |
| `inv_no_unilateral_capital_loss_path_COL` | conjunction | composite | composite |
| `inv_instantiate_assets_bypass_onboarding` | history witness | ghost | FV-only |
| `inv_autonomous_windows_in_future_when_created` | history witness | ghost | FV-only |
| `inv_onboarding_end_immutable` | structural | cheap | enforced by `updateAsset` revert paths |

### 9.4 `MembraneAccessControl` (cited at `quint/lib/access_control.qnt`)

| ID | Statement | Cost | Runtime status |
|---|---|---|---|
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | enforced at init, proposeOwnerTransfer, updateGovernance |
| `inv_pending_change_unique_per_field` | `∀ fieldId. ¬(2 active requests)` | cheap | enforced by `ChangeAlreadyPending` |
| `inv_timelock_window_well_formed` | `unlockTime = createdAt + 14d; expireTime = unlockTime + 2d` | cheap | structural — set by constructor |
| `inv_zero_address_never_owner_or_governance` | `owner ≠ 0 ∧ governance ≠ 0` | cheap | enforced at init / update |

---

## 10. Lean theorem map

| Math.sol function | Lean theorem | File:line | Proof statement |
|---|---|---|---|
| `mulRatio(n, num, den)` | `DecimalMulRatio.multiplyRatio_le` | `Arithmetic/DecimalMulRatio.lean:28` | `multiplyRatio n num den ≤ n * num / den` |
| `feeSplit(d, n)` | `FeeSplit.fee_split_exact` | `Arithmetic/FeeSplit.lean:45` | `d ≤ DECIMAL_FRACTIONAL → fee + (n - fee) = n` |
| `accrueInterest(p, r, t)` | `InterestAccrual.accrued_additive` | `Arithmetic/InterestAccrual.lean:33` | `accrue(p, r, a) + accrue(p, r, b) ≤ accrue(p, r, a+b)` |
| `isqrt(n)` | `IsqrtMonotone.isqrt_bounds` + `isqrt_le_isqrt` | `Arithmetic/IsqrtMonotone.lean:26 / 21` | `isqrt(n)^2 ≤ n < (isqrt(n)+1)^2`; monotone |
| `liqFeeCap(callerFee, protoFee, repay, coll)` | `LiqFeeCap.liq_fee_cap_safe` | `Arithmetic/LiqFeeCap.lean:71` | `capped.mulRatio(repay, 1e18) + protoFee.mulRatio(repay, 1e18) ≤ coll` |
| `calcVT / calcBase` | `VTRate.roundtrip_le` | `Arithmetic/VTRate.lean:36` | `calcBase(calcVT(x, s, v), s, v) ≤ x` |
| `trancheWaterfall(amount, junior, senior)` | `TrancheWaterfall.waterfall_bounds` | `Arithmetic/TrancheWaterfall.lean:27` | per §4.1.7 |

Per `specs/LEAN_STATUS.md`, all seven theorems verify clean against
the pinned Mathlib commit `d7317655e2826dc1f1de9a0c138db2775c4bb841`.

---

## 11. Critical bug-fixes — REMEDIATION reference

Cross-referenced against the audit catalog. Each row is the
infrastructure-layer fix; the issue ID is the audit's; the Solidity
location is where the fix lives.

| Audit ID | Issue | Solidity fix |
|---|---|---|
| OR-5 | `tripCircuitBreaker(asset, observedPrice)` lets caller fabricate prices ⇒ free DoS | `Oracle.sol:254-286` — re-read UV3 on-chain; ignore caller hint |
| OR-6 | Post-flash-crash, `setFallbackPrice` is blocked by deviation gate | `Oracle.sol:307-310` — `forceClearFallback` emergency escape |
| OR-7 | Sub-300s TWAP collapses to spot read | `Oracle.sol:153, 592-594` — `MIN_TWAP_SECS = 300` enforcement |
| OR-14 | UV3-down silent swallow inside view | `Oracle.sol:484-498` — partial mitigation: `getRawPrices.valid = false` flag for off-chain monitor |
| P-20 | Transmuter accepts ghost-asset deposits | `Collateral.sol:205-210` — `isValidCollateral(asset)` public view; Transmuter calls it |
| C-1 | CDP could compute LTV against price not yet certified | `Cdp.sol:1639` — explicit `oracle.isPriceSafe` guard pre-LTV |
| C-5 | Same as above for asset reads | `Cdp.sol:696, 1893-1900` — try/catch envelope |
| Track 1.B | Duplicate `ZeroAddress` errors in every organ ⇒ ABI drift risk | `lib/AccessControl.sol:72` — single declaration, every organ inherits |
| Track 2.B | Per above (P-20) | per above |
| Track 2.D | Forced fallback clear was missing | per OR-6 above |
| AUC-D-01 | `Auction.swapForFee` didn't record revenue | `IPhaseD.sol:IRevDistRecordRevenue` — interface; Auction calls after transfer |
| A-D-09 | Bad-debt CDT not destroyed against supply | `IPhaseD.sol:IDebtBurnAgainstBadDebt` — interface; Debt burns the pulled CDT |

The CAPITAL_LOSS_SURFACE matrix tags each of the above with one or
more of `Mit_HardCap`, `Mit_Timelock`, `Mit_GovernanceMultisig`,
`Mit_StructuralImmutability`, `Mit_OnChainAttestation`. The
infrastructure layer is responsible for `Mit_HardCap`,
`Mit_Timelock`, and `Mit_StructuralImmutability`.

---

## 12. Verification obligations

Flat list of obligations the framework must discharge. Each is
checkable against the cited code site. **Difficulty** is the
heuristic estimate of how hard the obligation is to prove
automatically: T=trivial, E=easy (≤5 SLOC of proof script),
M=medium (chain across a function), H=hard (requires symbolic
execution OR an invariant lemma).

### Oracle

| ID | Statement | Affected functions | Difficulty |
|---|---|---|---|
| ORC-1 | constructor accepts `cbTripThresholdPct < maxDeviationPct` ⇒ revert | `constructor` | T |
| ORC-2 | `_resolvePrice` returns `uv3.price` whenever `uv3.valid` | `_resolvePrice` | T |
| ORC-3 | `_resolvePrice` reverts `PriceUnavailable` when both tiers absent/stale | `_resolvePrice` | E |
| ORC-4 | `whenPriceSafe` reverts iff (circuitBreaker tripped) ∨ (asset unconfigured) ∨ (both tiers unusable) ∨ (cross-tier deviation exceeded) | `_enforcePriceSafe`, `getPrice` | M |
| ORC-5 | `tripCircuitBreaker` cannot be tripped without an on-chain UV3 observation (OR-5) | `tripCircuitBreaker` | M |
| ORC-6 | `tripCircuitBreaker` reverts when deviation ≤ `cbTripThresholdPct` | `tripCircuitBreaker` | T |
| ORC-7 | `setFallbackPrice` rejects new prices that deviate by `> maxDeviationPct` (when prev exists) | `setFallbackPrice` | E |
| ORC-8 | `setFallbackPrice` auto-trips circuit breaker when deviation `> cbTripThresholdPct` | `setFallbackPrice` | E |
| ORC-9 | `forceClearFallback` is the only path that makes the next `setFallbackPrice` unbounded (OR-6) | `forceClearFallback` | E |
| ORC-10 | `_validateSource` rejects `twapSecs < MIN_TWAP_SECS = 300` (OR-7) | `_validateSource`, `addAsset`, `editAsset` | T |
| ORC-11 | `_validateStaleness` enforces `0 < v ≤ MAX_ORACLE_STALENESS_S` | `_validateStaleness` | T |
| ORC-12 | `getPrice` returns ≤ `1e18` when `isUsdPar = true` | `getPrice` | E |
| ORC-13 | `_isFresh` returns false on `updatedAt == 0` or `nowTs < updatedAt` | `_isFresh` | T |
| ORC-14 | `_readUniswap` returns `valid = false` on `pool == 0` or `twapSecs == 0` (defense-in-depth) | `_readUniswap` | T |
| ORC-15 | `_readUniswap` swallows `observe()` revert ⇒ `valid = false` | `_readUniswap` | E |
| ORC-16 | `_deviationPct` returns 0 when either input is 0 (no spurious deviation against an unset price) | `_deviationPct` | T |
| ORC-17 | [PORT-ONLY, AAW-A2] `setAdapterSource(asset, adapter)` reverts `FactoryNotSet` when `oracleFactory == 0` and `NotFactoryAdapter(adapter)` when `!IOracleTemplateFactory(oracleFactory).isAdapter(adapter)`; only a factory-minted adapter can become a source | `setAdapterSource` | E |
| ORC-18 | [PORT-ONLY, AAW — memo R2] When `adapterSource[asset] != 0`, `getPrice` (STEP GP-0.5) returns the adapter price and REVERTS `PriceUnavailable` on `ok == false` — NO fallthrough to routes/legacy; `isPriceSafe` (STEP IPS-0.5) returns the adapter's `ok` directly | `getPrice`, `isPriceSafe` | M |
| ORC-19 | [PORT-ONLY, AAW-A1] `setOracleFactory`/`setAdapterSource` are `onlyOwner` (launch-window); post-renounce `oracleFactory` and every `adapterSource[asset]` are frozen | `setOracleFactory`, `setAdapterSource` | T |
| ADP-1 | [PORT-ONLY, AAW] `Adapter4626Base.readPrice` returns `ok = false` (never a nonzero price) whenever the venue rate is unavailable, the realizability probe fails, or the underlying leg is unsafe/absent per `IOracleView.isPriceSafe`; upward rate moves are clamped to `lastAcceptedRate·(1 + maxYieldPerSecondWad·elapsed)`, downward moves pass instantly | `readPrice`, `_clamp`, `_probeRealizable` | M |
| ADP-2 | [PORT-ONLY, AAW] `OracleTemplateFactory`: `registerTemplate`/`unregisterTemplate` revert `RegistrationFrozenError` after `freezeRegistration()` (one-way latch); `isAdapter[a]` is true only for adapters minted by `deployErc4626Unwrap` or `deployExpirySeries`; the injected `oracle` is the factory's immutable canonical Oracle (never caller-supplied) | `registerTemplate`, `freezeRegistration`, `deployErc4626Unwrap`, `deployExpirySeries` | M |
| ADP-3 | [PORT-ONLY, ESA-A1/R1/R2] `ExpirySeriesAdapter._readRawRateWad` returns `(0, false)` whenever, pre-expiry, `ptToAssetRate` falls outside `[ONE − maxImpliedRatePerSecWad·t, ONE − baselineRatePerSecWad·t]` (`t = ptExpiry − block.timestamp`); post-expiry the band check is skipped and the raw rate is served | `_readRawRateWad` | M |
| ADP-4 | [PORT-ONLY, ESA-A2/R5] `isMember(denom, boundSy)` returns `false` (never reverts) when any of `token.SY() == boundSy`, `token.factory() ∈ {FACTORY_LEGACY,...,V6}`, `factory.isPT(token)` fails or returns unexpected data; every probe is a raw `staticcall` gated on `returndata.length == 32`, decoded only after the gate | `isMember`, `_staticAddr`, `_staticBool` | E |
| ADP-5 | [PORT-ONLY, ESA-A1/DFK-17] `OracleTemplateFactory.setSeriesBandConfig` reverts `RegistrationFrozenError` after `freezeRegistration()`, and `BandConfigInvalid` on zero `sy`/`underlyingDenom`, `twapDuration < MIN_TWAP_SECS`, `baselineRatePerSecWad >= maxImpliedRatePerSecWad`, `maxImpliedRatePerSecWad == 0`, or `maxImpliedRatePerSecWad > MAX_IMPLIED_RATE_PER_SEC_WAD_CAP` | `setSeriesBandConfig` | T |
| ADP-6 | [PORT-ONLY, ESA-R7] `deployExpirySeries` reverts `TemplateNotEnabled(ExpirySeries)` when unregistered, `NoBandConfig(sy)` when `seriesBandConfig[sy].underlyingDenom == 0`, and `MachineryCheckFailed(pt)` when the freshly minted adapter's own `isMember(pt, sy)` returns false; `isAdapter[adapter]` is set only after that check passes | `deployExpirySeries` | M |

### TwalOracle

| ID | Statement | Affected functions | Difficulty |
|---|---|---|---|
| TWO-1 | `count[asset] ≤ BUFFER_CAP` always | `recordObservation` | T |
| TWO-2 | `head[asset] < BUFFER_CAP` always | `recordObservation` | T |
| TWO-3 | bucket-dedup: no two valid slots share a bucket | `recordObservation` | M (induction on writes) |
| TWO-4 | `_twal` returns ≤ `max liquidity_i` over the window | `_twal` | H |
| TWO-5 | `_twal` returns 0 when `count == 0` | `_twal` | T |
| TWO-6 | `_twal` does not read past `count` valid entries | `_twal` | E |
| TWO-7 | `getTimeWeightedAverageLiquidity` reverts on unregistered asset / zero lookback / lookback > nowTs | entry | T |
| TWO-8 | unauthorized callers cannot `recordObservation` | entry | T |

### Collateral

| ID | Statement | Affected functions | Difficulty |
|---|---|---|---|
| COL-1 | `temp_ltv` and `onboarding_window_end` are post-registration immutable | `updateAsset` | T |
| COL-2 | `_registerAsset` rejects `denom == bytes32(0)` | `_registerAsset` | T |
| COL-3 | `_registerAsset` rejects `temp_ltv > MAX_LTV_HARD_CAP` | `_registerAsset` | T |
| COL-4 | `addAssetAtInstantiate` rejects non-zero `onboarding_window_end` | entry | T |
| COL-5 | `addAssetAutonomous` stamps `window_end = now + 90 days` regardless of input | entry | E |
| COL-6 | `currentMaxLTV` returns `temp_ltv` during window, else Disco-driven value, capped at `MAX_LTV_HARD_CAP` | `currentMaxLTV` | M |
| COL-7 | `requireWithdrawAllowed` reverts iff in window | entry | T |
| COL-8 | `requireBorrowAllowed` reverts iff in window AND `totalAfter > lentIntoTranche` | entry | T |
| COL-9 | `isValidCollateral(0)` returns false | entry | T (vacuous) |
| COL-10 | `isAssetInOnboarding(unknown)` returns false (no revert) | entry | T |

### AccessControl

| ID | Statement | Affected functions | Difficulty |
|---|---|---|---|
| AC-1 | `_initAccessControl` rejects zero or colliding addrs | init | T |
| AC-2 | `acceptOwnerTransfer` callable only by `pendingOwner` | entry | T |
| AC-3 | `acceptOwnerTransfer` re-asserts `pendingOwner ≠ governance` | entry | E |
| AC-4 | `updateGovernance` re-asserts `newGovernance ≠ owner` | entry | T |
| AC-5 | `requestConfigChange` rejects when there's already a pending request for `fieldId` | entry | T |
| AC-6 | `executeConfigChange` rejects pre-unlock or post-expire | entry | E |
| AC-7 | `executeConfigChange` is permissionless within window | entry | E |
| AC-8 | `_govOrTimelock(fieldId)` equivalent to Quint `gov_or_timelock_satisfied` | `_govOrTimelock` | M |
| AC-9 | `cancelConfigChange` deletes the pending entry | entry | T |
| AC-10 | After any owner / governance update, `owner ≠ governance ∧ both ≠ 0` | proposeOwnerTransfer, acceptOwnerTransfer, updateGovernance | E |

### Math

Each Math.sol function inherits the Lean theorem listed in §10. The
Tama framework's obligation is to demonstrate that the Solidity body
realizes the Lean function pointwise. The bridge file is
`specs/lean/MembraneSpec/Bridge/RustEncoding.lean` (named for the
Rust port; the Solidity port reuses the same bridge tactics).

| ID | Statement | Difficulty |
|---|---|---|
| MTH-1 | `mulRatio` Solidity = OZ `mulDiv` w/ floor = Lean `multiplyRatio` | E |
| MTH-2 | `feeSplit` realizes `fee_split_exact` | E |
| MTH-3 | `accrueInterest` realizes `accrued_additive` | M |
| MTH-4 | `isqrt` realizes `isqrt_bounds` | E |
| MTH-5 | `liqFeeCap` realizes `liq_fee_cap_safe` | M |
| MTH-6 | `calcVT/calcBase` realize `roundtrip_le` | M |
| MTH-7 | `trancheWaterfall` realizes `waterfall_bounds` | E |
| MTH-8 | `satSub` (from `CdpInternal.sol`) returns `max(a-b, 0)` | T |

### Constants

| ID | Statement | Difficulty |
|---|---|---|
| CST-1 | All `MAX_*` values are `≤ 1e18` (sane fixed-point range) | T |
| CST-2 | All `MIN_*_PERIOD_S` values are positive durations | T |
| CST-3 | `DEFAULT_TIMELOCK_REQUEST_S + DEFAULT_TIMELOCK_EXECUTE_S` is finite (uint64-safe) | T |
| CST-4 | `MAX_LTV_HARD_CAP < 1e18` (no 100%-LTV asset) | T |

### Carry withdrawal window

| ID | Statement | Difficulty |
|---|---|---|
| CWW-1 | A request is ineligible before `t + 14d`, executable through `t + 16d - 1s`, and ineligible at `t + 16d` without cleanup | T |
| CWW-2 | Executable amount never exceeds the request snapshot, its persisted downward cap, or caller-supplied current excess | E |
| CWW-3 | `capTo` is monotone non-increasing; a slash/balance reduction followed by new funding cannot restore old eligibility | E |
| CWW-4 | Partial consumption preserves the exact capped remainder; full consumption, a zero cap, or cleanup clears the request | E |
| CWW-5 | `request` rejects timestamps whose cooldown plus execution window cannot fit in `uint64` | T |

### Curator paired-bond escrow

| ID | Statement | Difficulty |
|---|---|---|
| CBE-1 | `pairedAsset.balanceOf(escrow) ≥ totalBonded + bridgeAvailable`; an underbacked `backedBond` or `backedBridge` read reverts | E |
| CBE-2 | Required native bond equals `ceil(ceil(trackedAum × 5e14 / 1e18) / pairedScale)` | E |
| CBE-3 | Registry AUM credit and Transmuter draw fail closed on a zero, code-less, noncanonical, under-bonded, or under-bridged escrow | M (cross-file) |
| CBE-4 | Loss incident IDs debit at most once, reduce share claims pro rata, cap pending withdrawals first, and deliver the exact paired amount to the impaired vault | M |
| CBE-5 | A withdrawal cannot consume post-request contributions or the live reserve; expiry relocks without a cleanup transaction | M |
| CBE-6 | Required native bridge equals `ceil(ceil(trackedAum × declaredRate × 14 / (1e18 × 365)) / pairedScale)` and is zero when AUM or rate is zero | E |
| CBE-7 | Bridge contributions credit the active curator under an independent share epoch and withdrawal window; bridge execution cannot consume later funding or current required bridge | M |
| CBE-8 | A φ debit is Registry-only, rejects zero inputs and duplicate φ incidents independently of loss incidents, transfers the exact ordinary-bond amount without touching bridge custody or invoking the vault callback, spreads the debit pro rata across unchanged shares, and preserves combined backing | M |

### Curator declared-rate notice

| ID | Statement | Difficulty |
|---|---|---|
| CRN-1 | Ordinary primary-vault increases remain pending for exactly seven days at the old active rate; replacement restarts, and equality/decrease clears pending | M |
| CRN-2 | Decrease remains φ-lock-gated; a φ-forced increase is immediate and reconciles any pending raise it subsumes | M (cross-facet) |
| CRN-3 | Vault-keyed notice survives succession and activates identically through permissionless apply, settlement, allowance, refresh, or redemption checkpoints | M (cross-organ) |
| CRN-4 | Proposal/replacement/cancellation/immature apply cannot move allowance state; late activation splits at original `validAt` with exact carried remainder and saturation | H (arithmetic / timing) |
| CRN-5 | CarryLens exposes active/pending/deadline/matured as separate UX facts and does not conflate them with observed-funded ranking | E |

### Adapter deployment conformance (2026-09-08 integration)

`DeployFullSystem` deploys `OracleTemplateFactory` with the canonical Oracle
and launch owner, wires `Oracle.oracleFactory`, and checks both directions
in `_assertConformance`. It also checks every autonomous bootstrap identity:
CDP → Disco, Disco → CDP/engine/queue, queue → Disco, engine → Disco,
and the two-way Disco ↔ Collateral/Oracle bootstrap and route-push links.
The core Collateral/Oracle peers are wired even when optional V3 enumeration
(factory/WETH) remains disabled; `Oracle.initialize(disco)` authorizes route
voting. Missing
engine authorization previously let genesis owner wiring pass while the
first autonomous bootstrap reverted `NotOwner` and rolled back.
The existing CI deployment simulation enforces this class detector.

The factory is intentionally still in its **pre-freeze launch state** after
this script: select template families, configure curated per-SY bands, and
freeze registration before renouncing launch control. This integration
neither enables unreviewed families nor implements the future TemplateVote
proposal. Adapter source assignment retains its owner-only pre-renounce gate.

### Tokenfactory

| ID | Statement | Difficulty |
|---|---|---|
| TKF-1 | `Tokenfactory.mint(token, _, 0)` reverts `MintAmountZero` | T |
| TKF-2 | `Tokenfactory.burn(token, _, 0)` reverts `BurnAmountZero` | T |
| TKF-3 | `Tokenfactory.send/pull` is a SafeERC20 wrapper; no-op on zero amount | T |
| TKF-4 | `MembraneToken.mint` requires `MINTER_ROLE`; `burn` requires `BURNER_ROLE` | E |
| TKF-5 | `DEFAULT_ADMIN_ROLE` can grant/revoke `MINTER_ROLE` / `BURNER_ROLE` | T |

### IPhaseD bundle

| ID | Statement | Difficulty |
|---|---|---|
| IFD-1 | Every Phase-D contract that implements an interface uses the exact `IPhaseD.sol` signature (no drift) | M (cross-file) |
| IFD-2 | Every cross-organ call casts through the interface — no direct concrete-type call across organs | M |
| IFD-3 | Optional sinks (Transmuter, PointsSystem) tolerate `address(0)` per the NatSpec contract | M |

### Historical lender allocation ledger

| ID | Statement | Difficulty |
|---|---|---|
| LYA-1 | Liability rounding is fixed at junior `floor(80%)` plus senior complement, and LF1 cumulative-prefix funding is invariant to installment partition; compact records reconstruct exact legacy split fields, immutable-vault origin, and lot IDs in O(1), while retained junior aggregate roots prevent global rerounding | A |
| LYA-2 | A funded lot uses only historical SacrificeLedger share-time for its fixed interval; current ownership and the current-supply paid-yield index have no authority over it | M (cross-file) |
| LYA-3 | Indexed whole/fraction plus explicit AR1 unallocated whole/fraction equals funded value; the compact lot retains the index basis and reconstructs all four result fields with overflow-safe `Math.mulDiv`/`mulmod`, and materialized value never exceeds indexed value | A |
| LYA-4 | `materializeUser` and `previewUser` accept only 1–32 lots and page partitioning preserves the final cursor, whole claim, and fractional carry | M |
| LYA-5 | Liability-key replay and consumption-ID replay are exact; conflicts, empty history, and overfunding revert before source consumption can persist | M (cross-file) |
| LYA-6 | Initialization authenticates the implementation-reporting factory; all later mutation is bound-vault-only and no entrypoint moves tokens | E |
| LYA-7 | Production derives one allocation per canonical vault-liability record and authenticates a bounded or aggregated funding-installment policy before permanent lots can be appended | H (cross-organ / liveness) |

### Keeper-execution reserve ledger

| ID | Statement | Difficulty |
|---|---|---|
| KERL-1 | A successful withdrawal or execution stores a permanently positive amount, so the rich getters derive exact processed presence as `amountNative != 0`; the 36-entry ABI, raw returndata order, events, aggregates, contribution behavior, and conservation remain unchanged | E |
| KERL-2 | Bound-vault auth, identity, nonzero amount, replay/conflict, reserve availability, and write/event validation retain their order; exact replay after depletion returns false, conflicts retain precedence, and execution identity uses the ordered full ticket/execution pair | M |
| KERL-3 | The ledger itself remains no-custody. Factory clones and manual escrow funding/withdrawal wiring are described in §5.4.2a; work execution and source-fee routing remain outside that adapter. Historical operation compaction makes no economic-policy decision | M (tooling / integration) |

### Position-carry exposure ledger and Carry lens

| ID | Statement | Difficulty |
|---|---|---|
| PCE-1 | Each permanent increment isolates one borrower position and source vault; recovery retires only the named increment, and every live getter derives exact `original - retired` from stored lifetime counters | A |
| PCE-2 | Coordinator-only mutation, exact retry idempotence, conflicting-reuse rejection, checked rollback, and absence of custody/outgoing calls preserve the raw-fact boundary | M |
| PCE-3 | Coordinator address binding is not economic authenticity; activation requires an atomic canonical coordinator and collision-free deterministic IDs tied to actual Transmuter draw/recovery facts | H (cross-organ / dormancy) |
| PCE-4 | Production construction and both mutation methods remain rejected by the Carry dormancy gate while declarations, the defining contract, and tests remain permitted | M (tooling / dormancy) |
| CL-1 | CarryLens is stateless/read-only, rechecks bindings, bounds dynamic results, and distinguishes unavailable facts from zero; keeper-floor and historical E1 data remain explicitly unavailable | M (UX / cross-organ) |

### Direct immutable venue-family provenance

| ID | Statement | Difficulty |
|---|---|---|
| DVF-1 | Factory and child construction reject ambiguous zero family facts; every required code-bearing address, including each nonzero optional asset, is checked during child construction (`contracts/vaults/DirectVenueFamilyBinding.sol:26-43,89-91`; `test/DirectVenueFamilyFactory.t.sol:143-174`) | T |
| DVF-2 | `predictBinding` and `createBinding` use the same semantic configuration hash, embedded child creation code, constructor arguments, salt, and CREATE2 formula; one semantic configuration registers at most once (`contracts/vaults/DirectVenueFamilyFactory.sol:49-68,79-120`; `test/DirectVenueFamilyFactory.t.sol:61-140`) | M |
| DVF-3 | Factory mappings, runtime codehash, and enumeration are committed only after successful construction; constructor failure is state-clean and retryable (`contracts/vaults/DirectVenueFamilyFactory.sol:53-76`; `test/DirectVenueFamilyFactory.t.sol:434-456`) | M |
| DVF-4 | Canonicality requires the selected factory mapping, child factory fact, and current registered runtime codehash; `conforms`, semantic-hash equality, foreign-family instances, and direct-constructor lookalikes cannot substitute (`contracts/vaults/DirectVenueFamilyFactory.sol:122-130`; `test/DirectVenueFamilyFactory.t.sol:176-211,248-287`) | M (cross-contract) |
| DVF-5 | Every immutable binding-field mutation changes runtime codehash, and a post-registration runtime mutation makes `isFactoryBinding` false (`test/DirectVenueFamilyFactory.t.sol:176-211,289-432`) | M |
| DVF-6 | Exact dispatcher allowlists prove the factory/child have identity and construction surfaces only, with no custody/execution, fallback/receive, proxy/clone, admin, initializer, upgrade, or delegate target; production construction and consumers remain absent (`test/DirectVenueFamilyFactory.t.sol:458-524`) | M (structural / dormancy) |

### Synchronous terminal ERC-4626 family

| ID | Statement | Difficulty |
|---|---|---|
| ST4626-1 | Permissionless direct-CREATE2 prediction/deployment, duplicate rejection, factory maps, child immutable factory, and registered/current runtime codehash form exact provenance (`contracts/vaults/SynchronousTerminal4626Factory.sol:43-93`; `test/SynchronousTerminal4626Family.t.sol:206-249`) | M |
| ST4626-2 | Exactly one terminal ERC-4626/asset pair is constructor-bound; intermediate and bridge assets are zero; code and venue-asset checks reject malformed configuration (`contracts/vaults/SynchronousTerminal4626.sol:54-116`; `test/SynchronousTerminal4626Family.t.sol:251-266`) | E |
| ST4626-3 | Exact terminal-token and inner-share balance deltas, zero residual allowance, and atomic rollback prevent lying returns, taxed transfer, short exit, reentrancy, or zero-mint behavior from creating or destroying authenticated rights (`contracts/vaults/SynchronousTerminal4626.sol:199-301,338-379`; `test/SynchronousTerminal4626Family.t.sol:268-281,309-332,389-414`) | H (external boundary) |
| ST4626-4 | The unchanged `authenticatedInnerShares()` ABI derives `totalSupply()` exactly; supply and beneficiary balances change only by measured venue-share deltas. Raw donations are inert and donation-induced ERC-4626 rounding cannot break authenticated-right conservation. Physical-backing checks remain independent; the removed mirror no longer detects arbitrary storage corruption or future off-invariant bugs (`contracts/vaults/SynchronousTerminal4626.sol:93-95,120-139,199-301,316-354`; `test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-423`; `test/SynchronousTerminal4626Family.t.sol:283-346,442-486`) | A |
| ST4626-5 | `withdraw` delivers the exact request or reverts; `redeem` retires exact inner rights including proven zero; bounded quote failure cannot masquerade as zero or retire rights (`contracts/vaults/SynchronousTerminal4626.sol:151-199,241-301,398-414`; `test/SynchronousTerminal4626Family.t.sol:295-387`) | H (external boundary) |
| ST4626-6 | Shares are nontransferable and unapprovable, and no owner/admin/initializer/upgrade/arbitrary-execute control surface exists (`contracts/vaults/SynchronousTerminal4626.sol:303-314`; `test/SynchronousTerminal4626Family.t.sol:488-507`) | E |
| ST4626-7 | Production construction/admission remains absent; child provenance does not authenticate venue semantics, and activation requires funded/fork candidate conformance | H (cross-organ / dormancy) |
| ST4626-8 | Bounded conversion/deposit/withdraw quotes forward the matching canonical inner ERC-4626 selectors, and immediate previews bound the measured mint/burn under multi-holder donation rounding (`contracts/interfaces/IExternalVenue4626.sol:18-35`; `contracts/vaults/SynchronousTerminal4626.sol:125-130,174-195`; `test/SynchronousTerminal4626Family.t.sol:442-486`) | M (external boundary) |

### Scheduled one-shot ERC-4626 family

| ID | Statement | Difficulty |
|---|---|---|
| SOS4626-1 | The ownerless permissionless factory directly deploys one controller-scoped child with immutable family, venue, terminal-asset, exact ABI/finality-profile, venue-codehash, and child-owned AsyncExitLedger facts; factory mapping, immutable factory, and current registered runtime codehash form provenance (`contracts/interfaces/IScheduledOneShot4626.sol:6-75`; `contracts/vaults/ScheduledOneShot4626Factory.sol:7-99`; `test/ScheduledOneShot4626Family.t.sol:227-268`) | M |
| SOS4626-2 | Controller-only, caller-owned request prevents third-party native-slot poisoning, proves the slot empty and terminal balances unchanged, retires the exact inner shares, burns the same child shares, and reserves the supplied basis in one durable ledger ticket; local epochs make repeated settled requests unique (`contracts/interfaces/IScheduledOneShotVenue.sol`; `contracts/vaults/ScheduledOneShot4626.sol:285-345`; `test/ScheduledOneShot4626Family.t.sol:313-373,575-584`) | H (conservation / replay) |
| SOS4626-3 | One active request prevents native clock reset; maturity gates attempts but no local deadline expires the ticket or rights (`contracts/vaults/ScheduledOneShot4626.sol:293-299,348-356`; `test/ScheduledOneShot4626Family.t.sol:293-348`) | M |
| SOS4626-4 | Permissionless finalization authenticates the opening status, claims into child custody, requires objective post-call status clearance and exact preservation of unrelated active inner shares, forwards the exact receipt only to the controller, and only then classifies terminal zero, shortfall, or gain; preexisting active-share loss cannot block the separate pending recovery (`contracts/vaults/ScheduledOneShot4626.sol:348-382`; `test/ScheduledOneShot4626Family.t.sol:429-505`) | H (external finality) |
| SOS4626-5 | Revert, malformed return, bounded-gas failure, partial claim, taxed movement, reentrancy, or status mutation rolls back native progress and leaves the pending right live (`contracts/vaults/ScheduledOneShot4626.sol:417-511`; `test/ScheduledOneShot4626Family.t.sol:350-404,447-522`) | H (atomicity) |
| SOS4626-6 | The family contains no reward, cancellation, re-kick, streaming, intermediate settlement, owner/admin/upgrade, or production-wiring surface. The family suite passes 22/22; cold request/finalize costs 459,483/116,114 gas, child creation/runtime is 20,759/12,230 bytes, and factory runtime is 23,136 bytes. These local diagnostics never override correctness or replace funded candidate-specific lifecycle conformance; stable proxy codehash alone is insufficient, and inherited fail-closed/net-realizable quotes are not an unqualified ERC-4626 compliance claim (`test/ScheduledOneShot4626Family.t.sol`) | H (dormancy / activation) |
| SOS4626-7 | The unchanged `authenticatedInnerShares()` ABI derives `totalSupply()` exactly; the stored mirror and paired writes are removed while physical backing remains independent. Active ghosts use only measured venue-share deltas and pending shares/assets/basis/beneficiary remain separate. Two non-1:1 cycles, callbacks/log and shifted-slot trace order, donations, rollback, loss, zero/short settlement, cancellation absence, permissionless finalization, offset-tax exact delivery, runtime mutation, and direct factory provenance pass 11/11; the family passes 22/22 and a frozen 39-mutant post-edit campaign has zero survivors/errors. The slot/codehash/initcode/factory/CREATE2 changes are fresh-deployment-only, and arbitrary storage corruption or future off-invariant mint/burn writers are outside this bounded proof (`contracts/vaults/ScheduledOneShot4626.sol:58,76-80,167-177,253-270,301-345`; `test/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol`; `scripts/targeted-mut-scheduled-authenticated-shares-post.sh`; `mutation_campaign/ScheduledAuthenticatedSharesDerivationPost/REPORT.md`) | H (post-edit equivalence / fresh deployment) |

### Intermediate-settlement ERC-4626 family

| ID | Statement | Difficulty |
|---|---|---|
| IS4626-1 | Exact immutable factory/config/runtime provenance binds one controller, venue, converter, intermediate asset, terminal asset, and native request/claim/status profile; activation additionally requires canonical direct-immutable fixed-policy converter provenance because codehash cannot authenticate storage policy (`contracts/vaults/IntermediateSettlement4626Factory.sol:17-128`; `contracts/vaults/IntermediateSettlement4626.sol:149-235`) | H (provenance / policy) |
| IS4626-2 | Controller-only deposit/request preserves exact share and asset conservation, permits one live request, and permanently retires the native ID; permissionless claim requires wrapper-observed strict native progress and preserves unrelated active shares. The unchanged `nativeTerminal()` ABI derives exactly as `activeTicketId != 0 && activeRemainingClaim == 0` in every reachable state (`contracts/vaults/IntermediateSettlement4626.sol:206-208,302-483`; `test/IntermediateNativeTerminalDerivationEquivalence.t.sol`) | H (conservation / finality) |
| IS4626-3 | Native finality is distinct from intermediate exhaustion; conversion is blocked until objective native terminal and consumes the exact entire outstanding intermediate amount in one call, preventing caller-selected floor partitioning (`contracts/vaults/IntermediateSettlement4626.sol:423-535`) | H (finality / arithmetic) |
| IS4626-4 | Conversion proves converter binding/runtime, exact input consumption, exact measured output and matching return, zero residual allowance, and exact controller delivery; objectively terminal zero output settles as realized loss (`contracts/vaults/IntermediateSettlement4626.sol:485-559,586-607`) | H (external boundary / accounting) |
| IS4626-5 | Active NAV is reserve-aware and deposits remain live during a request; callbacks, mutations, malformed or bounded-call failures, token anomalies, and inconsistent native state roll back atomically (`contracts/vaults/IntermediateSettlement4626.sol:237-341,423-535,617-705`) | H (atomicity / reentrancy) |
| IS4626-6 | The family remains unwired and undeployed; the gate permits declarations/tests, factory-local construction, and child-private ledger open/record-intermediate/settle only. Mutable-rate AMM/auction converters require a separate owner-reviewed policy. The native-terminal derivation evidence is focused 9/9, family 21/21, Stage-5 composition 11/11, provenance 30/30, exact normalized ABI, green 279-shape/live dormancy, and frozen pre-edit 17/17 plus hardened post-edit 17/17 compile-valid mutants. Current selected-address cold deposit/request/claim/conversion gas is 221,788/529,413/212,910/220,185; child creation/runtime is 26,181/16,955 bytes and factory creation/runtime is 30,746/3,545 bytes. Gas is diagnostic and never overrides correctness (`scripts/check-carry-dormant-boundaries.py`; `test/IntermediateSettlement4626Family.t.sol`; `test/IntermediateNativeTerminalDerivationEquivalence.t.sol`; `mutation_campaign/IntermediateNativeTerminalDerivationPre/REPORT.md`; `mutation_campaign/IntermediateNativeTerminalDerivationPost/REPORT.md`) | H (dormancy / activation) |
| IS4626-7 | The unchanged `authenticatedInnerShares()` ABI derives `totalSupply()` exactly. The stored mirror, paired deposit/request writes, and redundant equality guards are removed while physical venue-share backing and native/intermediate pending, custody, conversion, delivery, and replay facts remain independent. Slots 6–13 shift to 5–12. The focused suite passes 26/26 with two 256-run fuzz properties, the family passes 21/21 with two 256-run fuzz properties, native-terminal passes 9/9, Stage-5 composition passes 11/11 with four 10,000-run fuzz properties, provenance passes 30/30, and 279-shape/live dormancy passes. The frozen post campaign kills 92/92 compile-valid mutants with zero survivors/errors; two zero-clear equivalents are excluded rather than counted as kills. Fresh independent refutation found no remaining finding. The layout/codehash/initcode/factory/CREATE2 change is fresh-deployment-only, and arbitrary storage corruption or future off-invariant mint/burn writers remain outside this bounded proof. Gas is diagnostic only, and no activation, wiring, deployment, or economic decision follows (`contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`; `test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol`; `scripts/targeted-mut-intermediate-authenticated-shares-post.sh`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/FRESH_REVIEW.md`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md`) | H (post-edit equivalence / fresh deployment) |
| PS4626-1 | Exact immutable factory/config/runtime provenance binds controller, venue, terminal asset, capability `0x11`, and request/status profile; activation separately requires a direct immutable venue whose counter and payment policy cannot be changed (`contracts/vaults/PushStreaming4626Factory.sol:18-157`; `contracts/interfaces/IPushStreamingVenue.sol:4-14`) | H (provenance / policy) |
| PS4626-2 | Controller-only request retires exact authenticated shares and permanently consumes the request ID; permissionless checkpoint recognizes only monotone native cumulative-paid deltas and settles only at terminal/zero remaining (`contracts/vaults/PushStreaming4626.sol:312-464`) | H (conservation / finality) |
| PS4626-3 | Immediate/repeated pushes are supported and zero-pay state progress is valid; donations, unrelated transfers, and excess custody remain inert, while authenticated active shares alone define live NAV (`contracts/vaults/PushStreaming4626.sol:190-298,342-464`) | H (receipt authentication / NAV) |
| PS4626-4 | The family remains unwired and undeployed; the gate permits declarations/tests, factory-local construction, and child-private ledger open/record-terminal/settle only. Evidence is 21/21 plus 256 fuzz, ledger 17/17 plus 10,000 fuzz, gas 507,247/130,982, runtime 13,531/3,496, and argument-inclusive initcode 22,377/26,797 bytes (`scripts/check-carry-dormant-boundaries.py`; `test/PushStreaming4626Family.t.sol`) | H (dormancy / activation) |
| PS4626-5 | The unchanged `authenticatedInnerShares()` ABI derives `totalSupply()` exactly. The stored mirror, paired writes, and redundant equality guards are removed while physical backing remains independent; the legacy error remains in the concrete ABI. The active ghost changes only by measured non-1:1 venue-share deltas, while pending shares/basis/beneficiary/work-root/native-ID/remaining/cumulative-paid/receipts stay separate. Callback snapshots pin getter-equals-supply; the request callback sees physical retirement before the later committed-rights burn, while completed calls pin both to the ghost. Counter/physical and donation boundaries, event and supply/log order, rollback, active-share loss with pending recovery, exact indices/clearing/delivery, replay, cancellation absence, runtime mutation, direct CREATE2 provenance, and both STOP-prefixed init-code stores pass 16/16. The family passes 21/21 plus 256 fuzz, Stage-5 composition passes 11/11 at 10,000 fuzz runs, provenance passes 30/30, dormancy passes, and the frozen 70-mutant post-edit campaign has zero survivors/errors. The shifted layout/codehash/initcode/factory/CREATE2 result is fresh-deployment-only (`contracts/vaults/PushStreaming4626.sol:63,81-88,190-200,260-298,312-464`; `test/PushAuthenticatedSharesDerivationEquivalence.t.sol`; `scripts/targeted-mut-push-authenticated-shares-post.sh`; `mutation_campaign/PushAuthenticatedSharesDerivationPost/REPORT.md`) | H (post-edit equivalence / fresh deployment) |

### Cancellable pull-streaming ERC-4626 family

| ID | Statement | Difficulty |
|---|---|---|
| CS4626-1 | Exact immutable factory/config/runtime provenance binds one controller, venue, terminal asset, capability `0x05`, and the exact request/claim/cancel/status profile; activation additionally requires direct immutable venue policy because proxy codehash cannot authenticate mutable implementation semantics (`contracts/vaults/CancellableStreaming4626Factory.sol:18-162`; `contracts/interfaces/ICancellableStreaming4626.sol:6-84`) | H (provenance / policy) |
| CS4626-2 | Controller-only request retires exact authenticated active shares, moves no terminal asset, requires exact ACTIVE status with matching remaining units, and permanently consumes the native request ID and ledger key (`contracts/vaults/CancellableStreaming4626.sol:299-361`) | H (conservation / replay) |
| CS4626-3 | Permissionless progress requires exact stored ACTIVE pre-state, strict remaining-unit decrease, preservation of unrelated active shares, and exact in-call receipt; only objective SETTLED/zero native state settles (`contracts/vaults/CancellableStreaming4626.sol:364-416`) | H (external finality) |
| CS4626-4 | Controller-only cancellation requires exact ACTIVE-to-CANCELLED/zero state, no terminal movement, and exact return of all pending venue shares. Prior terminal receipts stay classified against fulfilled basis and returned shares restore remaining basis and ownership (`contracts/vaults/CancellableStreaming4626.sol:418-459`; `test/CancellableStreaming4626Family.t.sol:430-505`) | H (cancellation / accounting) |
| CS4626-5 | The admitted cancellation policy is exact par-valued active-share return. Haircut, penalty, terminal-asset, partial-return, or mixed-return cancellation requires a separate immutable profile; no timeout authorizes or terminalizes cancellation (`test/CancellableStreaming4626Family.t.sol:555-606`) | H (policy / finality) |
| CS4626-6 | The family is unwired and undeployed; the gate permits declarations/tests, factory-local construction, and child-private ledger open/record-terminal/settle/cancel only. No intermediate, push, reward, re-kick, cooldown, owner/admin, or upgrade surface exists. Evidence is 24/24 plus 256 fuzz, ledger 17/17 plus 10,000 fuzz, gas 507,041/140,439/122,323, runtime 14,160/3,496, creation 22,728/27,244, and argument-inclusive initcode 22,952/27,372 bytes (`scripts/check-carry-dormant-boundaries.py`; `test/CancellableStreaming4626Family.t.sol:338-850`) | H (dormancy / activation) |
| CS4626-7 | `authenticatedInnerShares()` derives the nontransferable ERC-20 active-rights supply after local proof that the former mirror was equivalent across deposit, request, partial/terminal progress, and exact cancellation return. An independent measured-delta ghost keeps pending shares/basis/beneficiary/native-ID/external-key/remaining/receipts separate, while each cancellation return is checked against independent venue-share and outer-share deltas; callbacks and traces pin physical retirement/return, supply writes, durable ledger state, cancellation clears, and final request/cancel announcements. Focused evidence is 16/16 and the frozen compile-valid post campaign kills 80/80 with zero survivors/errors. The concrete ABI is unchanged and the shifted layout is fresh-deployment-only (`contracts/vaults/CancellableStreaming4626.sol:180-182,286,357,457-460`; `test/CancellableAuthenticatedSharesDerivationEquivalence.t.sol`; `mutation_campaign/CancellableAuthenticatedSharesDerivationPost/REPORT.md`) | H (derived active rights / fresh deployment) |

### Pull-only streaming ERC-4626 family

| ID | Statement | Difficulty |
|---|---|---|
| SC4626-1 | The ownerless permissionless factory directly deploys one controller-scoped child with immutable family, venue, terminal-asset, exact pull ABI/finality profile, venue codehash, and child-owned AsyncExitLedger facts; factory mapping, immutable factory, and current registered runtime codehash form provenance (`contracts/interfaces/IStreamingClaim4626.sol:6-82`; `contracts/vaults/StreamingClaim4626Factory.sol:7-99`; `test/StreamingClaim4626Family.t.sol:276-316`) | M |
| SC4626-2 | Controller-only START leaves terminal balances unchanged, retires exact authenticated venue shares, burns the same child shares, requires positive nonterminal remaining work, and permanently consumes the native request ID and domain-separated ledger key. Only one request may be live (`contracts/vaults/StreamingClaim4626.sol:243-355`; `test/StreamingClaim4626Family.t.sol:318-361,523-546`) | H (conservation / replay) |
| SC4626-3 | Permissionless PROGRESS first matches the exact stored native status, then requires a strict remaining-claim decrease, exact preservation of unrelated active shares, and an exact in-call net terminal receipt paid only to the controller. Donations, return values, and token movement without native progress cannot advance the ticket (`contracts/vaults/StreamingClaim4626.sol:357-412`; `test/StreamingClaim4626Family.t.sol:363-442,506-521`) | H (external boundary / finality) |
| SC4626-4 | Partial receipts remain unclassified in the ledger; gain/loss settlement occurs only on objective `terminal && remainingClaim == 0`. A zero receipt counts only when native remaining work strictly falls, and is classified as loss only at terminal state (`contracts/vaults/StreamingClaim4626.sol:357-412`; `test/StreamingClaim4626Family.t.sol:363-409`) | H (accounting / finality) |
| SC4626-5 | Fixed-gas status/action calls and exact return shapes make reverting, malformed, gas-griefed, taxed, reentrant, or inconsistent post-state transitions atomic; no local timeout erases the request (`contracts/vaults/StreamingClaim4626.sol:448-529`; `test/StreamingClaim4626Family.t.sol:425-504,548-608`) | H (atomicity) |
| SC4626-6 | The profile has no push, cancellation, cooldown, re-kick, intermediate conversion, reward, owner/admin/upgrade, or production wiring. Activation requires funded repeated-partial candidate conformance, immutable implementation identity beyond stable proxy codehash, and an in-flight controller integration that journals exact net venue ingress/egress once. Its inherited net-realizable and limit-aware quotes are not an unqualified ERC-4626 compliance claim. The family passes 15/15; cold request/partial-progress gas is 466,880/150,183, and child/factory runtime is 12,668/23,584 bytes (992 bytes below EIP-170) (`contracts/vaults/StreamingClaim4626.sol:142-284,416-558`; `test/StreamingClaim4626Family.t.sol:276-657`) | H (dormancy / activation) |
| SC4626-7 | The unchanged `authenticatedInnerShares()` ABI now derives `totalSupply()` exactly; the stored mirror and paired deposit/request writes are removed while physical backing remains independent. The active ghost changes only by measured non-1:1 venue-share deltas; pending shares/assets/basis/beneficiary/request/provenance-key/receipts remain separate. Callbacks and exact event/shifted-slot instruction order, donations, atomic rollback, request reuse, post-transfer backing loss, physical active-share loss with pending recovery, zero/short settlement, permissionless progress, cancellation absence, exact terminal clearing, exact child/receiver delivery, runtime mutation, and direct CREATE2 provenance pass 16/16. The family passes 15/15, Stage-5 composition passes 11/11 at 10,000 fuzz runs, provenance passes 30/30, dormancy passes, and the frozen 55-mutant post-edit campaign has zero survivors/errors. Five kills pin exact early-error/selector behavior while retained downstream checks still fail closed. The shifted layout, codehash, factory/initcode, and CREATE2 changes are fresh-deployment-only; arbitrary storage corruption and future off-invariant mint/burn writers remain outside this bounded proof (`contracts/vaults/StreamingClaim4626.sol:58,76-82,177-187,250-284,299-413`; `test/StreamingAuthenticatedSharesDerivationEquivalence.t.sol`; `scripts/targeted-mut-streaming-authenticated-shares-post.sh`; `mutation_campaign/StreamingAuthenticatedSharesDerivationPost/REPORT.md`) | H (post-edit equivalence / fresh deployment) |

---

### Scheduled-work demand/execution binding (dormant, PORT-ONLY)

`KeeperScheduledWorkBinding` is an internal controller-context library, not a deployed controller or a funded economic root. It is presently orchestrated only by a test harness. Source: `contracts/lib/KeeperScheduledWorkBinding.sol:108-145`; `test/helpers/KeeperScheduledWorkExecutionHarness.sol:16-81`. Scope and retained measurements: `docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md`.

| State | Meaning / source |
|---|---|
| `State.pins`, `bindingHash`, `configured` | One-time factory/child/work-ledger/venue/asset binding, rechecked on entry and completion (`KeeperScheduledWorkBinding.sol:31-37,83-91,108-115,350-374`). |
| `demands[id]` | Permanent root/facts, shares, arbitrary producer-supplied basis, phase, ticket/epoch/key and start/terminal evidence (`KeeperScheduledWorkBinding.sol:58-70,122-145`). |
| `entered`, `flight` | Storage-owned prestate and operation guard across the native call, cleared on completion (`KeeperScheduledWorkBinding.sol:72-91,147-164,333-348`). |
| `hasActiveDemand`, `activeDemandId` | At most one admitted demand may be STARTED on the pinned child (`KeeperScheduledWorkBinding.sol:150-152,189-190,328-331`). |

| Internal operation | Preconditions, actual calls and postconditions |
|---|---|
| `configure`, `admit` | Configure once with real factory provenance, child controller/ledger ownership and fixed venue/asset. Exact admission retries return the existing root. Altered facts conflict permanently. Root identity contains domain, chain, controller and opaque demandId only (`KeeperScheduledWorkBinding.sol:108-145,354-374`). |
| `beginStart` → `completeStart` | COMMITTED, no active demand, idle child. Capture epoch, ticket count, controller balance and supply. The trusted atomic orchestrator calls the real child's request between helpers. Completion independently reads child/AsyncExitLedger, checks returned identifiers, exact share retirement and pending ticket facts, then records START evidence (`KeeperScheduledWorkBinding.sol:147-196`). |
| `beginFinalize` → `completeFinalize` | Active STARTED demand with matching pending ticket and epoch. Capture actual receipts/count. The orchestrator calls real finalization only when requested. Completion verifies actual SETTLED state, receipt delta, unchanged count and idle child, then records execution (`KeeperScheduledWorkBinding.sol:198-246`). |
| `reconcile` / already-settled branch | Direct permissionless finalization becomes observation, with zero executingCaller. Terminal retries preserve existing evidence. No observer execution/payment attribution (`KeeperScheduledWorkBinding.sol:198-208,248-278,286-309`). |

The library performs read-only factory, child, AsyncExitLedger and WorkRootLedger calls. WorkRootLedger use is `actionKey(root, stage, 0)` only. It neither requests/finalizes exits itself nor creates/funds roots, pays fees or clears locks (`KeeperScheduledWorkBinding.sol:286-309,354-374`). The test controller owns typed native mutations. Atomic begin→native→complete wiring remains a trusted integration assumption, not production wiring validation.

| Obligation | Statement | Class / status |
|---|---|---|
| KSWB-1 | Root/facts never change on retry, conflict or later lifecycle progress. Binding changes fail closed. | Structural / OPEN |
| KSWB-2 | Storage prestate, entered guard and native child/ledger changes roll back together on any outer-call rejection. | Cross-organ / OPEN |
| KSWB-3 | START evidence binds exact root, ticket, epoch, shares and reserved basis. Terminal evidence binds actual receipts/yield/loss, including zero receipt. | Cross-organ / OPEN |
| KSWB-4 | Direct-finalize races yield observation only. Terminal replay never reopens work. Replacement/cross-family migration remain unsupported. | Structural / OPEN |
| KSWB-5 | Production demand authority, one-time principal-basis consumption, controller forwarding and reward economics require separate implementation and verification. | Integration / OPEN |

Measured evidence only: focused native70 passed with54 compiler sources/nine artifacts (receipt d36bfbda). Eight property bodies each passed10,000 cases, separately authenticated by receipt19aff3b5 with53 compiler sources/eight artifacts/1250 physical inputs. The original e60b wrapper remains INCONCLUSIVE for55/53 mismatch. Bounded Quint StageA passed typecheck,18 directed tests×100 and10,000 max30-step simulations (receipt553d3eeb). These are not formal completion, Solidity/model equivalence, coverage, mutation or gas acceptance. See the memo validation table for full identities and preserved failures.

Canonical selected-demand registry entry and all six CI-mirror files are now applied locally: eight states and fourteen transitions, all ASSUMED. Official render produced87 machines and post-export comparison exited0. Active-branch source conformance failed1 with78 errors and55 warnings across14 preexisting machines, with no new binding diagnostic. Branch/global-pin version reconciliation remains open. App references were unchecked. Seven state-machine tests and restored-checker negative controls passed. Cross-repository publication is tracked in O11. Source-version reconciliation and failed conformance remain OPEN. No CURRENT promotion, full formal completion or merge readiness is claimed. Production demand/basis authority and reward-curve choices remain open.

## Appendix A — design rationale notes

### A.1 Why `constant` not `immutable` for hard caps

Per `CAPITAL_LOSS_SURFACE.md` — an `immutable` is settable at
constructor time, so an untrusted deployer could ship a contract with
`MAX_LTV_HARD_CAP = 1e18` (100%). A `constant` is baked into bytecode;
the bytecode hash on-chain is the only thing reviewers need to verify.
This means: never check storage to verify a hard cap; check bytecode.

### A.2 Why owner ≠ governance is enforced at every transfer

The invariant `inv_owner_governance_distinct` is the only thing
preventing a takeover scenario where an attacker compromises one
multisig and uses it to set the other to its own address. Re-asserting
the distinct-address property at every owner or governance write
(`AccessControl.sol:121, 129, 149`) closes that path.

### A.3 Why `whenPriceSafe` rather than per-call manual checks

A modifier-driven gate is auditable in one place. The CDP could
manually check `oracle.isPriceSafe` at each entry point, but that
creates N audit surfaces; each must independently get the dependency
check right. The modifier collapses the audit surface to one site.

### A.4 Why TwalOracle uses a fixed-size array, not a dynamic list

CosmWasm spec uses `List[LiquiditySample]` because Wasm storage cost
permits it. Solidity storage is 20k gas per slot; a 1440-slot per-asset
buffer would be a 30M+ gas cost during liquidation paths. The 48-slot
ring is sized for the actual L1 use case (1h–24h TWAL windows for
borrow cap calibration). 30-day windows are out of scope on L1 per
port decision §2.2.1.

### A.5 Why `addAssetAutonomous` requires owner/gov rather than being permissionless

The `AUTONOMOUS_COLLATERAL.md` §7 target is permissionless onboarding
via UV3 auto-selection. The current port gates it `onlyOwnerOrGovernance`
because the UV3 pool selection logic (`MIN_BOOTSTRAP_LIQUIDITY` filter,
volatility-derived `temp_ltv`) is not yet in `Collateral.sol`. The
permissionless surface lands in a later phase. Until then, the caller
provides `temp_ltv` and oracle hint, subject to the hard cap.

---

## Appendix B — file path index

| File | Purpose |
|---|---|
| `contracts/Oracle.sol` | UV3-TWAP + operator-fallback oracle |
| `contracts/oracle/Adapter4626Base.sol` | PORT-ONLY (AAW). Abstract 4626-unwrap price adapter (`IOracleSource`); growth-clamp + realizability probe |
| `contracts/oracle/Erc4626UnwrapAdapter.sol` | PORT-ONLY (AAW). Concrete ERC-4626 unwrap adapter (sUSDS/syrupUSDC/scrvUSD) |
| `contracts/oracle/ExpirySeriesAdapter.sol` | PORT-ONLY (ESA). Pendle PT expiry-series adapter; linear-discount band, R10(iii) `isMember` |
| `contracts/oracle/OracleTemplateFactory.sol` | PORT-ONLY (AAW/ESA). Template-frozen adapter factory; `isAdapter` gate + `freezeRegistration` latch; curated `seriesBandConfig` + `deployExpirySeries` |
| `contracts/interfaces/IOracleTemplateFactory.sol` | PORT-ONLY (AAW). `isAdapter` surface the Oracle gates on |
| `contracts/interfaces/IOracleView.sol` | PORT-ONLY (AAW). Read-only `getPrice`/`isPriceSafe` slice adapters consult |
| `contracts/interfaces/IERC4626Rate.sol` | PORT-ONLY (AAW). Hand-declared 4626 read surface (L0 boundary) |
| `contracts/interfaces/pendle/IPPYLpOracle.sol` | PORT-ONLY (ESA). `getPtToAssetRate`/`getOracleState` — trusted deploy-verified infra |
| `contracts/interfaces/pendle/IPMarketMinimal.sol` | PORT-ONLY (ESA). `readTokens()` — SY/PT/YT resolution |
| `contracts/interfaces/pendle/IPPrincipalTokenMinimal.sol` | PORT-ONLY (ESA). `expiry`, `isExpired`, `SY`, `factory` |
| `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md` | ESA-R1..R7 design rulings (band shape, trust tiers, deploy self-check) |
| `contracts/TwalOracle.sol` | Time-weighted average liquidity ring |
| `contracts/Collateral.sol` | Asset registry; onboarding-window gate |
| `contracts/lib/AccessControl.sol` | Two-role + 14d+2d timelock |
| `contracts/lib/Math.sol` | 7 Lean-proved arithmetic helpers |
| `contracts/lib/Constants.sol` | Code-immutable hard caps |
| `contracts/lib/CarryWithdrawalWindow.sol` | Reusable Carry 14d cooldown + exact 2d execution-window state machine; independently wired to paired-bond and bridge custody |
| `contracts/vaults/CuratorBondEscrow.sol` | Per-vault native paired bond, live `bridgeAvailable`, and unactivated separate `historicalCustody`; explicit refill/claim route, exact FIFO claim funding and excess refund, independent live-share withdrawals, φ and fourteen-day carry floors, and bond loss debit |
| `contracts/interfaces/ICuratorBondEscrow.sol` | Shared Registry/Transmuter ABI for paired-bond and bridge custody, explicit contribution route and gross/funded/refunded returns, reserve views, and coverage enforcement |
| `contracts/lib/Tokenfactory.sol` | MembraneToken + safe mint/burn/send/pull |
| `contracts/lib/CdpInternal.sol` | CDP helpers, including `satSub` |
| `contracts/interfaces/IPhaseD.sol` | Cross-organ interface bundle |
| `contracts/interfaces/IUniswapV3.sol` | V3 pool interface used by Oracle |
| `contracts/invariants/OracleInvariants.sol` | 5 Oracle invariants |
| `contracts/invariants/CollateralInvariants.sol` | 7 Collateral invariants |
| `specs/AUTONOMOUS_COLLATERAL.md` | Onboarding-window doctrine |
| `specs/CAPITAL_LOSS_SURFACE.md` | Capital-loss mitigation matrix |
| `specs/BAD_DEBT_WATERFALL.md` | Cascade doctrine |
| `specs/LEAN_STATUS.md` | Lean proof status (7/7 clean) |
| `specs/lean/MembraneSpec/Arithmetic/*` | The 7 theorem files |
| `specs/quint/lib/access_control.qnt` | Quint hard-cap declarations |
| `specs/quint/shared/oracle.qnt` | Quint oracle spec |
| `specs/quint/shared/twal_oracle.qnt` | Quint TWAL oracle spec |
| `specs/quint/organs/collateral.qnt` | Quint collateral spec |
