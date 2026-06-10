# TwalOracle.sol — Security Audit (Phase E)

**Auditor**: evm-defi-audit skill
**Date**: 2026-05-10
**Contract**: `/Users/EBmic/membrane-solidity/contracts/TwalOracle.sol` (355 lines)
**Architecture**: 48-slot per-asset circular buffer of `(timestamp, liquidity)` observations. 30-min bucket dedup. True time-weighted average (weighting upgrade vs. the spec's arithmetic mean).

---

## Executive summary

TwalOracle is small, single-purpose, and largely defensive. It is not directly money-flow-bearing — it exposes a `view` API consumed by other organs. The biggest exposure is downstream: writers are privileged and any compromised writer can poison the time-series. Within the contract itself, the buffer math is correct (head rotation, bucket dedup, time-weighted average) but two real findings exist:

1. **Stale-data "last reading" inclusion** (Major) — the most-recent observation gets full weight `now - lastTimestamp` regardless of how old it is. If no observation has been recorded for hours / days, the TWAL returned is just the stale `liquidity` value with no recency floor. Callers that treat the return as a live read are wrong.
2. **First-observation timing precision** (Minor) — for `count == 1` and a fresh write within the same bucket as the query, the function reports the single liquidity value with weight `now - ots`, which can be < 1 second. Returns the correct value but the "weight ≥ 1s" assumption some downstream usages may make is not enforced.

The dead `_applyConfigChange` (always-reverts) creates a tiny grief — owner can `requestConfigChange` and the slot can be left dangling forever — but cancellation is owner-controlled. Informational.

---

## Summary table

| # | Severity | Title | Category |
|---|----------|-------|----------|
| 1 | Major | `_twal` returns stale-only value with no minimum-recency floor | SOL-Defi-Oracle-3, -5 |
| 2 | Major | Trusted-writer time series is not on-chain-attested (poisoning trust) | SOL-Defi-Oracle-13 / SOL-AM-PMA-1 (out-of-contract) |
| 3 | Minor | No assertion that observation `ots <= nowTs` (writer clock-skew tolerated only by `continue`) | SOL-Basics-AL-1 |
| 4 | Minor | First-observation TWAL has under-resolution weight `now - ots` | SOL-Basics-Math-12 |
| 5 | Minor | `_applyConfigChange` always reverts; dangling pending slot griefable | UX |
| 6 | Minor | No `removeAsset` or `unregisterWriter` administrative path | Operational |
| 7 | Minor | Same-bucket dedup ignores writers' later, possibly higher-quality, observations | SOL-Basics-AL-1 |
| 8 | Informational | `latestObservation` does not check `assetRegistered` | UX |
| 9 | Informational | `observationAt` allows reads of zero-initialized slots when `count < BUFFER_CAP` | UX |
| 10 | Informational | `_twal` does not handle `cutoff == nowTs` separately | Edge |
| 11 | Informational | `LookbackOverflow` reverts instead of clamping to genesis | UX |

---

## Detailed findings

### 1. `_twal` returns stale-only value with no minimum-recency floor (Major)

**Location**: `_twal` (lines 300–343).

**Code**:
```solidity
for (uint256 i = 0; i < c; ++i) {
    uint256 idx = (h + BUFFER_CAP - i) % BUFFER_CAP;
    Observation storage o = _observations[asset][idx];
    uint256 ots = uint256(o.timestamp);
    if (ots >= nextTs) continue;
    uint256 startTs = ots < cutoff ? cutoff : ots;
    uint256 dt;
    unchecked { dt = nextTs - startTs; }
    if (dt > 0) {
        weightedSum += uint256(o.liquidity) * dt;
        totalWeight += dt;
    }
    if (ots <= cutoff) break;
    nextTs = ots;
}
if (totalWeight == 0) return 0;
return weightedSum / totalWeight;
```

**Problem**: The newest observation contributes weight `nowTs - latestObservation.timestamp`. If the writer has been offline for the entire `lookbackSeconds` window, the latest observation can be arbitrarily old yet still dominate the average. Example:
- An asset has one observation at `t = 100`, liquidity = 1_000.
- 30 days later (`nowTs = 100 + 30 days`), a consumer queries `getTimeWeightedAverageLiquidity(asset, 30 days)`.
- `cutoff = nowTs - 30 days = 100`.
- Loop: `nextTs = nowTs`, `idx` points to slot 0 with `ots = 100`. `startTs = max(100, 100) = 100`. `dt = nowTs - 100 = 30 days`. `totalWeight = 30 days`. Returns `1_000`.

There is no signal to the caller that this is one 30-day-old reading, not a 30-day average. Consumers using TWAL for borrow caps (`Collateral.maxBorrow = twal * factor`) would over-credit a dead market.

**Impact**: Downstream organs (Collateral, LtvDisco, Auction sizing) consume a stale liquidity value as fresh-by-API-contract. Risk depends on caller. Major because the consumer side has no clear way to detect staleness — the function returns a number, not a `(value, latestTimestamp)` tuple.

**Recommendation**: Add a maximum-stale-observation gate (e.g., revert if `nowTs - latestObservation.timestamp > maxStaleS`) and/or return a `(twal, latestTs, sampleCount)` triple so consumers can audit. Document the staleness assumption explicitly.

---

### 2. Trusted-writer time series is not on-chain-attested (Major / design)

**Location**: `recordObservation` (lines 198–235), per-writer permission check.

**Problem**: A writer passes any `uint256 liquidity` directly. There is no on-chain check that the value matches a Uniswap V3 pool's reported liquidity. The trust model is "writer reads UV3 off-chain, derives a single scalar, submits." A compromised or malicious writer poisons the buffer.

The contract NatSpec acknowledges this design choice (port plan §5 explicit). The skill checklist (SOL-Defi-Oracle-13, SOL-AM-PMA-1) flags reliance on AMM-derived oracles. Documented but the threat surface is in scope:

- A bonded writer with key compromise can write `liquidity = type(uint192).max` once per bucket per asset, dragging TWAL upward indefinitely (until 24 hours of buckets cycle out).
- Combined with finding 1 (no recency floor), a writer can fill the buffer with high liquidity, stop writing, and let consumers see the stale-but-high value forever.

**Impact**: Off-chain trust on the writer. Not directly exploitable from a flash loan because UV3 is not consulted on-chain. But writer-side compromise propagates.

**Recommendation**: Either (a) read UV3 pool liquidity on-chain inside `recordObservation` and reject any writer-supplied value that deviates beyond a tolerance, or (b) make the contract explicitly "untrusted-writer-safe" by adding per-sample deviation caps against the prior observation (e.g., reject `>X%` jump per bucket, with hard cap on total drift over a window). The current write path has no such guard.

---

### 3. No assertion that observation `ots <= nowTs` (Minor)

**Location**: lines 318–322 (the defensive `continue`).

**Problem**: A writer with clock skew submitting a future timestamp would be silently skipped via the `if (ots >= nextTs) continue` guard. But:
- The first iteration uses `nextTs = nowTs`, so a future-dated observation is skipped only for the most-recent slot.
- An older slot with a future timestamp would be skipped only if its `ots > nextTs` (which means the previous slot was newer than this older slot — out of order). The walk continues but `nextTs` is NOT updated when `continue` fires, so a corrupt observation can leave the walk's `nextTs` stuck at the pre-corruption value, double-counting that earlier slot's interval.

Concretely: slots in order `[A=10, B=20, C=15, D=5]` with cutoff=0 and now=25. Walk from head (D, then C, B, A):
- D ots=5, nextTs=25 → dt=20, totalWeight+=20.
- C ots=15. nextTs=5? No, `nextTs = ots` only updates at end of iteration. Wait — let me re-read.

Actually re-reading the loop: `nextTs` is updated to `ots` at the end of each successful iteration. For the bad-order case `D=5, C=15`, after D, nextTs=5. C has ots=15. `if (ots >= nextTs) continue` → 15 >= 5 → continue, skip. nextTs stays 5. Then B=20: 20 >= 5 → continue. Then A=10: 10 >= 5 → continue. The walk completes with only D contributing weight 20. **Total weight = 20, weightedSum = D.liq * 20, returns D.liq.**

This isn't a corruption, but a writer with clock-skew that wrote backward can cause large portions of the buffer to be skipped, returning an underweighted result.

**Impact**: Writer-side bug or adversarial clock-skew can drop most observations from the average. Minor because it's a writer trust issue (already accepted).

**Recommendation**: In `recordObservation`, require `nowTs > _observations[asset][head[asset]].timestamp` (strict monotone). The bucket-dedup check already enforces a 30-min gap so this is essentially free.

---

### 4. First-observation TWAL has under-resolution weight `now - ots` (Minor)

**Location**: lines 310, 325–328.

**Problem**: If the first-ever observation happens in the same block as the query (count=1, ots=nowTs), then `dt = nowTs - ots = 0`, `if (dt > 0)` branch skipped, totalWeight=0, returns 0. Correct, but exposes a 0-weight edge.

If query is one second later, dt=1, totalWeight=1, returns liquidity. A single-tick window with no other samples. The caller cannot tell this is "one sample, 1-second weight" vs. "48 samples averaged over 24h".

**Impact**: Same as finding 1 — under-resolution returns are indistinguishable from well-sampled returns.

**Recommendation**: Same as finding 1's recommendation (return a triple).

---

### 5. `_applyConfigChange` always reverts; dangling pending slot griefable (Minor)

**Location**: lines 350–354.

**Problem**: The override is `pure` and reverts unconditionally with `UnknownConfigField`. But `MembraneAccessControl.requestConfigChange` doesn't call `_applyConfigChange` — it only stores the request. So owner can `requestConfigChange("anything", anything)`, the slot fills, and `executeConfigChange` will revert. The pending slot stays until owner-cancel.

This is not exploitable (owner is trusted) and the slot doesn't block anything (no other timelock writes exist for this contract). But the API surface is misleading: the contract presents a timelock-write surface that does nothing.

**Recommendation**: Override `requestConfigChange` to revert immediately with a clear "TwalOracle has no timelocked fields" error.

---

### 6. No `removeAsset` or `unregisterAsset` path (Minor)

**Location**: `registerAsset` (lines 162–166).

**Problem**: Once an asset is registered, it cannot be unregistered. The `assetRegistered` flag is monotone-set. No clear deprecation path. For a contract intended to outlive individual assets, this is a small operational scar.

**Recommendation**: Add `unregisterAsset(bytes32 asset) external onlyOwner` that clears the flag and zeroes the ring.

---

### 7. Same-bucket dedup ignores later observations (Minor)

**Location**: lines 209–216.

**Problem**: First write inside a bucket wins. If liquidity at `t = 0` of a bucket is 100 and at `t = 1799` is 10_000, the dedup picks 100. Across many buckets the bias goes in either direction depending on timing.

**Impact**: Dedup is a documented spam guard. The biased early-bucket sample is acceptable for spam-resistance but can be timed against the protocol by an attacker who frontruns honest writers at bucket boundaries.

**Recommendation**: Bucket-MAX or bucket-AVERAGE update semantics would be more robust but add per-bucket state. Document the current "first-write-wins" choice with the security tradeoff.

---

### 8. `latestObservation` does not check `assetRegistered` (Informational)

**Location**: lines 285–289.

**Problem**: Returns `(0, 0)` for unregistered assets. Indistinguishable from "registered but never observed." See finding 9 in Oracle for the same UX gap.

---

### 9. `observationAt` allows reads of zero-initialized slots (Informational)

**Location**: lines 279–281.

**Problem**: When `count < BUFFER_CAP`, slots `[count, BUFFER_CAP)` are zero-initialized but `observationAt(asset, BUFFER_CAP-1)` returns `(0, 0)` without distinguishing "uninitialized" from "intentionally zero."

**Recommendation**: Document or revert when `index >= count`.

---

### 10. `_twal` does not handle `cutoff == nowTs` separately (Informational)

**Location**: lines 300–343.

**Problem**: `getTimeWeightedAverageLiquidity` enforces `lookbackSeconds != 0`. But via `queryTwal`, when `nowTs < DEFAULT_TWAL_WINDOW_S` the cutoff clamps to 0 — the window degenerates to "all history." Documented behavior; informational.

---

### 11. `LookbackOverflow` reverts instead of clamping to genesis (Informational)

**Location**: line 259.

**Problem**: For very early-life chain queries (theoretical), the contract reverts rather than treating "since genesis" gracefully. Not a practical concern.

---

## Positive observations

- **Bounded loop**: walk is hard-capped at `BUFFER_CAP = 48` iterations. No gas-DoS surface (SOL-Basics-AL-9 safe).
- **Bucket dedup is correct**: `floor(ts / SAMPLE_BUCKET_S)` comparison is the canonical idiom.
- **Storage-efficient ring**: `(uint64 timestamp, uint192 liquidity)` packs to one slot. `head` and `count` are separate mappings — clean.
- **Time-weighted average over arithmetic mean**: upgrades the Quint spec's `(sum / n)` to a true `Σ(L_i × dt_i) / Σ dt_i`, more robust under volatile flow.
- **Liquidity overflow guarded**: `liquidity > type(uint192).max` reverts explicitly with `LiquidityOverflow`. SOL-Basics-Math-7 covered.
- **`getTimeWeightedAverageLiquidity` is `view`** — no read-only-reentrancy concern from within this contract.
- **Two-role admin (`onlyOwner`) gates writer set + asset registry**. SOL-Basics-AC-2 satisfied.
- **Time-weighting math handles cutoff partially-overlapping observation correctly** via `startTs = ots < cutoff ? cutoff : ots`.
- **No external calls anywhere in the contract** — CEI/reentrancy concerns are vacuously satisfied.

---
