#!/usr/bin/env bash
# Targeted mutation campaign: Oracle PRICE PATH -- getPrice tier selection,
# route-median normalization + anchor, _enforcePriceSafe / isPriceSafe,
# circuit breaker trip, TWAP tick math, freshness / deviation helpers.
# Hand-picked semantic mutants on the load-bearing lines only.
#
# Model: scripts/targeted-mut-w3.sh inside the sparse compile sandbox of
# scripts/mut-sandbox-lib.sh. NOT re-mutated (already covered by
# scripts/targeted-mut-routehealth.sh): V3PoolSelector cardinality /
# splDelta / canonical / orientation / harmonic, and the Oracle
# `priced && usd >= floor` survivor gate.
#
# Kill criterion: KILLED iff the suite goes RED. Report: docs/MUT2-MONEY-PATHS-REPORT.md
set -u
cd "$(dirname "$0")/.."
source scripts/mut-sandbox-lib.sh

OR=contracts/Oracle.sol
BK="$(mktemp -d)"; cp "$OR" "$BK/OR.orig"
restore () { cp "$BK/OR.orig" "$OR"; git diff --quiet -- "$OR" || { echo "RESTORE FAILED $OR"; exit 2; }; }
trap 'restore; rm -rf "$SBX"' EXIT

sbx_init or test/Oracle.t.sol test/Stream1/MedianTwap.t.sol test/Stream1/RouteHealth.t.sol \
  test/Stream1/RouteVoting.t.sol test/Stream1/UnifiedPricePath.t.sol test/Oracle4626Adapter.t.sol \
  test/OracleMoneyPathKill.t.sol

baseline

echo "===== Oracle.getPrice tier selection ====="
run_mut OR01_cb_gate           "$OR" '        if (circuitBreaker[asset]) revert CircuitBreakerTripped(asset);

        // [STEP GP-0.5' '        if (false) revert CircuitBreakerTripped(asset);

        // [STEP GP-0.5'
run_mut OR02_adapter_ok        "$OR" 'if (!aok) revert PriceUnavailable(asset);' 'if (false) revert PriceUnavailable(asset);'
run_mut OR03_anchor_band_get   "$OR" '                if (anchor == 0 || _deviationPct(m, anchor) <= maxDeviationPct) {
                    return (m, block.timestamp);' '                if (true) {
                    return (m, block.timestamp);'
run_mut OR04_usdpar_cap        "$OR" 'if (src.isUsdPar && resolved > MembraneMath.DECIMAL_FRACTIONAL) {' 'if (src.isUsdPar && resolved < MembraneMath.DECIMAL_FRACTIONAL) {'
run_mut OR05_get_enforce_safe  "$OR" '            _enforcePriceSafe(asset);
            (PriceTuple memory uv3, PriceTuple memory fb) = _readAllTiers(asset);
            uint256 resolved' '            (PriceTuple memory uv3, PriceTuple memory fb) = _readAllTiers(asset);
            uint256 resolved'

echo "===== Oracle._resolvePrice / _enforcePriceSafe / isPriceSafe ====="
run_mut OR06_resolve_fb_fresh  "$OR" 'if (fb.valid && _isFresh(fb.updatedAt, nowTs, fallbackStaleness)) {' 'if (fb.valid) {'
run_mut OR07_resolve_order     "$OR" '        if (uv3.valid) {
            return uv3.price;
        }
        if (fb.valid' '        if (uv3.valid && !fb.valid) {
            return uv3.price;
        }
        if (fb.valid'
run_mut OR08_enf_disagree_ror  "$OR" '            if (dev > maxDeviationPct) {
                revert OracleSourcesDisagree(asset, dev, maxDeviationPct);' '            if (dev > maxDeviationPct * 2) {
                revert OracleSourcesDisagree(asset, dev, maxDeviationPct);'
run_mut OR09_enf_stale_lor     "$OR" '        if (!uv3.valid && !fbUsable) {
            // UV3 down' '        if (!uv3.valid && fbUsable) {
            // UV3 down'
run_mut OR10_enf_cb            "$OR" '    function _enforcePriceSafe(bytes32 asset) internal view {
        if (circuitBreaker[asset]) revert CircuitBreakerTripped(asset);' '    function _enforcePriceSafe(bytes32 asset) internal view {
        if (false) revert CircuitBreakerTripped(asset);'
run_mut OR11_safe_cb           "$OR" '    function isPriceSafe(bytes32 asset) external view returns (bool) {
        if (circuitBreaker[asset]) return false;' '    function isPriceSafe(bytes32 asset) external view returns (bool) {
        if (false) return false;'
run_mut OR12_safe_disagree     "$OR" '            if (dev > maxDeviationPct) return false;' '            if (dev > maxDeviationPct * 2) return false;'
run_mut OR13_safe_anchor       "$OR" '                if (anchor == 0 || _deviationPct(m, anchor) <= maxDeviationPct) {
                    return true;' '                if (true) {
                    return true;'
run_mut OR14_safe_adapter      "$OR" '            (, bool aok) = IOracleSource(adapter).readPrice(asset);
            return aok;' '            (, bool aok) = IOracleSource(adapter).readPrice(asset);
            return aok || true;'

echo "===== Oracle.tripCircuitBreaker ====="
run_mut OR15_trip_threshold    "$OR" 'if (dev <= cbTripThresholdPct) {' 'if (dev < cbTripThresholdPct / 2) {'
run_mut OR16_trip_needs_uv3    "$OR" 'if (!uv3.valid) revert NoUniswapObservation(asset);' 'if (false) revert NoUniswapObservation(asset);'

echo "===== Oracle helpers: _isFresh / _deviationPct / _readUniswap / _tickToPrice ====="
run_mut OR17_fresh_ror         "$OR" 'return (nowTs - updatedAt) <= staleness;' 'return (nowTs - updatedAt) <= staleness * 2;'
run_mut OR18_fresh_zero        "$OR" 'if (updatedAt == 0) return false;' 'if (false) return false;'
run_mut OR19_dev_denominator   "$OR" 'return MembraneMath.mulRatio(hi - lo, MembraneMath.DECIMAL_FRACTIONAL, lo);' 'return MembraneMath.mulRatio(hi - lo, MembraneMath.DECIMAL_FRACTIONAL, hi);'
run_mut OR20_twap_floor_round  "$OR" '            if (delta < 0 && (delta % int56(int32(src.twapSecs)) != 0)) {
                meanTick--;' '            if (delta < 0 && (delta % int56(int32(src.twapSecs)) != 0)) {
                meanTick++;'
run_mut OR21_twap_delta_order  "$OR" 'int56 delta = tickCumulatives[1] - tickCumulatives[0];' 'int56 delta = tickCumulatives[0] - tickCumulatives[1];'
run_mut OR22_tick_decimals     "$OR" 'scale = scale * (10 ** (18 - uint256(assetDecimals)));' 'scale = scale / (10 ** (18 - uint256(assetDecimals)));'
run_mut OR23_tick_invert       "$OR" '        if (inverted && raw > 0) {' '        if (!inverted && raw > 0) {'

echo "===== Oracle route median: _normalizedRoutePrice / _medianOf / commitMedianPrice anchor ====="
run_mut OR24_norm_mul          "$OR" '            return MembraneMath.mulRatio(rawPrice, p, MembraneMath.DECIMAL_FRACTIONAL);
        } catch {
            return rawPrice; // unpriceable' '            return rawPrice;
        } catch {
            return rawPrice; // unpriceable'
run_mut OR25_norm_endogenous   "$OR" 'if (_routeSets[tqAsset].count != 0) return rawPrice; // must be exogenous' '// (mutant) exogenous check dropped'
run_mut OR26_median_even       "$OR" 'return (arr[n / 2 - 1] + arr[n / 2]) / 2;' 'return arr[n / 2];'
run_mut OR27_median_sort       "$OR" 'while (j > 0 && arr[j - 1] > v) {' 'while (j > 0 && arr[j - 1] < v) {'
run_mut OR28_anchor_step       "$OR" 'newAnchor = med > prev ? prev + maxStep : (prev > maxStep ? prev - maxStep : 0);' 'newAnchor = med;'
run_mut OR29_anchor_interval   "$OR" '} else if (block.timestamp >= uint256(lastGoodMedianAt[asset]) + ANCHOR_UPDATE_INTERVAL) {' '} else if (true) {'
run_mut OR30_scan_broken_twap  "$OR" 'if (e.price18 == 0) continue; // broken TWAP' '// (mutant) broken-TWAP skip dropped'

restore
echo "================================================================"
echo "Oracle: KILLED=$KILLS  SURVIVED=$SURV  SETUP/COMPILE-FAIL=$SETUPF"
