# Oracle.sol — Security Audit (Phase E)

**Auditor**: evm-defi-audit skill
**Date**: 2026-05-10
**Contract**: `/Users/EBmic/membrane-solidity/contracts/Oracle.sol` (491 lines)
**Architecture**: 2-tier oracle — Uniswap V3 TWAP primary + operator-supplied fallback secondary, per-asset circuit breaker, three distinct deviation errors. NO Chainlink.

---

## Executive summary

Oracle.sol has a thoughtful 2-tier design with hard-cap-validated deviation thresholds, a "freshness-by-construction" TWAP semantic that correctly avoids a dead staleness check, and three semantic-specific deviation errors. Owner / governance roles are correctly separated.

Highest-impact concerns:

1. **Self-locking fallback after a real flash-crash** (Major). `setFallbackPrice` enforces `dev <= maxDeviationPct` (10%) against the prior fallback, with no governance escape hatch. After a legitimate >10% market move, governance cannot publish a new fallback. The only off-ramp is `resetCircuitBreaker`, which does NOT clear the prior fallback price — the deviation gate still fires. Asset becomes permanently `OracleSourcesDisagree`-locked until an operator chains many sub-10% updates inside `fallbackStalenessS` to walk the cached value.
2. **Permissionless circuit-breaker griefing** (Major). `tripCircuitBreaker(asset, observedPrice)` is callable by anyone with any `observedPrice` argument. The caller chooses `observedPrice` directly — there is no oracle-attested observation. Whenever an attacker wants to halt the protocol, they call with a fabricated `observedPrice` that beats `cbTripThresholdPct` deviation; the asset trips and every consumer that uses `whenPriceSafe` reverts until governance manually resets.
3. **TWAP window has no minimum floor** (Major). `_validateSource` only rejects `twapSecs == 0`. A 1-second window is accepted, which collapses TWAP into spot price — flash-loan manipulable (SOL-Defi-Oracle-5 + SOL-Defi-Oracle-13 + SOL-AM-PMA-2). Governance hygiene mitigates, but defense-in-depth wants a floor (≥ 300 s industry minimum).
4. **`OracleSource.decimals` is one field for a two-token pool** (Major / clarification). The struct exposes a single `decimals` value used as the `assetDecimals` argument to `_tickToPrice`. A Uniswap V3 tick price is the *ratio* between two ERC20s with potentially different decimals; collapsing both into one scalar is ambiguous and decoupled from the protocol's standard 18-decimal output assumption. If `decimals` is meant to be `quoteDecimals - baseDecimals`, the scaling math is wrong for any pool whose quote ≠ 18 decimals. If it is the asset's native decimals, the quote-side decimals are silently assumed to be 18.

---

## Summary table

| # | Severity | Title | Category |
|---|----------|-------|----------|
| 1 | Major | Fallback gate locks out legitimate post-crash updates | Oracle / Access |
| 2 | Major | Permissionless `tripCircuitBreaker` DoS griefable with fabricated price | Oracle / DoS |
| 3 | Major | TWAP window has no minimum floor (1-second windows accepted) | SOL-Defi-Oracle-5, SOL-AM-PMA-2 |
| 4 | Major | `OracleSource.decimals` ambiguous for two-token Uniswap pools | SOL-Defi-Oracle-8 / SOL-Token-FE-3 |
| 5 | Minor | UV3 pool `observationCardinality` not validated at config time | Oracle |
| 6 | Minor | `_resolvePrice` reverts with `bytes32(0)` losing asset context | UX |
| 7 | Minor | `getPrice` double-calls `_readUniswap` (modifier + body) | Gas |
| 8 | Minor | First-time `setFallbackPrice` is unbounded (prev.valid == false) | Oracle |
| 9 | Minor | `isPriceSafe` returns `false` for both "unconfigured" and "stale" | UX |
| 10 | Informational | Auto-trip branch in `setFallbackPrice` is structurally unreachable | Code health |
| 11 | Informational | `_deviationPct(_, 0) == 0` silently no-ops some inputs | Code health |
| 12 | Informational | `setFallbackPrice` is `onlyGovernance` not `onlyOwnerOrGovernance` | Access |
| 13 | Informational | `isPriceSafe` ignores `_isConfigured(src)` | UX |
| 14 | Informational | No event when `_readUniswap` swallows a `pool.observe` revert | Observability |

---

## Detailed findings

### 1. Self-locking fallback after a real flash-crash (Major)

**Location**: `setFallbackPrice` (lines 199–212).

**Code**:
```solidity
function setFallbackPrice(bytes32 asset, uint256 price) external onlyGovernance {
    if (price == 0) revert PriceUnavailable(asset);
    PriceTuple memory prev = fallbackPrices[asset];
    uint256 dev = _deviationPct(price, prev.valid ? prev.price : 0);
    if (prev.valid && dev > maxDeviationPct) {
        revert FallbackPriceJumpTooLarge(asset, dev, maxDeviationPct);
    }
    fallbackPrices[asset] = PriceTuple({price: price, updatedAt: block.timestamp, valid: true});
    ...
}
```

**Problem**: After a real ≥10% market move, governance cannot push a single-step corrected price. `resetCircuitBreaker` resets the boolean trip flag but leaves `fallbackPrices[asset].price` cached at the pre-crash value, so the next `setFallbackPrice` still hits `FallbackPriceJumpTooLarge`. To migrate the cached fallback, governance must walk the value in sub-`maxDeviationPct` steps, each separated only by gas, but each step also potentially auto-trips the circuit breaker via the (also-unreachable) auto-trip branch — see finding 10.

**Impact**: During the most operationally critical moments (real flash-crash), the operator-fallback tier cannot be updated. If UV3 is also in a manipulated state, the asset's price becomes effectively un-publishable.

**Recommendation**:
- Add a governance-only `forceResetFallback(bytes32 asset)` (or extend `resetCircuitBreaker` to clear the cached fallback) that wipes `fallbackPrices[asset]`, returning the next `setFallbackPrice` to first-time / unbounded mode.
- Alternatively, allow `setFallbackPrice` to bypass the deviation gate when the circuit breaker is currently tripped (the act of resetting is implicit acknowledgement that the cache is stale).

---

### 2. Permissionless `tripCircuitBreaker` DoS (Major)

**Location**: `tripCircuitBreaker` (lines 218–227).

**Code**:
```solidity
function tripCircuitBreaker(bytes32 asset, uint256 observedPrice) external {
    PriceTuple memory prev = fallbackPrices[asset];
    if (!prev.valid) revert UnknownAsset(asset);
    uint256 dev = _deviationPct(observedPrice, prev.price);
    if (dev <= cbTripThresholdPct) {
        revert DeviationBelowTripThreshold(asset, dev, cbTripThresholdPct);
    }
    circuitBreaker[asset] = true;
    ...
}
```

**Problem**: `observedPrice` is caller-supplied — there is no on-chain attestation that the price was actually observed anywhere. Any account can pass an arbitrary `observedPrice` that beats `cbTripThresholdPct` and trip the breaker. Every downstream consumer guarded by `whenPriceSafe` reverts until `resetCircuitBreaker` (governance-only) runs.

This is documented as a "permissionless trip" but only the OBSERVATION of a deviation is meaningful — the contract has no way to verify the observation. An attacker can:
1. Trip the asset.
2. Force consumers (CDP `enterVault`, `mint`, liquidations, etc.) to revert.
3. Repeat each time governance resets.

**Impact**: Indefinite DoS of the price feed at the cost of one tx + monitor for resets. SOL-Defi-Oracle-11 (oracle reverts cause DoS), SOL-AM-FrA-3 analog (block legitimate txs with negligible-cost griefs).

**Recommendation**: Either (a) require the call to also pass a fresh UV3 read that the function re-verifies on-chain (so `observedPrice` must be UV3-actual), or (b) tighten access to `onlyOwnerOrGovernance` and accept the trip-latency penalty.

---

### 3. TWAP window has no minimum floor (Major)

**Location**: `_validateSource` (lines 471–478) and `OracleSource.twapSecs` (line 56).

**Code**:
```solidity
function _validateSource(bytes32 asset, OracleSource calldata src) internal pure {
    if (address(src.uniswapPool) == address(0)) revert NoSourceConfigured(asset);
    if (src.twapSecs == 0) revert InvalidTwapWindow();
}
```

**Problem**: `twapSecs = 1` is accepted. A 1-second TWAP is functionally a spot read, which is exactly the SOL-AM-PMA-2 / SOL-Defi-Oracle-13 attack surface (DEX-spot oracles flash-loan manipulable). The hard cap `MAX_ORACLE_STALENESS_S = 3600` is enforced on the *fallback*, not on TWAP. The TWAP window has no `MIN_TWAP_SECS` constant.

**Impact**: A misconfiguration (or a malicious or rushed governance vote) silently introduces a flash-loan-manipulable price feed. Mitigation purely lives in `addAsset` / `editAsset` being owner-gated.

**Recommendation**: Add `MIN_TWAP_SECS` (industry default 300 s, conservative 1800 s) to `MembraneConstants` and enforce in `_validateSource`. Cite this constraint in the NatSpec on `OracleSource.twapSecs`.

---

### 4. `OracleSource.decimals` is one field for a two-token pool (Major / clarification)

**Location**: `OracleSource.decimals` (line 58), `_tickToPrice` (lines 393–408).

**Code**:
```solidity
function _tickToPrice(int24 tick, uint8 assetDecimals, bool inverted) internal pure returns (uint256) {
    ...
    uint256 scale = MembraneMath.DECIMAL_FRACTIONAL;
    if (assetDecimals < 18) {
        scale = scale * (10 ** (18 - uint256(assetDecimals)));
    } else if (assetDecimals > 18) {
        scale = scale / (10 ** (uint256(assetDecimals) - 18));
    }
    uint256 raw = MembraneMath.mulRatio(priceX192, scale, 1 << 192);
    if (inverted && raw > 0) {
        raw = MembraneMath.mulRatio(MembraneMath.DECIMAL_FRACTIONAL, MembraneMath.DECIMAL_FRACTIONAL, raw);
    }
    return raw;
}
```

**Problem**: A Uniswap V3 tick yields `sqrt(token1Amount/token0Amount)` in *raw* (decimal-aware) units. To convert to a `priceInQuote_per_baseUnit` with an 18-decimal output, the scaling factor must combine BOTH tokens' decimals: `10^(18 - baseDecimals + quoteDecimals)` (or the inverse if `uniswapInverted`). The current code uses a single `assetDecimals` parameter — there is no place to encode the *quote* token's decimals.

If the quote token is 18 decimals (e.g., WETH-paired pool), `assetDecimals` is unambiguous and the math reduces correctly. But for a USDC-paired pool (6-decimal quote), the resulting price is off by `10^12` and the protocol consumes wildly wrong numbers.

**Impact**: Silently mispriced collateral whenever the V3 pool's quote token is not 18 decimals. Critical if such a pool is whitelisted; benign if all pools quote in 18-decimal tokens.

**Recommendation**: Replace `uint8 decimals` with `uint8 baseDecimals; uint8 quoteDecimals` in `OracleSource`, and compute `scale = DECIMAL_FRACTIONAL * 10**(quoteDecimals - baseDecimals + 18)` (with sign handling). At minimum, document the invariant "the V3 pool's quote token MUST be 18 decimals" and reject configurations that violate it.

---

### 5. UV3 pool `observationCardinality` not validated at config time (Minor)

**Location**: `_readUniswap` (lines 366–391), `_validateSource` (lines 471–478).

**Problem**: A Uniswap V3 pool starts with `observationCardinality = 1`. Until someone calls `increaseObservationCardinalityNext` and enough time passes, `observe([twapSecs, 0])` will revert with `OLD` for any non-trivial window. The Oracle catches this with `try / catch` and falls through to the fallback tier — but the operator has no signal at *configuration time* that the pool is unusable.

**Impact**: A freshly-onboarded asset silently runs on the operator-fallback tier exclusively until cardinality grows. Acceptable in steady state but creates a manipulable-fallback-only window during onboarding.

**Recommendation**: In `_validateSource`, fetch `slot0()` and require `observationCardinality * pool.fee-tier-typical-block-time >= twapSecs` (or pre-flight an `observe([twapSecs, 0])` and revert on failure).

---

### 6. `_resolvePrice` reverts with `bytes32(0)` losing asset context (Minor)

**Location**: line 328: `revert PriceUnavailable(bytes32(0));`.

**Problem**: `_resolvePrice` is `pure` and intentionally storage-free, so it cannot read the asset id. The revert payload carries `bytes32(0)`, which is uninformative to callers / off-chain monitoring. Practically, `getPrice` reverts EARLIER in `whenPriceSafe` (with `PriceStale(asset, ...)`), so this branch is reachable only if a caller invokes `_resolvePrice` directly — currently no such caller exists.

**Impact**: Minor — observability only.

**Recommendation**: Hoist the resolver into a non-pure private function that knows the asset id, OR mark `_resolvePrice` and the dead-branch revert as `// unreachable in current callers` in NatSpec.

---

### 7. `getPrice` double-calls `_readUniswap` (Minor — gas)

**Location**: `getPrice` (lines 272–285) + `_enforcePriceSafe` (lines 335–354).

**Problem**: The `whenPriceSafe` modifier triggers `_enforcePriceSafe`, which calls `_readAllTiers` → `_readUniswap` (an external `pool.observe` STATICCALL). After modifier-pass, the function body calls `_readAllTiers` a second time, repeating the same `pool.observe` STATICCALL.

**Impact**: Roughly doubles the gas of `getPrice` reads on the consumer side. Not a vulnerability, but a hot-path waste — `CdpInternal`, `Auction`, `LiqQueue` all call `getPrice` regularly.

**Recommendation**: Refactor `getPrice` to call `_readAllTiers` once and pass both tuples through to a non-modifier-based safety check (`_priceSafetyCheck(uv3, fb)`).

---

### 8. First-time `setFallbackPrice` is unbounded (Minor)

**Location**: `setFallbackPrice` (lines 199–212).

**Problem**: When `prev.valid == false`, the deviation gate is skipped entirely. Governance can set any first-time price. Defense-in-depth (e.g., a sanity floor / ceiling) is absent.

**Impact**: Limited because the role is `onlyGovernance` (multisig). But a single compromised governance signer (with quorum) can publish e.g. `price = 1` for an asset whose true price is $50_000 and have it accepted.

**Recommendation**: Apply a sanity check against the UV3 TWAP if it is currently valid (`require(uv3.valid && dev(price, uv3.price) <= maxDeviationPct)` for first-time as well).

---

### 9. `isPriceSafe` returns `false` for both "unconfigured" and "stale" (Minor)

**Location**: `isPriceSafe` (lines 295–305).

**Problem**: Two distinct failure modes collapse into a single boolean. Callers cannot tell why a price is unsafe.

**Impact**: UX / observability. Off-chain monitoring conflates real staleness alerts with simple misconfiguration.

**Recommendation**: Add a companion view `priceUnsafeReason(asset) returns (uint8)` enumerating {OK, NotConfigured, NoTier, Disagree, CircuitBreaker}.

---

### 10. Auto-trip branch in `setFallbackPrice` is structurally unreachable (Informational)

**Location**: lines 207–210.

**Problem**: `setFallbackPrice` rejects updates with `dev > maxDeviationPct`. The auto-trip branch requires `dev > cbTripThresholdPct`. The constructor + `_applyConfigChange` enforce `cbTripThresholdPct >= maxDeviationPct`. Therefore the auto-trip condition `dev > cbTripThresholdPct >= maxDeviationPct` implies `dev > maxDeviationPct` which is rejected one line earlier — the auto-trip body is dead code.

This is debug-find #9 in `SKILL.md` and is documented as expected by the design.

**Recommendation**: Either remove the dead branch or document explicitly with `// UNREACHABLE: cbTripThresholdPct >= maxDeviationPct invariant`.

---

### 11. `_deviationPct(_, 0) == 0` silently no-ops some inputs (Informational)

**Location**: `_deviationPct` (lines 459–465).

**Problem**: `if (a == 0 || b == 0) return 0;` short-circuits both inputs. Callers that depend on a non-zero deviation when one side is zero will be silently misled. In particular, `tripCircuitBreaker(asset, 0)` returns dev=0 → `DeviationBelowTripThreshold` revert. So you cannot trip with a "the oracle returned zero" observation.

**Impact**: Combined with finding 2, a 0 observation cannot be used to grief — which is mildly defensive. But it also means the operator cannot trip on a "feed-died" event.

**Recommendation**: When `a != 0 && b == 0`, treat as `dev = type(uint256).max` (infinite deviation).

---

### 12. `setFallbackPrice` is `onlyGovernance` not `onlyOwnerOrGovernance` (Informational)

**Location**: line 199.

**Problem**: Owner cannot push a fallback. Only governance can. In the membrane two-role model owner is the operations multisig and governance is the slow-vote / treasury — for emergency fallback publication, the operations multisig is the more responsive party.

**Recommendation**: Move to `onlyOwnerOrGovernance` and document.

---

### 13. `isPriceSafe` ignores `_isConfigured(src)` (Informational)

**Location**: lines 295–305.

**Problem**: Unlike `_enforcePriceSafe`, `isPriceSafe` does not check `_isConfigured`. It returns `false` for unconfigured assets (which is also the "stale" return), but the contrast with the enforcement path is asymmetric. See finding 9 — these two are related UX gaps.

---

### 14. No event when `_readUniswap` swallows a `pool.observe` revert (Informational)

**Location**: `_readUniswap` (lines 388–390).

**Problem**: The `catch` block silently falls through. Off-chain monitoring loses signal when UV3 starts failing.

**Recommendation**: Emit an `event UniswapReadFailed(bytes32 asset)` in the catch.

---

## Positive observations

- **No `latestRoundData` / Chainlink integration** → SOL-Defi-Oracle-1, -2 (zero handling), -3 (heartbeat), -7 not applicable in the obvious way. The hard cap on `fallbackStalenessS` (1 hour) bounds the worst-case operator-fallback latency.
- **Three distinct deviation errors** (`FallbackPriceJumpTooLarge`, `DeviationBelowTripThreshold`, `OracleSourcesDisagree`) — exactly the right separation. Each path makes the failure mode unambiguous on-chain.
- **`_resolvePrice` is `pure`** — by construction it cannot read storage, so it cannot accidentally be made oracle-self-referential.
- **UV3 freshness-by-construction** — the explicit choice to skip a staleness check on the TWAP tier is correct (debug-find #10 in `SKILL.md`).
- **`_validateStaleness` and `_validateDeviation` enforce both lower and upper bounds**, including a zero rejection.
- **Two-role admin model (`onlyOwner` for assets, `onlyGovernance` for fallback)** is correctly enforced.
- **Tick-to-price math is a verbatim port of Uniswap V3's TickMath**, including the round-toward-negative-infinity adjustment on negative tick deltas.
- **The `cbTripThresholdPct >= maxDeviationPct` invariant is enforced at three sites** (constructor, both `_applyConfigChange` branches).

---
