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

`Collateral.sol:47-76`:

```solidity
struct AssetParams {
    bytes32 denom;
    uint256 temp_ltv;                // bootstrap LTV; ≤ this asset's max_ltv_cap
    uint256 max_threshold_to_delay;  // CDP liquidation delay threshold
    address oracle_source;           // per-asset oracle (may differ per cAsset)
    bool    enabled;                 // DISPLAY-ONLY (ruled 2026-09-06) — see below
    uint64  onboarding_window_end;   // 0 = genesis; block.timestamp+90d = autonomous
    uint256 max_ltv_cap;             // PORT-ONLY (owner-ruled 2026-09-17/19) — see below
}
```

**`max_ltv_cap` — PORT-ONLY (owner-ruled 2026-09-17, cap model 2026-09-19;
CAPITAL_LOSS_SURFACE SCI-A1).** Trailing field, its OWN storage slot (replaced
a `bool is_stablecoin` that packed into the `oracle_source` slot). Set only at
asset CREATION (§3.3) and immutable afterwards (§3.4) — it is the listing's
ONE risk parameter; owner ruling, verbatim: *"make max_ltv_cap the parameter
and drop the label & just make a UI note in our curator notes on the Board
that setting this cap enables or disables delays."* `0` at registration means
the DEFAULT cap, `MAX_LTV_HARD_CAP` (90%). Everything else DERIVES from the
cap, not from a separately-set label:
- **Delay class**: `noDelay(cap) := cap > MAX_LTV_HARD_CAP`. A no-delay
  listing carries **no liquidation-delay window** — `max_threshold_to_delay`
  is forced to `0` at register and update (`_noDelay`/`_requireNoWindowIfNoDelay`,
  `Collateral.sol:344-351`), so a no-delay-only position is liquidatable at
  its max LTV with no timer (§8.3/LiquidationEngine §Step 2,
  `01-credit-core.md` §6).
- **Position class**: the CDP refuses to mix delayed and no-delay collateral
  in one position (`requireSameCollateralClass` view, §3.5b), so the zero
  window is always exact — never a value-weighted blend.
- **LTV ceiling**: `currentMaxLTV` (§3.5) clamps the Disco-voted LTV to THIS
  asset's own cap, not a single global ceiling.

Rationale (owner, verbatim, 2026-09-17): *"We should remove delays from
stablecoin positions … remove the ability to add stablecoins to positions
that have volatile assets so we can accurately skip the delay."* At a 96%
cap the 4%/8h window puts the immediate-liquidation threshold at
0.96 × 1.04 = 99.84% LTV (0.16% keeper buffer) — a depeg gives no time to
wait; at the 90% default cap the same window still gives 93.6%. The absolute
ceiling a cap may register at is `NO_DELAY_LTV_HARD_CAP` = 96e16
(`Constants.sol:32`, §4.2) — bounded at register, `LtvCapOutOfRange`.
PORT-ONLY (rule N4): the Rust `cAsset`
(`membrane-core/packages/membrane/src/types.rs:432`) has no LTV cap or
stable label; parity audits must not flag this field as drift.

**Evolving a listing:** the cap is immutable per denom, so a listing whose
risk profile changes is not updated in place — a NEW segment (same
underlying token, new denom, new cap) is listed, and the old segment's
supply cap is zeroed. Open positions keep the class/cap they were created
under. **Unresolved coordination:** this segment model (potentially several
denoms per token, one per cap) conflicts with the in-flight branch
`fix/asset-token-denom-injectivity`, which moves toward one denom per token;
the intended invariant — "one denom per (token, cap)" — is not enforced in
code today.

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

`Collateral.sol:208-212`. Owner-only. Stamps
`onboarding_window_end = 0`, i.e. the asset behaves as fully onboarded
from day one. Reverts `InvalidParams` if the caller passes a non-zero
window. **The only two paths that can set `max_ltv_cap` above the default**
are this one and the constructor's genesis-list loop (`Collateral.sol:191-199`,
same `_registerAsset` call) — both owner-gated (owner-ruled 2026-09-17/19).
Every no-delay listing traces to an explicit owner decision at creation time;
there is no default-above-90% path.

#### Path 2 — `maybeOnboard` (Phase O Stream 1 — REPLACES `addAssetAutonomous`)

`Collateral.sol:236`. **`onlyLtvDisco`** (intra-protocol callback).
Idempotent: returns silently if `asset` is already registered (lets
`Transmuter.enterVault` call `bootstrapAssetIfNeeded` cheaply on every
deposit). Permissionless via the LtvDisco bootstrap path — anyone who
makes a Disco deposit for an unknown asset triggers onboarding
atomically with the deposit.

Stamps `onboarding_window_end = block.timestamp + 90 days` and
`temp_ltv = startingLtv`. Validates:

- `startingLtv ≤ MAX_STARTING_LTV` (`4e17`, 40%)
- `startingLtv ≤ MAX_LTV_HARD_CAP` (defense-in-depth; the asset registers at
  the default cap on this path, so this bound equals the asset's own cap —
  see below)
- `windowEnd == block.timestamp + 90 days` (caller-supplied for
  determinism, re-verified)

`addAssetAutonomous` (the previous Phase B owner-gated path) is
**deleted**. Tests that used it now `vm.prank(address(disco))` and
call `maybeOnboard` directly.

**`maybeOnboard` ALWAYS registers the default cap** (owner-ruled 2026-09-17,
cap model 2026-09-19; CAPITAL_LOSS_SURFACE SCI-A1): the built `AssetParams`
explicitly sets `stamped.max_ltv_cap = 0` (`Collateral.sol:281-288`) before
`_registerAsset`, i.e. `MAX_LTV_HARD_CAP` (90%), the delayed class. This path
has no owner/governance step — it is triggered by a permissionless Disco
deposit — so an autonomously onboarded asset is delayed-class *forever* (the
cap is immutable, §3.4). The assignment is explicit, not a relied-upon
zero-default, so a future field reorder cannot silently flip it. The owner's
intended labeller for a HIGHER autonomous cap is an LTVDisco vote at
bootstrap (2026-09-19, verbatim: *"it has to be an LTVDisco vote on bootstrap
… if they mess up the liquidation labeling it's on them"*) — this is a
FOLLOW-UP, **not built**.

### 3.4 The post-registration immutability constraint

`updateAsset` (`Collateral.sol:299-320`) is the *only* mutator for
already-registered assets. It rejects writes to:

- `onboarding_window_end` (revert `WindowEndImmutable`)
- `temp_ltv` (revert `TempLtvImmutable`)
- `max_ltv_cap`, when the caller passes a nonzero value that differs from the
  stored one (revert `LtvCapImmutable`, `Collateral.sol:312-313` — PORT-ONLY,
  owner-ruled 2026-09-17/19; CAPITAL_LOSS_SURFACE SCI-A1). Passing `0` means
  "leave the cap unchanged" — `updateAsset` has no other way to express "no
  change" for a field whose valid range starts above 0.

The remaining two fields (`max_threshold_to_delay`, `oracle_source`) are
owner-mutable in place, and `enabled` is a third field that is technically
writable but DISPLAY-ONLY (§3.2): mutating it changes no protocol behaviour,
only the FrontendLens readout, and it freezes at `true` post-renounce. A
write to `max_threshold_to_delay` is itself constrained once the asset's cap
places it in the no-delay class: `_requireNoWindowIfNoDelay`
(`Collateral.sol:344-351`) is re-run on every `updateAsset` call and reverts
`NoDelayAssetHasWindow(denom, attempted)` if the caller tries to hand a
no-delay listing a non-zero window — so stored state can never contradict the
derived class between writes, not just at registration.

Proof obligation (**COL-1**): for any post-registration trace,
`assets[denom].temp_ltv` and `assets[denom].onboarding_window_end` are
constant after the first write. This is the Solidity port of
`quint/organs/collateral.qnt:inv_onboarding_end_immutable` plus an
analogous `temp_ltv` clause. Both are checked **structurally** at the
mutator entry point — no runtime invariant is needed.

Proof obligation (**COL-11**, PORT-ONLY, owner-ruled 2026-09-17/19):
`assets[denom].max_ltv_cap` is constant after the first write (structural,
`updateAsset` precondition, `0` meaning "unchanged") AND
`_noDelay(assets[denom].max_ltv_cap) ⇒ assets[denom].max_threshold_to_delay
== 0` holds after every write, register or update (structural,
`_requireNoWindowIfNoDelay` called from both `_registerAsset`
(`Collateral.sol:333`) and `updateAsset` (`Collateral.sol:315`)). No Rust
analogue — see §3.2.

### 3.5 `targetMaxLTV(asset)` / `currentMaxLTV(asset)` — the dynamic LTV views

`Collateral.sol:521-539` / `:554-561`. The protocol's max-LTV is **computed**,
not stored — and since the 2026-09-22 ruling it is computed in TWO layers:
`targetMaxLTV` is where the asset's LTV wants to be, `currentMaxLTV` is where
it is allowed to be right now. **Every solvency, borrowing and liquidation
path reads `currentMaxLTV`.** `targetMaxLTV` is a goal, never a gate.

```
targetMaxLTV(asset) =
    require assetExists[asset]                       ── else AssetNotRegistered
    let p := assets[asset]
    if now < p.onboarding_window_end                  then p.temp_ltv
    else if discoOracle == address(0)                 then p.temp_ltv
    else
        let ltv := discoOracle.queryAverageLTV(asset)
        if ltv == 0                                   then p.temp_ltv
        if ltv > p.max_ltv_cap                        then p.max_ltv_cap
        else                                              ltv

currentMaxLTV(asset) =
    let g := ltvGlide[asset]
    if !g.seeded                                      then targetMaxLTV(asset)
    else clamp(
        g.applied + g.committed * min(1, (now - g.windowStart) / P),
        0, assets[asset].max_ltv_cap)
```

#### 3.5bis The LTV change cap (OWNER RULING 2026-09-22) — PORT-ONLY

`P = LTV_GLIDE_PERIOD_S = 14 days`; `STEP = MAX_LTV_MOVE_PER_PERIOD = 5e16`
(5 percentage points, ABSOLUTE), both code constants in `Constants.sol` with
no owner, governance or timelock write path. Per-asset state
`LtvGlide {uint128 applied, int128 committed, uint64 windowStart, bool seeded}`
(`Collateral.sol:170-203`).

Owner, verbatim, on what may happen inside an open window: *"the LTV can move
within the update window but it can't move lower if it's moving down and it
can't move higher if it's moving up; it can pull back but it can't push harder
in either direction."*

`pokeLtv(asset)` (`Collateral.sol:606-680`) — PERMISSIONLESS, idempotent, and
it writes ONLY on a real state change (it sits on the liquidation hot path):

```
pokeLtv(asset):
    target := targetMaxLTV(asset)              ── reverts if unregistered
    g      := ltvGlide[asset]
    if !g.seeded:                              applied := target; committed := 0
                                               windowStart := now; seeded := true
    elif now >= g.windowStart + P:             ── SETTLE, then arm the next
        applied := g.applied + g.committed     ── the ONLY write to `applied`
        committed := clamp(target - applied, ±STEP)
        windowStart := now
    elif g.committed == 0:                     ── open window, nothing in flight
        return                                 ── NOTHING HAPPENS (see below)
    else:                                      ── REVISE TOWARD ZERO ONLY
        desired := clamp(target - g.applied, ±STEP)
        committed := g.committed > 0 ? max(0, min(g.committed, desired))
                                     : min(0, max(g.committed, desired))
        ── windowStart UNCHANGED: a pull-back must not buy a longer runway
```

**A move can ONLY be armed at a window boundary** (the `elif` above returning
without a write). An earlier draft opened a fresh window mid-flight whenever
`committed == 0`, which the refuter found to defeat the direction-flip rule:
PL-5 zeroes `committed` on a flip, so the very next poke armed the REVERSE move
one second later instead of waiting out the window. Removing that branch makes
windows strictly non-overlapping and at least `P` apart, which is precisely what
lets `applied` carry the 5 pp-per-period guarantee. Two accepted consequences: a
freshly registered asset's first move cannot arm until `P` after registration,
and a stable asset whose target moves waits out the remainder of its current
window (≤ `P`). Neither loses ground — the target is re-read at every poke, so
the wait costs latency, never accuracy.

Every write emits `LtvGlideUpdated(denom, applied, committed, windowStart)`, so
the event stream is the exact history of the asset's liquidation line.
`ltvGlideOf(asset)` and `pendingLtvMove(asset)` are PORT-ONLY lens/app reads.

**Seeding (load-bearing).** `_registerAsset` (`Collateral.sol:393-418`) seeds
`applied = temp_ltv` on EVERY path — genesis constructor,
`addAssetAtInstantiate`, autonomous `maybeOnboard`. Consequence, and the point
of the ruling: the **day-90 onboarding expiry**, the **1000-MBRN Disco
supply-floor cliff in both directions**, and an **auction slash** all RAMP
instead of stepping. An asset whose glide is NOT seeded silently degrades to
the old instant-jump behaviour, which is why an unseeded registration path is
a defect, not a fallback.

**What is bounded, exactly.** `applied` moves only at a window close, and
window closes are at least `P` apart, so the SETTLED line provably moves ≤ 5 pp
per 14 d in both directions. The LIVE line sits within one STEP of the `applied`
of its own window and can drop back to `applied` in a single block when an
in-flight, not-yet-settled RISE is revoked by a pull-back — so across a window
boundary the live line can fall by up to ~2 × STEP in a little over one period.
It can NEVER fall below its own window's `applied`. That asymmetry is the
ruling's "it can pull back", is rowed as `CAPITAL_LOSS_SURFACE` COL-G1(c), and
is tested as stated rather than against a bound the code does not meet
(`test/Collateral.ltvGlide.t.sol`,
`test_WorstCaseLiveDrop_IsTwoStepsAcrossAWindowBoundary`).

**Consumers must crank.** `currentMaxLTV` is a pure view and never advances its
own window; an un-poked asset holds its last glided value indefinitely (banking
elapsed windows would reintroduce the jump). `Cdp._refreshLtvFromCollateral`
cranks and then writes the result onto the position; it runs on `deposit`
(STEP 2.4, all denoms), `withdraw`, `liquidate` (STEP 2.3, before the solvency
gate) and `increaseDebt` (STEP 0.5) — i.e. on every path that GATES on the line.
`repay` and `closePosition` deliberately do NOT crank: nothing between their
pre- and post-op readings pokes the glide, so both readings see the same line
regardless, and `pokeLtv` is permissionless so cranking is not their job.
One crank fixes the line for the rest of the transaction.

The crank is wrapped in `try/catch` on the `Cdp` side. `targetMaxLTV`
cross-calls `LtvDisco.queryAverageLTV`, and a revert there would otherwise
propagate into `liquidate` — the revert-free liquidation tail. A FAILED CRANK IS
SAFE: the glide stays where it was and callers read the last good line.

**PORT-ONLY (N4), all three sources disagree** (`docs/LTV-CHANGE-PARITY-AUDIT.md`):
committed Rust has no delay and no step (the CDP reads a static owner-set
`max_LTV`, `cdp/src/query.rs:795-797`); Quint models a per-DEPOSIT 14-day
lower-slot intent, a different object (`ltv_disco.qnt:17-21`); the untracked
Rust `ltv_updater.rs` lets a staged decrease DEEPEN, which this forbids. The
Quint tree is NOT edited to match. Register:
`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`; `SPEC_MAP` row
`COL.port.ltv_glide`.

**Owner-ruled 2026-09-19, PORT-ONLY:** the clamp is now against THIS asset's
own `max_ltv_cap` (`Collateral.sol:449-451`), not a single global ceiling —
a 96%-cap no-delay segment may be voted up to 96%, a default listing stays
clamped at 90%. Even if Disco's averaged LTV goes wild, the protocol consumes
≤ the listing's own cap, ≤ `NO_DELAY_LTV_HARD_CAP` (96%) absolute
(`Constants.sol:32`). `LtvDisco.queryAverageLTV`/`createQueue` only bound at
that absolute ceiling (`02-tranche-disco-revenue.md`); this per-asset clamp
is the tighter, binding check.

> **Deploy-wiring note (2026-09-02).** The `discoOracle == address(0)` branch was
> LIVE in production deploys until 2026-09-02: `DeployFullSystem` passed
> `initialize(address(0), disco)`, so every asset was permanently pinned to
> `temp_ltv` (dynamic LTV dead, unfixable post-renounce). Fixed to
> `initialize(disco, disco)` and now asserted in `_assertConformance` — the
> branch is henceforth reachable only in partial deployments
> (`DeployLiquidationCore`, which deliberately has no LtvDisco). Paired with the
> `MIN_DISCO_LTV_SUPPLY` floor in LtvDisco (see `02-tranche-disco-revenue.md`
> LTV-M-03) because wiring the oracle without a supply floor would let a 1-wei
> MBRN deposit peg a fresh asset to its own cap (90% default, or up to 96% for
> a no-delay segment).

### 3.5b `ltvCap` / `noDelay` / `requireSameCollateralClass` — LTV-cap listing isolation views (PORT-ONLY, owner-ruled 2026-09-17, cap model 2026-09-19)

`Collateral.sol:468-493`. CAPITAL_LOSS_SURFACE SCI-A1/SCI-A2. No Rust
analogue; parity audits must not flag any of these views as drift.

```
ltvCap(asset) ≡
    require assetExists[asset]                       ── else AssetNotRegistered
    assets[asset].max_ltv_cap

noDelay(asset) ≡
    _noDelay(ltvCap(asset))                           ── cap > MAX_LTV_HARD_CAP (90%)
```

`requireSameCollateralClass(existing, added)` (`Collateral.sol:486-493`,
`external view`) reverts `MixedDelayClassCollateral(existing, added)` unless
`noDelay(existing) == noDelay(added)`. It is the sole enforcement point for
"a position holds delayed collateral OR no-delay collateral, never both" —
consumed by `Cdp.deposit` at the single site where a NEW denom enters a
position (`01-credit-core.md` §2.A.1, `Cdp.sol:1460-1471`). The revert lives
in `Collateral`, not `Cdp`, to keep the check off the already-over-EIP-170
CDP's bytecode (the same pattern as `requireWithdrawAllowed`, §3.7). Because
the cap is immutable (§3.4), comparing a new denom against **any one**
existing entry of the position is sufficient by induction — every prior
entry already passed the same check, so they all share one derived class.

Residual, **not a capital-loss path**: a permissionless third party can pin
an *empty* position's collateral class with a dust deposit before the
intended owner deposits (the position's class is whichever denom arrives
first, and `deposit` is permissionless per position). The position owner
recovers by withdrawing the dust and depositing the intended asset, or by
opening a fresh position — no funds are put at risk, only a minor UX
friction. See `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` "LTV-cap
listings" (was "Stable-collateral isolation") and
`specs/CAPITAL_LOSS_SURFACE.md` SCI-A2.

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
rejects `bytes32(0)` (`Collateral.sol:149`). It equally rejects
`MembraneConstants.GLOBAL_SENIOR_KEY` (`bytes32(type(uint256).max)`, 2026-09-27):
that key is the Transmuter's untranched global-senior tranche and must never
alias a listing (so `isValidCollateral(GLOBAL_SENIOR_KEY)` is false and
`isAssetInOnboarding(GLOBAL_SENIOR_KEY)` is false on every deployment).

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
`MAX_LTV_HARD_CAP` alias is bound to `MembraneConstants.NO_DELAY_LTV_HARD_CAP
= 96e16` (96%, `CollateralInvariants.sol:40`, owner-ruled 2026-09-19) — the
ABSOLUTE ceiling every asset must satisfy — rather than the 90% default cap,
so the ghost oracle can never be looser than the real per-asset bound; the
tighter per-asset clamp (≤ the listing's own `max_ltv_cap`) is enforced by
`Collateral.currentMaxLTV` itself (§3.5) and witnessed separately by
`inv_max_ltv_bounded` below, whose `Config.max_ltv_cap` carries the per-asset
value.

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
> `test/invariants/CollateralInvariants.t.sol`. Re-bound 2026-09-19 from the
> flat `MAX_LTV_HARD_CAP` (90%) to `NO_DELAY_LTV_HARD_CAP` (96%) when the
> per-asset cap model landed — the SAME rationale applies: a ghost bound
> pinned to the old 90% constant would now be tighter than a legitimately
> registered 96%-cap asset and falsely flag it.

| ID | Statement | Cost | Fail mode |
|---|---|---|---|
| `inv_max_ltv_bounded` | `∀ a ∈ basket. a.max_LTV ≤ config.max_ltv_cap` — per-asset config value, pre-existing predicate (unaffected by the 2026-09-19 field rename below; `Config.max_ltv_cap` here is the CALLER-supplied per-asset bound the harness passes in, distinct from but now same-named as `AssetParams.max_ltv_cap`) | expensive | revert |
| `inv_max_ltv_hard_cap` | `∀ a ∈ basket. a.max_LTV ≤ MAX_LTV_HARD_CAP` — this library's alias, now `NO_DELAY_LTV_HARD_CAP` (96%, absolute), NOT the 90% default | expensive | revert |
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | revert |
| `inv_no_unilateral_capital_loss_path_COL` | conjunction | composite | revert |
| `inv_instantiate_assets_bypass_onboarding` | history witness — only path-1 assets have `window_end == 0` | ghost | log |
| `inv_autonomous_windows_in_future_when_created` | history witness — every path-2 asset's `window_end` was `> creationTime` | ghost | log |
| `inv_onboarding_end_immutable` | structural — enforced at `updateAsset` precondition | cheap | revert |
| `inv_ltv_cap_immutable` | PORT-ONLY (owner-ruled 2026-09-17/19) — `max_ltv_cap` constant after first write (`0` on update means unchanged) | cheap | revert (`LtvCapImmutable`) |
| `inv_no_delay_iff_cap_above_default` | PORT-ONLY (owner-ruled 2026-09-17/19) — `noDelay(max_ltv_cap) ⇒ max_threshold_to_delay == 0`, checked at register AND update | cheap | revert (`NoDelayAssetHasWindow`) |
| `inv_autonomous_default_cap` | PORT-ONLY (owner-ruled 2026-09-17/19) — `maybeOnboard` always registers `max_ltv_cap == 0` (the 90% default) | structural | n/a (explicit assignment) |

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
| `MAX_LTV_HARD_CAP` | `9e17` (90%) — PORT-ONLY reinterpretation (owner-ruled 2026-09-19): now the DEFAULT per-asset `Collateral.AssetParams.max_ltv_cap` (a listing that registers with cap `0`) and the delayed/no-delay class boundary, not an absolute ceiling. See `NO_DELAY_LTV_HARD_CAP` below. | `access_control.qnt:51` |
| `NO_DELAY_LTV_HARD_CAP` | `96e16` (96%) — PORT-ONLY (owner-ruled 2026-09-19; `Constants.sol:32`). Absolute ceiling for a listing's immutable `max_ltv_cap`; a cap above `MAX_LTV_HARD_CAP` (90%) is a no-delay listing (§3.2/§3.4). No Quint analogue — the Quint tree still treats `MAX_LTV_HARD_CAP` as the sole ceiling; this is a documented port divergence (`SPEC_MAP.md` `AC.MAX_LTV_HARD_CAP=90%` row). | — (PORT-ONLY) |
| `MAX_USAGE_FEE` | `5e16` (5%) | `access_control.qnt:52` |
| `MAX_REVDIST_PERCENTAGE` | `5e17` (50%) | `access_control.qnt:53` |
| `MAX_MAX_MGT_FEE` | `1e18` (100%) — Solidity-port lift of `access_control.qnt:54` (Quint baseline 25%). Per-manager INCREASE-TIMELOCKED flow in `LtvDisco.requestManagerFeeChange` (decrease instant; increase requires `managerFeeChangePeriod + executionWindow`) is what protects depositors; the global ceiling is intentionally permissive. | `access_control.qnt:54` |
| `MAX_LIQ_FEE` | `1e17` (10%) | `access_control.qnt:55` |
| `MAX_INTEREST_RATE_BPS` | `1e18` (100%/yr) | `access_control.qnt:66` (Amendment 5 raised ceiling) |
| `MAX_COMPARATIVE_RATE` | `1e18` (100%/yr) | `access_control.qnt:67` |
| `MAX_AFFILIATE_FEE` | `5e16` (5%) | `access_control.qnt:69` |
| `MAX_PRICE_DEVIATION_PCT` | `1e17` (10%) | `access_control.qnt:74` |
| `MAX_DAILY_BORROW_PCT` | `1e17` (10%/day) | `access_control.qnt:79` (Amendment 5) |
| `GLOBAL_SENIOR_KEY` | `bytes32(type(uint256).max)` — **PORT-ONLY, owner ruling 2026-09-27.** Tranche key of the Transmuter's untranched GLOBAL SENIOR position; rejected by `Collateral._registerAsset`. | `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md` §2 |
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

---

### 4.7 `VenueAdmission` (`lib/VenueAdmission.sol`) — B2, 2026-10-04

Admission-time refusal of an external ERC-4626 venue whose `maxWithdraw` is
not an honest liquidity read. One function, `isMorphoVaultV2(venue) → bool`:
a raw `staticcall` of `liquidityAdapter()` (selector pinned via
`interfaces/IMorphoVaultV2Marker.sol`, L0 `test_IMorphoVaultV2Marker_AbiMatches`
+ negative control) under a 30k gas cap (`MARKER_PROBE_GAS`), true iff the call
succeeds AND returns exactly 32 bytes; returndata is never copied (no
return-bomb), an EOA or selector-less contract answers false. Consumers:
`DeploymentVault4626.initialize` and `CuratorVault.submitCap` (raise branch),
both reverting `UnsupportedVenue(venue)`. Rationale: Morpho Vault V2 hard-codes
`maxDeposit`/`maxMint`/`maxWithdraw`/`maxRedeem` to 0 (`VaultV2.sol:698-715`)
while `deposit`/`withdraw` work, and every recall/exit probe in the vault layer
is `maxWithdraw`-gated. Known limit: a wrapper that hides the marker is not
recognised — the class detector is the probe-soundness fuzz
(`test/regression/RecallProbeSoundness.t.sol`), not this marker.

## 5. Interface bundle (`interfaces/IPhaseD.sol`)

The cross-organ interface contract. Each Phase D contract implements
the interface(s) it serves and casts to the interface(s) it calls.
Defining them centrally prevents signature drift between contracts
written in parallel.

The bundle declares **22 interfaces** spanning the bad-debt cascade,
RevDist routing, auction interplay, and read views.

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

### 5.1 `ICarryCoverage.sol` — carry-spine coverage surface (PORT-ONLY N4)

`contracts/interfaces/ICarryCoverage.sol` (37 lines). Standalone file, NOT part
of the `IPhaseD.sol` bundle. Two interfaces implementing the CS-1 zero-rated
deployed-debt discount (docs/CARRY-SPINE-DESIGN.md §2, HP-A16). **PORT-ONLY:
no Rust analogue** — the Rust protocol has no zero-rated deployed-debt
discount. Both are consumed by `Cdp._positionCoverage` (`Cdp.sol:4091-4109`)
via gas-capped `try/catch` (`{gas: VENUE_VIEW_GAS_LIMIT}` = 150k); any failure
⇒ coverage 0 (the charge side).

| Interface | Lines | Abstracts | Caller | Implementer |
|---|---|---|---|---|
| `ICarryCoverage` | 11-22 | `coverageOf(user) → uint256`, `depositPrincipal(user) → uint256` | `Cdp._positionCoverage` | `DeploymentVaultBase`, and (CS-3) `CuratorVault` — note the two implementations DIVERGE on `coverageOf`, see §5.2.2 |
| `ICanonicalVenueSource` | 28-37 | `isFactoryVault(vault) → bool`, `canonicalVenue(vault) → bool` | `Cdp._positionCoverage`, `Cdp.deploymentVaultFactory` (typed field) | `DeploymentVaultFactory` |

- `ICarryCoverage.coverageOf(user)` — CDT-value (WAD, peg-book 1:1 for
  paired-asset instances) of the user's DEPLOYED PRINCIPAL in the vault. **Two
  implementations, deliberately different:**
  - `DeploymentVaultBase` — `min(convertToAssets(balanceOf(user)),
    depositPrincipal(user))`. The principal cap means marked-up venue quotes
    can never mint coverage (HP-38b: do not rank on claims).
  - `CuratorVault` — `depositPrincipal(user)` alone, a pure O(1) flow ledger
    with no venue read (OWNER RULING 2026-09-07, F3). The `claim` term was
    deleted because, over a curator vault's fan-out, the bounded walk stopped
    COMPLETING inside `Cdp.VENUE_VIEW_GAS_LIMIT` past three real venues and
    priced coverage off a stale cache. HP-38b holds a fortiori: no mark is read
    at all. The cost is that an UNREALIZED loss is invisible — see §5.2.2 for
    the accepted tradeoff and the NOT-YET-IMPLEMENTED compensating control.
- `ICarryCoverage.depositPrincipal(user)` — per-user cost-basis ledger:
  deposits add the asset amount, withdrawals subtract (floored at zero); never
  includes yield. An LE recall (`repayUserDebt`) reduces the ledger by the
  **pre-fee value that left the position** — `valueSpent` = CDT buffer served
  1:1 + deposit token gathered — i.e. the SAME basis the user's shares are
  burned at, NOT the post-fee CDT delivered to the LE. For USDC vaults the
  Transmuter usage fee makes the delivered CDT strictly smaller than
  `valueSpent`; reducing by the delivered amount would leave the ledger
  inflated by the fee and pass that inflation through as free coverage — a CS-1
  charge-side violation (R3, fixed 2026-09-06). At the DV layer the leak is via
  `coverageOf`'s `min(claim, principal)` in the solvent case (`claim ≥
  principal`); at the CuratorVault layer, where coverage IS the ledger (F3), an
  inflated ledger leaks DIRECTLY and unconditionally, so R3 matters strictly
  more there, not less. CDT vaults take no fee, so the two bases coincide there.
  NOTE the CuratorVault also diverges on HOW the ledger is debited: pro rata by
  SHARES rounded UP, never by assets — see §5.2.2.
- `ICanonicalVenueSource.canonicalVenue(vault)` — same selector, same meaning
  ("this address is an owner-blessed coverage venue"), but as of CS-3
  CONTAINMENT (§5.2, 2026-09-07) the implementation in
  `DeploymentVaultFactory` is REWRITTEN. It is no longer `isFactoryVault[v] &&
  canonicalTarget[vaultTargetKey[v]]` (the `(template, venueData)`-pair
  allowlist described in the paragraph below is RETAINED but no longer gates
  this selector — see §5.2 ruling C3). This is still the trust anchor for the
  marks. The mark-inflation defence (HP-38b) is unmoved by CS-3 but is layer
  -dependent: at the DV layer it is the `min(claim, depositPrincipal)` cap
  inside `coverageOf`; at the CuratorVault layer the F3 ruling removed the mark
  entirely, so there is nothing to inflate. The
  Cdp field `deploymentVaultFactory` is typed `ICanonicalVenueSource` and
  wired SET-ONCE (see 01-credit-core.md §2.A.12, §7.9) and gains NO new wire
  under CS-3 (ruling C4) — only the factory's internal implementation of this
  one selector changed.

  Retained pre-CS-3 semantics, for the record: the `(template, venueData)`
  pair allowlist is retroactive (computed from the stored target key, so
  registering a target canonicalizes existing instances of it) and pins REAL
  external venues (Aave pool, Yearn vault, sUSDe, …) whose quotes the owner
  audited. It survives in `DeploymentVaultFactory.canonicalTarget` /
  `vaultTargetKey` as the owner's audit record (§5.2), just demoted from
  gating coverage to gating nothing on-chain.

### 5.2 CS-3 coverage containment (`DeploymentVaultFactory` + `CuratorVault`, PORT-ONLY N4)

`docs/CS3-CONTAINMENT-DESIGN.md`, board ruling T15, rulings C1–C6;
`specs/CAPITAL_LOSS_SURFACE.md:174-175` (HP-A18/HP-A19). No Rust analogue —
see `01-credit-core.md §7.10` for the Cdp-side hard/soft gate pair this
predicate feeds; this section is the factory- and vault-side machinery that
predicate reads.

#### 5.2.1 `DeploymentVaultFactory` — the containment predicate

New local seam interface, declared in-file rather than imported from a shared
`ICuratorRegistry` so the factory takes no dependency on a surface being
concurrently reworked elsewhere (`DeploymentVaultFactory.sol:13-20`):

```solidity
interface ICuratorContainment {
    function isListed(address vault) external view returns (bool);
    function redemptionExposed(address vault) external view returns (bool);
}
```

| Name | Type | Lines | Meaning |
|---|---|---|---|
| `curatorRegistry` | `address` (public) | `:108` | SET-ONCE. While unset, `canonicalVenue` returns `false` for EVERYTHING — coverage globally zero, every borrower pays full rate (fail-safe direction). Also deploy-fatal (§5.2.3), so it cannot ship unset. |
| `canonicalCoverageVault` | `mapping(address ⇒ bool)` (public) | `:125` | Owner's coverage-vault allowlist (ruling C2). Necessary but NOT sufficient — `canonicalVenue` additionally requires the registry to say the vault is listed AND redemption-exposed. Needed because `CuratorRegistry.list()` is permissionless (gated only on `isFactoryVault`, `CuratorRegistry.sol:391-393`), so listing alone proves code identity, not good behaviour, until φ/exclusion/AUM-tracking ship. |
| `CuratorRegistryAlreadyWired` | error | `:133` | `setCuratorRegistry` re-wire guard. |
| `setCuratorRegistry(address)` | external, `onlyOwner` | `:228-233` | SET-ONCE wire. Reverts `CuratorRegistryAlreadyWired` if already set, `ZeroAddress` on the zero address. |
| `registerCanonicalCoverageVault(address)` | external, `onlyOwner` | `:241-245` | Allowlist a CuratorVault. RETROACTIVE both directions — the predicate is computed live at every accrual read, no per-position bookkeeping to unwind on flip. Pre-renounce curation window; freezes at renounce. |
| `unregisterCanonicalCoverageVault(address)` | external, `onlyOwner` | `:248-251` | Symmetric removal. |
| `canonicalVenue(address)` (rewritten) | external view | `:284-298` | The conjunction — see below. |

**`canonicalVenue(v)` (`DeploymentVaultFactory.sol:284-298`):**

```solidity
function canonicalVenue(address vault) external view returns (bool) {
    if (!canonicalCoverageVault[vault]) return false;
    address reg = curatorRegistry;
    if (reg == address(0) || reg.code.length == 0) return false;
    try ICuratorContainment(reg).isListed(vault) returns (bool listed) {
        if (!listed) return false;
    } catch { return false; }
    try ICuratorContainment(reg).redemptionExposed(vault) returns (bool exposed) {
        return exposed;
    } catch { return false; }
}
```

I.e. `canonicalCoverageVault[v] ∧ isListed(v) ∧ redemptionExposed(v)`. Every
failure mode returns `false` (unwired registry, no code at the registry
address, a reverting or gas-bombing view) — coverage 0, charge side, never the
free side. Cdp already gas-caps its call to this selector at
`VENUE_VIEW_GAS_LIMIT` (150k) and treats a revert as zero (§7.9/§7.10 of
`01-credit-core.md`), so the internal `try/catch` here is belt-and-braces for
any other caller that does not gas-cap.

**Ruling C3 — the DeploymentVault leg is retired.** A `DeploymentVault`, even
one whose `(template, venueData)` pair is on `canonicalTarget`, can never
satisfy `canonicalCoverageVault[v]` (it is a different mapping, keyed by vault
address, populated only by `registerCanonicalCoverageVault` — never by
`registerCanonicalVenueTarget`). Direct-to-DV depositors are therefore never
coverage-eligible; they are not refused at the vault layer (ruling C1 —
`DeploymentVaultBase.deposit`/`mint` are untouched), only excluded at this
predicate.

#### 5.2.2 `CuratorVault` — the ported recall + coverage surface (ruling C5/C5a)

`p.deployedTo[]` on `Cdp` is dual-purpose — the coverage set (§7.10) AND the
set `LiquidationEngine` recalls from. A CuratorVault registered into it must
therefore answer the `IDeployableVenue` surface or the first liquidation bans
it and releases the coverage stamp (`Cdp.markVenueLiquidationFailed`,
`Cdp.sol:2908-2910`). `registerDeploymentVenue` STEP 4 already proves this at
registration time by probing `retrievableCdt` and rejecting on zero-or-revert.

| Ported from `DeploymentVaultBase` | To `CuratorVault` | Semantics |
|---|---|---|
| `depositPrincipal` mapping + `_reducePrincipal` (`DeploymentVaultBase.sol:152,1078-1081`) | `CuratorVault.sol:436` (mapping), `:1731` (`_debitPrincipalProRata`) | Per-user cost-basis ledger: deposits add (`:730`, inside `_deposit`), yield never counted. **The DEBIT DIVERGES from the DV deliberately (2026-09-07).** `DeploymentVaultBase` subtracts by the ASSETS an exit received; a CuratorVault share price MOVES, so under a loss the assets figure is SMALLER than the principal the exit actually retired and the ported shape leaves principal HIGH — the FREE side (deposit 100, vault halves, redeem everything for 50 ⇒ `depositPrincipal == 50` on an EMPTIED position). `CuratorVault` therefore debits PURE PRO-RATA BY SHARES, rounded UP: `mulDiv(principal, sharesBurned, sharesBefore, Ceil)`, applied on BOTH exit paths (`_withdraw` `:717`, `repayUserDebt` STEP 3b `:1535`). No `min` against an assets term — that variant selects the assets term under loss and ratchets principal-per-share upward without bound. `sharesBurned == sharesBefore` debits exactly `principal` (no residue on an emptied position); `Ceil` makes the residual err LOW, i.e. the charge side. Tests: `test/CS3Containment.t.sol` §10. |
| `coverageOf(user)` (`DeploymentVaultBase.sol:506-511`) | `CuratorVault.sol:1468` | **DIVERGES from the DV (OWNER RULING 2026-09-07, F3): `depositPrincipal[user]` — a PURE FLOW LEDGER. One SLOAD, no venue reads, no `totalAssets` walk, no external call of any kind.** The DV's `min(convertToAssets(balanceOf(user)), depositPrincipal[user])` mark was ported first and then deleted, on measurement: `test/CS3CoverageGas.t.sol` showed the bounded claim walk stops COMPLETING inside `Cdp.VENUE_VIEW_GAS_LIMIT` past THREE real `DeploymentVault4626` venues (46,553 / 111,221 / 143,555 / 175,889 / 337,560 cold at n=1/3/4/5/10), and because the walk is gas-FLOORED it does not OOG there — it `break`s and prices coverage off the `lastVenueTotal` cache. A real 500e18 venue loss taken after the cache was stamped read back through a 150k stipend as the FULL principal. So the mark was not detecting losses, it was laundering a cache, and queue length is not being capped (a venue skip-list is going in instead). Post-ruling cost: 3,138 gas cold, identical at n=1/5/10. **ACCEPTED TRADEOFF, on the FREE side and knowingly taken:** with no mark an UNREALIZED loss is invisible — a venue can halve, and with nobody exiting `coverageOf` still reports full principal. **The intended compensating control (exclusion-on-redemption-failure, board T6/T10) IS NOT IMPLEMENTED AS OF 2026-09-07** — verified by grep, not assumed: `redemptionExposed` has exactly one write site, at listing (`CuratorRegistry.sol:401`); `isListed` is set true at `:395` and is never set false anywhere in `contracts/`; `CuratorRegistry.slash` (`:664-697`) touches neither flag; and no `delist`/`unlist`/`setRedemptionExposed` entrypoint exists. So a vault can fail every redemption forever, keep both flags and keep zero-rating its borrowers. Until T6/T10 ships this free-side error is UNDETECTED. Two adjacent mechanisms exist and neither closes it: `DeploymentVaultFactory.unregisterCanonicalCoverageVault` (`:248`) is `onlyOwner`, manual, and freezes at renounce; `Cdp.markVenueLiquidationFailed` (`Cdp.sol:2937`) fires on a LIQUIDATION RECALL failure, not a redemption failure, and only for a position under liquidation. A REALIZED loss is still charged in full, because every exit debits the basis pro rata by shares. HP-38b holds more strongly than before: a marked-UP venue mints nothing because no mark is read. Returns 0 under read-only reentrancy, unchanged. Detectors: `test/CS3Containment.t.sol` §10 (no external call, via an all-reverting venue mock; and the tradeoff itself asserted). |
| `serveRedemption(usdcRequested, cdtIn, lender)` | `CuratorVault.sol:serveRedemption` | φ makes `cdtIn` smaller than `usdcRequested`. The vault prorates that allocation to `usdcServed`, rounding the fee down, so partial service pays only on actual volume and a 1-wei fill cannot be overcharged. The lender's USDC leg remains at par; the CDT shortfall is a vault loss recorded by the existing `lastSettledAssets` adjustment. |
| `retrievableCdt(user)` (`DeploymentVaultBase.sol:488-493`) | `CuratorVault.sol:1400` | `min(depositPrincipal[user], _liquidCdtBounded())`. The claim half was deleted with the F3 ruling — this used to take a SECOND gas-bounded `withdrawQueue` walk on top of the liquidity walk. Justified because this view is a PROBE, never an authority: `repayUserDebt` STEP 0 recomputes the true pooled claim from a fresh `totalAssets()` and caps the ask itself, and the LE balance-deltas its own side. The only hard requirements are (i) NONZERO for a genuine depositor, because `Cdp.registerDeploymentVenue` STEP 4 (`Cdp.sol:2675-2679`) rejects zero-or-revert and that probe is PER-CALLER, and (ii) never revert, never OOG — `depositPrincipal` satisfies both and preserves STEP 4's per-caller meaning exactly. Direction of error: after gains it UNDER-states (the safe side, and the side this view's own NatSpec already commits to); after losses it over-states, which costs nothing because STEP 0 re-caps before a token moves. `_liquidCdtBounded` (`:1492`) is the pool-wide CDT-deliverable-now figure and KEEPS its gas-floored walk — `_instantLiquidity()` for a CDT-asset instance, or the Transmuter-bounded (LP-floor + max-usage-fee-haircut) conversion capacity for a paired instance — so `VENUE_PROBE_GAS_FLOOR` / `TRANSMUTER_TAIL_GAS_FLOOR` both survive. Dropping the second walk brought the 3-real-venue cost from 169,489 back under the 150k envelope to 141,622. |
| `repayUserDebt(user, amount)` (`DeploymentVaultBase.sol:546-633`) | `CuratorVault.sol:1535` | `onlyLiquidationEngine`, `nonReentrant`. **F2 ORDERING (2026-09-07): exactly ONE `withdrawQueue` walk, taken at the TOP (STEP 0) before any mutation**, while the LE's whole 500k `VENUE_CALL_GAS_LIMIT` is still available. `taPre = totalAssets()` and `supply = totalSupply()` are captured there and serve BOTH consumers: the claim cap and the STEP-3 burn basis. The pre-fix code walked the queue twice, LATE — once via `convertToAssets` and once via `_syncAum` — after `_pullForWithdraw` and the Transmuter conversion had already spent most of the frame, under a reserve constant ported verbatim from a ONE-venue DeploymentVault. `claim` is `ERC4626._convertToAssets(shares, Floor)` written out term for term over `taPre` (`shares.mulDiv(taPre + 1, supply + 10 ** _decimalsOffset(), Floor)`, matching `lib/openzeppelin-contracts/.../ERC4626.sol:238-240` exactly), so the ask is still capped at `min(amount, claim)` and a recall can never reach another depositor's shares (HP-A19 structural mitigation). Serves from `cdtBufferLedger` first, then gathers deposit token (idle, then a gas-reserved `extRecallPull` withdrawQueue walk, `:1719`) and converts via the Transmuter if paired-asset. **B7 (2026-10-04):** CDT that a DeploymentVault venue paid during that pull (booked into `cdtBufferLedger` by `_withdrawFromVenue`, see the next row) is served 1:1 BEFORE the conversion — `arrived = cdtBufferLedger − fromBuffer`, capped at `stillNeeded`, added to `fromBuffer` and `valueSpent` — so a DV liquid only in CDT no longer yields `sent == 0` (zero delta ⇒ LE ban) after a positive probe. Burns `valueSpent.mulDiv(supply, taPre, Ceil)` shares — `taPre` IS the pre-deduction basis, so the old `idleLedger + cdtBufferLedger + _venueTotal() + valueSpent` reconstruction is DELETED, not re-derived (it also read LOW whenever `_pullForWithdraw` lost value to venue exit slippage, inflating the burn). `REPAY_RESERVE_GAS` (`:214`) remains a flat queue-independent tail reserve. Before burning shares, recall MUST call the wired allocator, which validates the live user share balance against its share book, debits principal conservatively, and performs the registry's O(1) tracked-AUM debit. This accounting is mandatory and atomic: any callback failure reverts the recall; no optional AUM report or vault self-reporting seam remains. STEP 3b keeps the R3 PRE-FEE basis — the debit is pro-rata on the SHARES burned at `valueSpent`, not the post-fee `sent` delivered to the LE. Reducing by `sent` would leave the ledger inflated by the Transmuter usage fee and pass that inflation through `coverageOf`'s `min()` as free coverage. Also zero-floors `lastSettledAssets` by `valueSpent` (CuratorVault-only, no DV analogue — a recall is a withdrawal, not a curator loss; without this the next `settleProtocolPayment` would under-collect the protocol leg until the vault re-earned the recalled principal). |
| — (CuratorVault-only, B7, 2026-10-04) | `_withdrawFromVenue(venue, amount)` | Returns the DEPOSIT-ASSET balance delta (callers credit idle), and on a paired instance ALSO books any CDT balance delta into `cdtBufferLedger`. A DeploymentVault's `maxWithdraw` counts its CDT buffer and its `_payout` answers a deposit-token shortfall in CDT (`DeploymentVaultBase.sol:726-756`); before this the CDT landed on the CuratorVault outside every ledger, so `totalAssets` dropped by it (depositor loss on refill / reallocate / recall) while the recall probe still counted it. Credit is a balance delta on the vault's own CDT, so `_checkHeldLedgers` stays satisfied; every caller is `nonReentrant`. Tests: `test/regression/RecallProbeSoundness.t.sol` (`test_B7_*`, fuzz). Residual: `maxWithdraw` for a USER exit still counts the slice as deposit asset ⇒ such an exit reverts (fail-closed). |
| — (CuratorVault-only, B2, 2026-10-04) | `submitCap(venue, newCap)` raise branch | Reverts `UnsupportedVenue(venue)` when `VenueAdmission.isMorphoVaultV2(venue)` (answers `liquidityAdapter()` with one ABI word; raw staticcall, 30k gas cap, no returndata copy). Every exit/recall probe is `maxWithdraw`-gated while `_supplyToVenue` skips `maxDeposit`; Morpho Vault V2 hard-codes `maxWithdraw` to 0 yet accepts deposits ⇒ admitting it locks the capital. Lowering a cap is never refused. Same check in `DeploymentVault4626.initialize`. |
| `pokeCoverageAccrual` modifier, declared ahead of `nonReentrant` (`DeploymentVaultBase.sol:185-211`) | `CuratorVault.sol:464-468` (modifier), `:1447-1463` (`_pokeCoverageAccrual`), applied on `withdraw` (`:668-676`) and `redeem` (`:677-698`) | Best-effort gas-capped `Cdp.accrue` poke BEFORE the shrink is applied. Must run OUTSIDE `nonReentrant`: `coverageOf` returns 0 while the guard is entered, so an in-guard poke would stamp `coveredAtLastAccrual = 0` and, via §7.9's `min(now, atLastAccrual)` clamp, retro-charge the ENTIRE window at zero coverage (R4 — measured as a full-window 2x retro-charge on the DV before this fix). Fail-safe on every leg: unset/code-less `cdpContract` skips up front (an extcodesize precheck on a code-less address reverts uncatchably otherwise), an unstamped owner skips, and a reverting/OOG `accrue` is swallowed. |
| — (new, C5a) | `setCdpContract(address)` (`CuratorVault.sol:1338`) — `onlyOwner`, SET-ONCE (`CdpContractAlreadyWired`), reverts on re-wire. **OWNER RULING 2026-09-07: the companion `setLiquidationEngine(address)` is DELETED**; `onlyLiquidationEngine` derives the engine LIVE from `Cdp.liquidationEngine()` (`Cdp.sol:426`) via `_liquidationEngine()` (`CuratorVault.sol:543`), so no engine address is ever stored or accepted | Delivered as setters rather than new `CoreParams` fields (`CuratorVault.sol:327-340` is constructor-immutable) so the factory / `RuleVaultFactory` / deploy-script / test construction sites are untouched, and so three concurrently-editing lanes don't collide on the constructor signature. Precedent: `Cdp.setDeploymentVaultFactory` (`Cdp.sol:1054-1061`). Unset is fail-safe both ways: no LE ⇒ `repayUserDebt` reverts, vault merely un-recallable (and un-registerable, since STEP 4's probe then fails); no Cdp ⇒ the poke is a no-op, exactly as on the DV (`DeploymentVaultBase.sol:1063`). |

**Loss-surface note (HP-A19):** `repayUserDebt` burning shares and sending CDT
to `msg.sender` makes a wrong or hostile `liquidationEngine` wiring a DIRECT
depositor-principal-theft primitive — the one place in CS-3 where the worst
case is principal loss rather than rate evasion. `setCdpContract` is far
weaker: the poke target is only ever called through a gas-capped
`try/catch` on a view + `accrue`, so a wrong wire costs at most a wasted gas
stipend and a missed window settle (which OVER-charges, not under-charges).
Both are SET-ONCE with no re-wire path, and both are asserted deploy-fatal in
`_assertConformance` (§5.2.3).

#### 5.2.3 Deploy-conformance (`script/DeployFullSystem.s.sol`)

Precedent for deploy-fatality: the disco-oracle wiring fix on master
(`315db6e3`). Five `require`s, each failing `forge script` non-zero on revert:

1. `dvFactory.curatorRegistry() == address(curatorRegistry)` — containment
   seam wired (checked in `_assertConformance`).
2. `dvFactory.canonicalCoverageVault(coverageVault)` — the sim's coverage
   vault is on the owner allowlist (checked in `_wireCarrySpine`).
3. `curatorRegistry.isListed(coverageVault)` — listed.
4. `curatorRegistry.redemptionExposed(coverageVault)` — redemption-exposed.
5. `dvFactory.canonicalVenue(coverageVault)` — the composed predicate agrees
   with the three legs asserted separately (localizes vs. proves composition).

Plus the NEGATIVE assertion `!dvFactory.canonicalVenue(carryVenue)` where
`carryVenue` is a plain registered canonical DeploymentVault target — the
assertion that would catch ruling C3 being implemented as an `OR` instead of
an `AND` (a non-CuratorVault silently re-admitted to coverage).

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
| `ltvCap` | view | reverts if unregistered (PORT-ONLY, owner-ruled 2026-09-17/19) |
| `noDelay` | view | reverts if unregistered (derived: `ltvCap(asset) > MAX_LTV_HARD_CAP`; PORT-ONLY, owner-ruled 2026-09-19) |
| `requireSameCollateralClass` | view | reverts `MixedDelayClassCollateral` (PORT-ONLY, owner-ruled 2026-09-17/19) |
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
| `inv_max_ltv_bounded` | `∀ a ∈ basket. a.max_LTV ≤ config.max_ltv_cap` (per-asset config value) | expensive | structural — `temp_ltv` checked at register |
| `inv_max_ltv_hard_cap` | `∀ a ∈ basket. a.max_LTV ≤ MAX_LTV_HARD_CAP` — this library's alias, now bound to `NO_DELAY_LTV_HARD_CAP` (96%, absolute; owner-ruled 2026-09-19) | expensive | structural — `_registerAsset` checks |
| `inv_owner_governance_distinct` | inherited | cheap | inherited |
| `inv_no_unilateral_capital_loss_path_COL` | conjunction | composite | composite |
| `inv_instantiate_assets_bypass_onboarding` | history witness | ghost | FV-only |
| `inv_autonomous_windows_in_future_when_created` | history witness | ghost | FV-only |
| `inv_onboarding_end_immutable` | structural | cheap | enforced by `updateAsset` revert paths |
| `inv_ltv_cap_immutable` | PORT-ONLY (owner-ruled 2026-09-17/19), no Rust analogue | cheap | enforced by `updateAsset` (`LtvCapImmutable`) |
| `inv_no_delay_iff_cap_above_default` | PORT-ONLY (owner-ruled 2026-09-17/19), no Rust analogue | cheap | enforced by `_requireNoWindowIfNoDelay` at register + update (`NoDelayAssetHasWindow`) |
| `inv_autonomous_default_cap` | PORT-ONLY (owner-ruled 2026-09-17/19), no Rust analogue | structural | `maybeOnboard` hard-codes `max_ltv_cap = 0` |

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
| COL-2 | `_registerAsset` rejects `denom == bytes32(0)` and `denom == GLOBAL_SENIOR_KEY` (2026-09-27) | `_registerAsset` | T |
| COL-3 | `_registerAsset` defaults `max_ltv_cap == 0 ⇒ MAX_LTV_HARD_CAP` (90%), rejects `max_ltv_cap > NO_DELAY_LTV_HARD_CAP` (96%, `LtvCapOutOfRange`), and rejects `temp_ltv > max_ltv_cap` (owner-ruled 2026-09-19: bound moved from the flat 90% to the ASSET's own cap) | `_registerAsset` | T |
| COL-4 | `addAssetAtInstantiate` rejects non-zero `onboarding_window_end` | entry | T |
| COL-5 | `addAssetAutonomous` stamps `window_end = now + 90 days` regardless of input | entry | E |
| COL-6 | `targetMaxLTV` returns `temp_ltv` during window, else Disco-driven value, capped at the ASSET's own `max_ltv_cap` (owner-ruled 2026-09-19; was the flat `MAX_LTV_HARD_CAP`). Renamed from `currentMaxLTV` by the 2026-09-22 ruling — semantics unchanged. | `targetMaxLTV` | M |
| COL-7 | `currentMaxLTV` = `applied + committed x min(1, elapsed/14d)`, clamped to `[0, max_ltv_cap]`; the SETTLED line `applied` moves at most 5e16 per 14 d in BOTH directions, and `|committed| <= 5e16` at every write (owner ruling 2026-09-22; PORT-ONLY). §3.5bis | `currentMaxLTV`, `pokeLtv` | M |
| COL-8 | `pokeLtv` is permissionless, idempotent, and may only move `currentMaxLTV` TOWARD `targetMaxLTV`; inside an open window `committed` may only shrink toward 0 and `windowStart` is not reset (the direction lock). §3.5bis | `pokeLtv` | M |
| COL-9 | Every registration path seeds the glide with `applied = temp_ltv` — an unseeded asset degrades to the old instant-jump behaviour, so this is a correctness requirement, not a default. §3.5bis | `_registerAsset` -> `_seedGlide` | M |
| COL-7 | `requireWithdrawAllowed` reverts iff in window | entry | T |
| COL-8 | `requireBorrowAllowed` reverts iff in window AND `totalAfter > lentIntoTranche` | entry | T |
| COL-9 | `isValidCollateral(0)` returns false | entry | T (vacuous) |
| COL-10 | `isAssetInOnboarding(unknown)` returns false (no revert) | entry | T |
| COL-11 | PORT-ONLY (owner-ruled 2026-09-17/19): `max_ltv_cap` is post-registration immutable (`0` on update means unchanged), AND `noDelay(max_ltv_cap) ⇒ max_threshold_to_delay == 0` holds after every register/update write | `updateAsset`, `_registerAsset`, `_requireNoWindowIfNoDelay` | T |
| COL-12 | PORT-ONLY (owner-ruled 2026-09-17/19): `maybeOnboard` always registers `max_ltv_cap == 0` (the 90% default) | `maybeOnboard` | T |
| COL-13 | PORT-ONLY (owner-ruled 2026-09-17/19): `requireSameCollateralClass(a, b)` reverts iff `noDelay(a) != noDelay(b)` | `requireSameCollateralClass` | T |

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

---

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
