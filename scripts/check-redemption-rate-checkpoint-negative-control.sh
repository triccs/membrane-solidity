#!/usr/bin/env bash
# Defensive regression check for the bounded Registry checkpoint used by lender redemptions.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
OUTPUT="${1:-/private/tmp/redemption-rate-checkpoint-negative-control.log}"
SANDBOX="$(mktemp -d /private/tmp/membrane-rate-checkpoint-negative.XXXXXX)"
trap 'rm -rf "$SANDBOX"' EXIT INT TERM

cp -R "$ROOT/contracts" "$ROOT/test" "$ROOT/script" "$SANDBOX/"
ln -s "$ROOT/lib" "$SANDBOX/lib"
for file in foundry.toml remappings.txt foundry.lock; do
    [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"
done

python3 - "$SANDBOX/contracts/RedemptionEngine.sol" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
old = "uint256 public constant RATE_CHECKPOINT_GAS = 525_000;"
new = "uint256 public constant RATE_CHECKPOINT_GAS = 400_000;"
if source.count(old) != 1:
    raise SystemExit("checkpoint constant anchor drifted")
path.write_text(source.replace(old, new))
PY

set +e
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge test --offline --threads 1 \
        --match-path test/CarryRedemptionGasHarness.t.sol \
        --match-test 'test_(Gas_ScanFreeFirstMaturityCheckpointPersistentColdState|Regression_FirstMaturityCheckpointDoesNotRevertEngineRoute|Gas_MaximumMaturityCardinalityWithPhiExpiryFitsCheckpointFrame)' \
        -vv
) >"$OUTPUT" 2>&1
status=$?
set -e

[[ "$status" -ne 0 ]] || {
    printf 'ERROR: the 400k negative control unexpectedly passed.\n' >&2
    exit 1
}

for test_name in \
    test_Gas_ScanFreeFirstMaturityCheckpointPersistentColdState \
    test_Regression_FirstMaturityCheckpointDoesNotRevertEngineRoute \
    test_Gas_MaximumMaturityCardinalityWithPhiExpiryFitsCheckpointFrame
do
    grep -Fq "$test_name" "$OUTPUT" || {
        printf 'ERROR: expected failing detector missing: %s\n' "$test_name" >&2
        exit 1
    }
done
grep -Fq 'RateCheckpointFailed' "$OUTPUT" || {
    printf 'ERROR: lender-route failure signature missing.\n' >&2
    exit 1
}

printf 'PASS: 400k checkpoint frame is rejected by all three defensive detectors.\n'
printf 'Log: %s\n' "$OUTPUT"
