#!/usr/bin/env bash
# Targeted mutation campaign: CapController -- the CDT-side LP cap that the
# Transmuter.enterVault gate (TM27/TM28) reads. Control law (activation gate,
# level/derivative terms, weekly rail, monotone ratchet, MAX_TIME_ELAPSED),
# TWAP ring math, and the external-ratio input.
#
# Model: scripts/targeted-mut-w3.sh inside the sparse compile sandbox of
# scripts/mut-sandbox-lib.sh. No prior CapController campaign exists.
# Report: docs/MUT2-MONEY-PATHS-REPORT.md
set -u
cd "$(dirname "$0")/.."
source scripts/mut-sandbox-lib.sh
export FOUNDRY_INVARIANT_RUNS="${FOUNDRY_INVARIANT_RUNS:-32}"
export FOUNDRY_INVARIANT_DEPTH="${FOUNDRY_INVARIANT_DEPTH:-25}"

CC=contracts/CapController.sol
BK="$(mktemp -d)"; cp "$CC" "$BK/CC.orig"
restore () { cp "$BK/CC.orig" "$CC"; git diff --quiet -- "$CC" || { echo "RESTORE FAILED $CC"; exit 2; }; }
trap 'restore; rm -rf "$SBX"' EXIT

sbx_init cc test/CapController.t.sol test/invariants/CapControllerInvariants.t.sol test/CapControllerKill.t.sol

baseline

echo "===== CapController.updateOnSwap / _writeObservation ====="
run_mut CC01_ext_ratio         "$CC" 'uint256 externalRatio = (externalAmt * DECIMAL_FRACTIONAL) / totalCdtSupply;' 'uint256 externalRatio = (cdtInTransmuter * DECIMAL_FRACTIONAL) / totalCdtSupply;'
run_mut CC02_bucket_dedup      "$CC" '                == uint256(nowTs) / UPDATE_INTERVAL_MIN) {' '                == uint256(nowTs) / UPDATE_INTERVAL_MIN && false) {'
run_mut CC03_cum_elapsed       "$CC" 'uint256 extRatioDelta = externalRatio * elapsed;' 'uint256 extRatioDelta = externalRatio;'
run_mut CC04_prev_ts_capture   "$CC" '        _evaluateControlLaw(nowTs, prevUpdateTs);' '        _evaluateControlLaw(nowTs, lastUpdateTimestamp);'

echo "===== CapController._evaluateControlLaw ====="
run_mut CC05_min_age           "$CC" 'if (uint256(nowTs) < deployTimestamp + MIN_PROTOCOL_AGE) return;' 'if (uint256(nowTs) < deployTimestamp) return;'
run_mut CC06_baseline_slots    "$CC" 'if (count < _windowSlots(BASELINE_WINDOW)) return;' 'if (count < _windowSlots(FAST_WINDOW)) return;'
run_mut CC07_min_threshold     "$CC" 'if (baselineTWAP < MIN_EXTERNAL_THRESHOLD) return;' 'if (baselineTWAP < 0) return;'
run_mut CC08_gap_dir           "$CC" 'uint256 gap = target > cap ? target - cap : 0;' 'uint256 gap = target;'
run_mut CC09_deriv_only_up     "$CC" 'uint256 derivTerm = fastTWAP > baselineTWAP' 'uint256 derivTerm = fastTWAP < baselineTWAP'
run_mut CC10_elapsed_clamp     "$CC" 'if (elapsed > MAX_TIME_ELAPSED) elapsed = MAX_TIME_ELAPSED;' '// (mutant) clamp dropped'
run_mut CC11_weekly_rail       "$CC" 'if (capDelta > weeklyLimit) capDelta = weeklyLimit;' '// (mutant) weekly rail dropped'
run_mut CC12_year_div          "$CC" 'uint256 capDelta = (rateOfChange * elapsed) / SECONDS_PER_YEAR;' 'uint256 capDelta = (rateOfChange * elapsed) / SECONDS_PER_WEEK;'
run_mut CC13_cap_ceiling       "$CC" 'if (newCap > DECIMAL_FRACTIONAL) newCap = DECIMAL_FRACTIONAL;' '// (mutant) ceiling dropped'

echo "===== CapController._twap ====="
run_mut CC14_twap_div          "$CC" 'return cumDiff / totalElapsed;' 'return cumDiff / (totalElapsed + 1);'
run_mut CC15_twap_tail         "$CC" 'uint256 tailIdx = (head + RING_SIZE - (n - 1)) % RING_SIZE;' 'uint256 tailIdx = (head + RING_SIZE - n) % RING_SIZE;'
run_mut CC16_twap_count_clamp  "$CC" '        if (n > count) n = count;
        if (n == 0) return 0;' '        if (n == 0) return 0;'

restore
echo "================================================================"
echo "CapController: KILLED=$KILLS  SURVIVED=$SURV  SETUP/COMPILE-FAIL=$SETUPF"
