# Oracle — Rust↔Solidity Logic Parity Audit

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Rust source:** `/Users/EBmic/membrane-core/contracts/oracle/src/contracts.rs` (1111 lines), `state.rs`.
**Solidity port:** `/Users/EBmic/membrane-solidity/contracts/Oracle.sol` (491 lines).
**Reference docs:** `SOLIDITY_PORT_GUIDE.md` "Oracle (Phase D)" section,
`audit/Oracle-findings.md`, debug-find #9, #10 in `evm-defi-audit/SKILL.md`.

---

## Executive summary

The Solidity Oracle is **not a parity port** — it's a directed replacement.
The Rust contract implements a 3-tier price resolution:

1. **Pyth** USD-quoted feed (primary).
2. **Osmosis GeometricTwapToNow** chain of pools → asset-in-OSMO conversion.
3. **OSMO/USD price** from Pyth `OSMO_USD_PRICE_ID`, OR (fallback) median of
   `pools_for_usd_par_twap` (USD-par TWAPs through Osmosis), then multiply
   `asset_price_in_osmo * quote_price`.

The port directive (`SOLIDITY_PORT_GUIDE.md` "Oracle (Phase D)" + audit
pattern #10) replaces this with a **2-tier system** using only EVM-native
oracles:

1. **Uniswap V3 TWAP** `observe([twapSecs, 0])` (primary).
2. **Operator-supplied last-good fallback** (secondary), bounded by
   `fallbackStalenessS` ≤ 1 hour.

Plus a per-asset circuit breaker (permissionless trip + governance reset),
`is_usd_par` cap (preserved verbatim), and three semantic-specific deviation
errors. **Chainlink is also dropped** (per the directive).

This is a deliberate, complete replacement — almost no Rust code carries
over. The parity audit therefore focuses on:
(a) verifying NO orphaned Rust-tier guards remain,
(b) confirming the `is_usd_par` semantics preserve the Rust behavior,
(c) confirming the circuit-breaker trip threshold semantics,
(d) checking for new attack surfaces introduced by the EVM choice.

### Divergences summary

| # | Severity | Class | Title |
|---|---|---|---|
| OR-1 | Critical | Intentional | Pyth → UV3 + operator fallback (no Chainlink) — full hierarchy replaced. Verified. No orphaned Pyth/Osmosis-TWAP guards in Solidity |
| OR-2 | Major | Intentional | Staleness check on UV3 TWAP intentionally dropped (debug-find #10 — TWAP is "fresh-by-construction"). Verified |
| OR-3 | Major | Intentional | `is_usd_par` cap at $1 preserved verbatim — verified at `getPrice:281-283` |
| OR-4 | Major | Intentional | Circuit-breaker trip threshold semantics: trip when `dev > cbTripThresholdPct`. Verified |
| OR-5 | Major | Drift (pre-existing in findings) | Permissionless `tripCircuitBreaker(asset, observedPrice)` accepts caller-supplied `observedPrice` (no on-chain attestation) — DoS griefable |
| OR-6 | Major | Drift (pre-existing in findings) | `setFallbackPrice` self-locks after a real ≥10% flash-crash (deviation gate against stale cached fallback; `resetCircuitBreaker` doesn't clear cached price) |
| OR-7 | Major | Drift | TWAP window has no minimum floor (`twapSecs = 1` is accepted — flash-loan-manipulable spot read) |
| OR-8 | Major | Drift | `OracleSource.decimals` is one field for a TWO-token Uniswap pool — silently mispriced for non-18-decimal quote tokens |
| OR-9 | Major | Intentional | Single-feed-per-asset (UV3 + operator). Rust used multi-pool TWAP CHAINS for asset → OSMO → USD. Port loses the asset→OSMO→USD chain entirely. Acceptable if every asset has a USD-quoted UV3 pool, but breaks for assets only routable via intermediate hops |
| OR-10 | Minor | Drift | Rust `oracle_time_limit` parameter (per-call freshness window) is dropped; port has a single `fallbackStalenessS` config value |
| OR-11 | Minor | Drift | Rust `basket_id` selector to choose between multiple oracle configs per asset is dropped; port has one `OracleSource` per asset |
| OR-12 | Minor | Intentional | `MAX_ORACLE_STALENESS_S = 1 hour` hard cap on fallback — Rust has no equivalent on `oracle_time_limit`. Port stricter |
| OR-13 | Minor | Intentional | `MAX_PRICE_DEVIATION_PCT = 10%` hard cap on `maxDeviationPct` — Rust has no deviation concept. Port stricter |
| OR-14 | Minor | Intentional | Two-role admin (owner sets asset configs, governance sets fallback prices) — Rust has owner-only |
| OR-15 | Minor | Drift (pre-existing in findings) | UV3 pool `observationCardinality` not validated at config time — fresh pools silently degrade to operator-fallback-only |
| OR-16 | Minor | Drift (pre-existing in findings) | Auto-trip branch in `setFallbackPrice` is structurally unreachable (cbTripThresholdPct >= maxDeviationPct invariant) |
| OR-17 | Minor | Drift | `_deviationPct(_, 0) == 0` silently no-ops (`tripCircuitBreaker(asset, 0)` cannot trip on "feed-died" observation) |
| OR-18 | Informational | Drift | Rust returns `PriceResponse { prices: Vec<PriceInfo>, price, decimals }` with provenance per source. Port returns `(uint256 price, uint256 timestamp)` — provenance lost |
| OR-19 | Informational | Drift | `pools_for_usd_par_twap` median path is dropped (was Rust's fallback for OSMO/USD when Pyth dies). Port has no equivalent median-of-feeds fallback |
| OR-20 | Informational | Drift | Rust `instantiate` clone-config bootstrap (copy from another oracle contract) is omitted in port |

---

## Detailed divergences

### OR-1 (Critical, Intentional) — Full hierarchy replaced — VERIFIED

**Rust** (`contracts.rs:600-991`, `get_asset_price`):

```
Tier 1: Pyth USD feed (oracle_info.pyth_price_feed_id)
Tier 2: Osmosis Geometric TWAP chain via oracle_info.pools_for_osmo_twap → asset_in_osmo
Tier 3: Pyth OSMO_USD_PRICE_ID OR median(Osmosis USD-par TWAPs in config.pools_for_usd_par_twap)
        → quote_price ( OSMO/USD )
final = asset_in_osmo * quote_price
```

Pyth client crate `pyth_sdk_cw`, Osmosis-specific `osmosis_std::types::osmosis::twap`.
Both are Cosmos-only.

**Solidity:**

```
Tier 1: Uniswap V3 `pool.observe([twapSecs, 0])` → tick → tickToPrice
Tier 2: Operator-supplied `fallbackPrices[asset]` (PriceTuple)
final = whichever is valid, with deviation check between them
```

Verified by `grep -nE "pyth|chainlink|osmosis|TWAP|Aggregator" Oracle.sol`: zero
hits. No orphaned Rust-tier guards. The port is a clean replacement.

The SPEC_MAP (`SOLIDITY_PORT_GUIDE.md` line 227): "Pyth feed queries become
Chainlink AggregatorV3 calls on the EVM port" — was the ORIGINAL plan but
later revised to drop Chainlink. The port code reflects the LATER directive
(UV3 + operator only), and the guide line 227 is now stale. Worth updating
the guide.

---

### OR-2 (Major, Intentional) — UV3 staleness check dropped — VERIFIED

**Solidity** (`Oracle.sol:386, 442-446`):

```solidity
out.updatedAt = block.timestamp;   // ALWAYS now after successful observe()
out.valid = true;
```

`_isFresh` is called ONLY against the fallback tier (line 298, 342). Verified
no staleness check on UV3.

This matches `evm-defi-audit/SKILL.md` debug-find #10: TWAP is "fresh by
construction" — `observe()` returns the window-average AS OF NOW. A
staleness check against `block.timestamp - updatedAt` would always be zero;
dead check.

---

### OR-3 (Major, Intentional) — `is_usd_par` cap — VERIFIED

**Rust** (`contracts.rs:982-984`):

```rust
if oracle_info.is_usd_par && asset_price > STATIC_USD_PRICE {
    asset_price = STATIC_USD_PRICE;
}
```

`STATIC_USD_PRICE = Decimal::one()` = 1.0.

**Solidity** (`Oracle.sol:281-283`):

```solidity
if (src.isUsdPar && resolved > MembraneMath.DECIMAL_FRACTIONAL) {
    resolved = MembraneMath.DECIMAL_FRACTIONAL;
}
```

`DECIMAL_FRACTIONAL = 1e18` = 1.0 in fixed-point. Verified verbatim port.

---

### OR-4 (Major, Intentional) — Circuit-breaker trip threshold semantics — VERIFIED

**Spec:** trip when `dev > cbTripThresholdPct`.

**Solidity** (`Oracle.sol:218-227`):

```solidity
function tripCircuitBreaker(bytes32 asset, uint256 observedPrice) external {
    PriceTuple memory prev = fallbackPrices[asset];
    if (!prev.valid) revert UnknownAsset(asset);
    uint256 dev = _deviationPct(observedPrice, prev.price);
    if (dev <= cbTripThresholdPct) {
        revert DeviationBelowTripThreshold(asset, dev, cbTripThresholdPct);
    }
    circuitBreaker[asset] = true;
    emit CircuitBreakerTrippedEvent(asset, dev);
}
```

Strict `>`, NOT `>=`. The boundary case `dev == cbTripThresholdPct` does NOT
trip (it reverts on `dev <= cbTripThresholdPct`). Conservative and verified.

The constructor enforces `cbTripThresholdPct >= maxDeviationPct` (lines
153-155), so the trip threshold is always at least as loose as the deviation
gate. This makes the auto-trip in `setFallbackPrice` structurally unreachable
(OR-16) but is a sane invariant otherwise.

---

### OR-5 (Major, Drift, pre-existing) — `tripCircuitBreaker` DoS

See `Oracle-findings.md` finding 2 + `SKILL.md` debug-find #16. Caller
supplies any `observedPrice`. An attacker passes a fabricated price that
beats `cbTripThresholdPct`, trips the asset, freezes every `whenPriceSafe`
consumer until governance resets.

**Spec context:** `SOLIDITY_PORT_GUIDE.md` line 237: "TripCircuitBreaker is
permissionless on the Cosmos side. Solidity port should keep it
permissionless — keepers can trip the breaker on observed deviation faster
than governance can react." — but the EVM port introduces a new attack
surface BY accepting the observation off-chain. The Rust permissionless trip
takes ONLY `(asset, observation)` and the observation is on-chain
attestable; in the EVM port the on-chain attestation is absent.

**Recommendation (intent-preserving):** Inside `tripCircuitBreaker`, re-read
the UV3 TWAP via `_readUniswap(sources[asset])` and use that as the
`observedPrice` rather than a caller-supplied value. Reverts cleanly when
the pool itself disagrees.

---

### OR-6 (Major, Drift, pre-existing) — `setFallbackPrice` self-lock

See `Oracle-findings.md` finding 1. After a real ≥10% market move,
governance can't push a single-step corrected price because the deviation
gate fires against the STALE cached fallback. `resetCircuitBreaker` doesn't
clear `fallbackPrices[asset].price`.

**Rust has no equivalent self-locking** — Rust has no operator-fallback tier
at all. So the divergence is a port-introduced bug, not a Rust-parity
question.

---

### OR-7 (Major, Drift) — TWAP minimum window not enforced

See `Oracle-findings.md` finding 3. `_validateSource` only rejects
`twapSecs == 0`. `twapSecs = 1` is accepted — equivalent to a spot read.

**Rust** uses `twap_timeframe` argument (in minutes) passed by the QUERY
caller; the Rust contract has no minimum floor either. So this is technically
parity. BUT the Rust query callers (CDP, etc.) pass conservative timeframes
(typically 30 min); the port's `twapSecs` is set per-asset by owner and
becomes a static config — a single misconfiguration locks in the
flash-loan-manipulable feed.

**Recommendation:** Add `MIN_TWAP_SECS = 300` (or 1800) to
`MembraneConstants` and enforce in `_validateSource`. Already noted in
findings.

---

### OR-8 (Major, Drift) — `OracleSource.decimals` ambiguous for two-token pools

See `Oracle-findings.md` finding 4. UV3 pools return ratios between two
tokens with potentially different decimals. The port collapses both into a
single `decimals` field.

**Rust** maintained `decimals` per oracle config AND included pool-level
quote info in `pools_for_osmo_twap`. Port flattens this.

Verified critical for non-18-decimal quote tokens. Recommendation: add
`baseDecimals` + `quoteDecimals` to `OracleSource`.

---

### OR-9 (Major, Intentional) — Single-feed-per-asset

**Rust** supported chained TWAPs (`pools_for_osmo_twap` array) plus
recursive resolution: e.g., milkTIA → TIA pool, then look up TIA → USD via
its own oracle config (line 791-857). Multi-hop pricing.

**Solidity** has ONE UV3 pool per asset. No chaining. If milkTIA has no
direct USD-quoted UV3 pool, the port cannot price it.

**Recommendation:** If multi-hop pricing is required, add a per-asset
`secondaryPool` or chain definition. Otherwise document the constraint:
every asset MUST have a direct USD-quoted UV3 pool.

---

### OR-10 / OR-11 (Minor, Drift) — Dropped Rust parameters

- `oracle_time_limit`: Rust accepts a per-call freshness window. Port has
  one global `fallbackStalenessS`. Acceptable simplification.
- `basket_id`: Rust supports MULTIPLE oracle configs per asset (one per
  basket). Port has one config per asset. Membrane mostly uses basket_id=1
  in practice; the multi-basket feature is unused in the port.

---

### OR-15 (Minor, Drift, pre-existing) — Cardinality not validated

See `Oracle-findings.md` finding 5. A fresh UV3 pool may have
`observationCardinality = 1`, causing `observe()` to revert with `OLD` for
any non-trivial window. Port silently falls through to operator-fallback
only.

---

### OR-16 (Minor, Drift) — Unreachable auto-trip branch

See `Oracle-findings.md` finding 10 + `SKILL.md` debug-find #9. The
`setFallbackPrice` auto-trip branch is dead code under the constructor
invariant `cbTripThresholdPct >= maxDeviationPct`. Document or remove.

---

### OR-17 (Minor, Drift) — `_deviationPct(_, 0) == 0` silently no-ops

See `Oracle-findings.md` finding 11. `tripCircuitBreaker(asset, 0)` cannot
trip on "feed-died" observation because `_deviationPct(0, prev.price)`
returns 0. Combined with OR-5 (caller-supplied observation), this is mildly
defensive against the trivial trip; but it also disables a legitimate "feed
returned zero" signal.

---

### OR-19 (Informational) — `pools_for_usd_par_twap` median path dropped

Rust falls back to `median(USD-par TWAPs)` when Pyth OSMO/USD dies. Port
has NO median-of-feeds fallback (operator must publish a single fallback).
This was an explicit port directive ("drop Chainlink, drop Pyth") but the
median-of-multiple-feeds robustness is also gone.

---

## Conservation / invariant checks

### `is_usd_par` invariant

Both implementations cap at $1 for the FINAL resolved price. Verified
identical semantics, applied AFTER the tier resolution.

### Circuit breaker

- Trip set: `setFallbackPrice` (auto, when `dev > cbTripThresholdPct` — dead
  branch under invariant), `tripCircuitBreaker` (permissionless,
  caller-supplied observation).
- Trip clear: `resetCircuitBreaker` (governance only).

Verified asymmetric trip-vs-reset auth — consistent with "trip is
keeper-callable, reset is human-judgment-required".

### `cbTripThresholdPct >= maxDeviationPct`

Enforced at three sites (lines 153, 249-251, 257-259). Confirmed.

### Two-role admin

- Owner: addAsset / editAsset / removeAsset (`onlyOwner`).
- Governance: setFallbackPrice / resetCircuitBreaker / timelocked config
  changes (`onlyGovernance`).

Per `SOLIDITY_PORT_GUIDE.md` Amendment 4. Verified.

---

## Cross-check against `evm-defi-audit/SKILL.md` debug finds

| Debug find | Application to this audit |
|---|---|
| #9 (auto-trip unreachable) | OR-16 confirms |
| #10 (TWAP fresh-by-construction) | OR-2 confirms |
| #16 (permissionless trip with caller-fabricated price) | OR-5 confirms |

All three findings are directly applicable; the audit findings file already
captures them.

---

## Verification summary

| Port directive | Verified? |
|---|---|
| Drop Chainlink | Yes — zero Chainlink/AggregatorV3 references in Oracle.sol |
| Drop Pyth | Yes — zero Pyth references in Oracle.sol |
| Replace with UV3 + operator fallback | Yes — `_readUniswap` + `fallbackPrices` |
| Drop UV3 staleness check (audit pattern #10) | Yes — `updatedAt = block.timestamp` after observe() |
| Preserve `is_usd_par` cap | Yes — verbatim at getPrice:281-283 |
| Trip when `deviation > cbTripThresholdPct` | Yes — strict `>` at tripCircuitBreaker:222 |
| Permissionless trip | Yes (but with new attack surface — see OR-5) |
| No orphaned Rust-Pyth-specific guards | Yes — clean replacement |

---

## Recommendations summary

| Action | Priority |
|---|---|
| Re-read UV3 inside `tripCircuitBreaker` to bind observation on-chain | Major (OR-5) |
| Clear cached fallback in `resetCircuitBreaker` (or add `forceResetFallback`) | Major (OR-6) |
| Add `MIN_TWAP_SECS` constant and enforce in `_validateSource` | Major (OR-7) |
| Split `decimals` → `baseDecimals` + `quoteDecimals` | Major (OR-8) |
| Validate UV3 `observationCardinality` at addAsset/editAsset time | Minor (OR-15) |
| Remove or NatSpec the unreachable auto-trip branch | Minor (OR-16) |
| Update `SOLIDITY_PORT_GUIDE.md` line 227 to reflect UV3+operator (not Chainlink) | Informational |
