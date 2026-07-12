#!/usr/bin/env bash
# Targeted mutation check for the ORACLE_ROUTE_HEALTH §4/§5 assertions.
# Each mutation breaks one security-critical line; the named test MUST fail
# (mutant KILLED). Far cheaper than a whole-file slither campaign under via_ir.
set -u
cd "$(dirname "$0")/.."
V3=contracts/lib/V3PoolSelector.sol
OR=contracts/Oracle.sol
cp "$V3" /tmp/V3.orig
cp "$OR" /tmp/Oracle.orig

apply () { # file find repl
  python3 - "$1" "$2" "$3" <<'PY'
import sys
f,find,repl=sys.argv[1],sys.argv[2],sys.argv[3]
s=open(f).read()
assert find in s, "NOT FOUND: %r" % find
open(f,'w').write(s.replace(find,repl,1))
PY
}

run_mut () { # name file find repl test
  local name="$1" file="$2" find="$3" repl="$4" test="$5"
  cp /tmp/V3.orig "$V3"; cp /tmp/Oracle.orig "$OR"
  apply "$file" "$find" "$repl" || { echo "SETUP-FAIL $name"; return; }
  if forge test --match-test "$test" >/tmp/mt_$name.log 2>&1; then
    echo "SURVIVED  $name  (test '$test' still PASSED — missing assertion!)"
  else
    echo "KILLED    $name  (test '$test' failed as expected)"
  fi
}

echo "== targeted mutation campaign: route-health assertions =="
run_mut cardinality_min2max "$V3" \
  "observationCardinality < minCard" "observationCardinality > minCard" \
  test_MinCardinality_TakesMinAcrossHops
run_mut drop_splDelta_guard "$V3" \
  "if (splDelta == 0) return (price, 0, meanTick);" "if (false) return (price, 0, meanTick);" \
  test_EvalRoute_PriceValid_WhenLiquidityUnknown
run_mut canonical_neq2eq "$V3" \
  "if (canonical != pool) return false;" "if (canonical == pool) return false;" \
  test_IsCanonical_TrueWhenFactoryAgrees
run_mut orientation_swap "$V3" \
  "? IUniswapV3PoolMinimal(route.pools[0]).token1()" "? IUniswapV3PoolMinimal(route.pools[0]).token0()" \
  test_EvalRoute_PriceValid_WhenLiquidityUnknown
run_mut harmonic_shift "$V3" \
  "(uint256(secondsAgo) << 128) / uint256(splDelta)" "(uint256(secondsAgo) << 127) / uint256(splDelta)" \
  test_EvalRoute_HarmonicLiquidity_AtTickZero_EqualsL
run_mut floor_geq2leq "$OR" \
  "if (priced && usd >= floor) {" "if (priced && usd <= floor) {" \
  test_Floor_Enabled_AboveFloor_Survives

cp /tmp/V3.orig "$V3"; cp /tmp/Oracle.orig "$OR"
echo "== restored originals =="
