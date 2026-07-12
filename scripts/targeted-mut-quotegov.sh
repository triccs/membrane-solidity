#!/usr/bin/env bash
# Targeted mutation check for the §14 quote-governance resolution thresholds.
set -u
cd "$(dirname "$0")/.."
F=contracts/LtvDisco.sol
cp "$F" /tmp/LtvDisco.orig

apply () { python3 - "$1" "$2" "$3" <<'PY'
import sys
f,find,repl=sys.argv[1],sys.argv[2],sys.argv[3]
s=open(f).read(); assert find in s, "NOT FOUND: %r"%find
open(f,'w').write(s.replace(find,repl,1))
PY
}
run_mut () { # name find repl test
  cp /tmp/LtvDisco.orig "$F"
  apply "$F" "$2" "$3" || { echo "SETUP-FAIL $1"; return; }
  if forge test --match-test "$4" >/tmp/mq_$1.log 2>&1; then
    echo "SURVIVED  $1  ('$4' still passed)"
  else
    echo "KILLED    $1  ('$4' failed as expected)"
  fi
}

echo "== §14 quote-governance mutation campaign =="
run_mut veto_geq2gt \
  "bool vetoed = w.vetoTotal * QUOTE_BPS >= QUOTE_VETO_BPS * w.quorumBase;" \
  "bool vetoed = w.vetoTotal * QUOTE_BPS > QUOTE_VETO_BPS * w.quorumBase;" \
  test_Veto_AtTenPct_RejectsEarly_AllowedQuotesUnchanged
run_mut switch_geq2gt \
  "} else if (w.switchTotal * QUOTE_BPS >= QUOTE_PASS_BPS * w.quorumBase) {" \
  "} else if (w.switchTotal * QUOTE_BPS > QUOTE_PASS_BPS * w.quorumBase) {" \
  test_Switch_AtThirtyThreePct_BecomesSoleQuote
run_mut add_geq2gt \
  "} else if (w.addTotal * QUOTE_BPS >= QUOTE_PASS_BPS * w.quorumBase) {" \
  "} else if (w.addTotal * QUOTE_BPS > QUOTE_PASS_BPS * w.quorumBase) {" \
  test_Add_AtThirtyThreePct_Coexists
run_mut revote_tally \
  "w.addTotal = w.addTotal - v.add + addW;" \
  "w.addTotal = w.addTotal + addW;" \
  test_ReVote_ReplacesWeight_NotAccumulates

cp /tmp/LtvDisco.orig "$F"
echo "== restored =="
