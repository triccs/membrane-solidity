#!/usr/bin/env bash
# Targeted L7 campaign for the E1 live-exposure derivation getters.
#
# The canonical checkout is read-only for this runner. Every mutation is made
# inside a unique /private/tmp copy, one at a time, and the focused
# PositionCarryExposure suites are run serially/offline. All fifteen mutants must
# be killed or the runner exits non-zero.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CANONICAL_TARGET="$ROOT/contracts/vaults/PositionCarryExposureLedger.sol"
TEST_GLOB='test/PositionCarryExposure*.t.sol'
SANDBOX="$(mktemp -d /private/tmp/membrane-e1-live-derivation.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/E1LiveDerivation"
SANDBOX_TARGET="$SANDBOX/contracts/vaults/PositionCarryExposureLedger.sol"
ORIGINAL_TARGET="$RESULT_DIR/PositionCarryExposureLedger.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"

mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs"

hash_file() {
    shasum -a 256 "$1" | awk '{print $1}'
}

CANONICAL_HASH="$(hash_file "$CANONICAL_TARGET")"

assert_canonical_unchanged() {
    local current_hash
    current_hash="$(hash_file "$CANONICAL_TARGET")"
    if [[ "$current_hash" != "$CANONICAL_HASH" ]]; then
        printf 'ERROR: canonical target changed during the campaign; aborting.\n' >&2
        printf '  expected: %s\n  current:  %s\n' "$CANONICAL_HASH" "$current_hash" >&2
        exit 3
    fi
}

cleanup() {
    if [[ -f "$ORIGINAL_TARGET" && -d "$(dirname "$SANDBOX_TARGET")" ]]; then
        cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    fi
    if [[ -f "$CANONICAL_TARGET" ]]; then
        local current_hash
        current_hash="$(hash_file "$CANONICAL_TARGET")"
        if [[ "$current_hash" != "$CANONICAL_HASH" ]]; then
            printf 'ERROR: canonical target hash changed while runner was active.\n' >&2
        fi
    fi
}
trap cleanup EXIT INT TERM

if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active; retry after it exits.\n' >&2
        exit 3
    fi
fi

for dir in contracts test lib script; do
    if [[ ! -d "$ROOT/$dir" ]]; then
        printf 'ERROR: required project directory missing: %s\n' "$ROOT/$dir" >&2
        exit 3
    fi
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do
    if [[ -f "$ROOT/$file" ]]; then
        cp "$ROOT/$file" "$SANDBOX/$file"
    fi
done

cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
if [[ "$(hash_file "$ORIGINAL_TARGET")" != "$CANONICAL_HASH" ]]; then
    printf 'ERROR: sandbox target differs from canonical source immediately after copy.\n' >&2
    exit 3
fi

apply_exactly_once() {
    local file="$1" find="$2" replacement="$3"
    python3 - "$file" "$find" "$replacement" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
find = sys.argv[2]
replacement = sys.argv[3]
source = path.read_text()
count = source.count(find)
if count != 1:
    raise SystemExit(f"anchor count for {find!r}: expected 1, got {count}")
path.write_text(source.replace(find, replacement, 1))
PY
}

run_focused() {
    local log="$1"
    (
        cd "$SANDBOX"
        FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_GLOB" -vv
    ) >"$log" 2>&1
}

printf '== E1 live-derivation targeted mutation campaign ==\n'
printf 'canonical: %s\n' "$CANONICAL_TARGET"
printf 'sandbox:   %s\n' "$SANDBOX"
printf 'source sha256: %s\n' "$CANONICAL_HASH"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
if ! run_focused "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: focused suite is not green; see %s\n' "$BASELINE_LOG" >&2
    exit 2
fi
printf 'BASELINE-PASS  '
grep -E '^(Ran |Suite result:)' "$BASELINE_LOG" | tail -n 3 || true
assert_canonical_unchanged

printf 'id\tstatus\tmutation\n' >"$SUMMARY"
KILLED=0
SURVIVED=0
ERRORS=0

run_mutant() {
    local id="$1" description="$2" find="$3" replacement="$4"
    local log="$RESULT_DIR/logs/$id.log"
    local diff_file="$RESULT_DIR/diffs/$id.diff"
    local diff_status=0

    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exactly_once "$SANDBOX_TARGET" "$find" "$replacement" >"$RESULT_DIR/logs/$id.setup.log" 2>&1; then
        printf 'SETUP-FAIL %-34s %s\n' "$id" "$description"
        sed -n '1,4p' "$RESULT_DIR/logs/$id.setup.log" >&2
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical_unchanged
        return
    fi

    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || diff_status=$?
    if [[ "$diff_status" -ne 1 ]]; then
        printf 'SETUP-FAIL %-34s expected one non-empty diff (status=%s)\n' "$id" "$diff_status"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical_unchanged
        return
    fi

    if run_focused "$log"; then
        printf 'SURVIVED   %-34s %s\n' "$id" "$description"
        printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
        SURVIVED=$((SURVIVED + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-34s %s\n' "$id" "$description"
        grep -E '^\[FAIL:|Suite result: FAILED|Encountered [0-9]+ failing test' "$log" | head -n 4 || true
        printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"
        KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-34s %s (non-test failure; see %s)\n' "$id" "$description" "$log"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    fi
    assert_canonical_unchanged
}

run_mutant increment_sub_to_add \
    'increment live = original + retired' \
    '        liveExposure = facts.originalExposure - facts.retiredExposure;' \
    '        liveExposure = facts.originalExposure + facts.retiredExposure;'

run_mutant increment_original_only \
    'increment live = original only' \
    '        liveExposure = facts.originalExposure - facts.retiredExposure;' \
    '        liveExposure = facts.originalExposure;'

run_mutant position_vault_sub_to_add \
    'position-vault live = original + retired' \
    $'        amount =\n            originalByPositionVault[positionId][sourceVault] - retiredByPositionVault[positionId][sourceVault];' \
    $'        amount =\n            originalByPositionVault[positionId][sourceVault] + retiredByPositionVault[positionId][sourceVault];'

run_mutant position_vault_original_only \
    'position-vault live = original only' \
    $'        amount =\n            originalByPositionVault[positionId][sourceVault] - retiredByPositionVault[positionId][sourceVault];' \
    '        amount = originalByPositionVault[positionId][sourceVault];'

run_mutant position_sub_to_add \
    'position live = original + retired' \
    '        amount = originalByPosition[positionId] - retiredByPosition[positionId];' \
    '        amount = originalByPosition[positionId] + retiredByPosition[positionId];'

run_mutant position_original_only \
    'position live = original only' \
    '        amount = originalByPosition[positionId] - retiredByPosition[positionId];' \
    '        amount = originalByPosition[positionId];'

run_mutant vault_sub_to_add \
    'vault live = original + retired' \
    '        amount = originalByVault[sourceVault] - retiredByVault[sourceVault];' \
    '        amount = originalByVault[sourceVault] + retiredByVault[sourceVault];'

run_mutant vault_original_only \
    'vault live = original only' \
    '        amount = originalByVault[sourceVault] - retiredByVault[sourceVault];' \
    '        amount = originalByVault[sourceVault];'

run_mutant total_sub_to_add \
    'total live = original + retired' \
    '        return totalOriginalExposure - totalRetiredExposure;' \
    '        return totalOriginalExposure + totalRetiredExposure;'

run_mutant total_original_only \
    'total live = original only' \
    '        return totalOriginalExposure - totalRetiredExposure;' \
    '        return totalOriginalExposure;'

run_mutant increment_conservation_zero \
    'increment conservation returns a self-consistent zero tuple' \
    '        values = _conservation(facts.originalExposure, facts.retiredExposure);' \
    '        values = _conservation(0, 0);'

run_mutant position_vault_conservation_zero \
    'position-vault conservation returns a self-consistent zero tuple' \
    $'        values = _conservation(\n            originalByPositionVault[positionId][sourceVault], retiredByPositionVault[positionId][sourceVault]\n        );' \
    '        values = _conservation(0, 0);'

run_mutant position_conservation_zero \
    'position conservation returns a self-consistent zero tuple' \
    '        values = _conservation(originalByPosition[positionId], retiredByPosition[positionId]);' \
    '        values = _conservation(0, 0);'

run_mutant vault_conservation_zero \
    'vault conservation returns a self-consistent zero tuple' \
    '        values = _conservation(originalByVault[sourceVault], retiredByVault[sourceVault]);' \
    '        values = _conservation(0, 0);'

run_mutant global_conservation_zero \
    'global conservation returns a self-consistent zero tuple' \
    '        values = _conservation(totalOriginalExposure, totalRetiredExposure);' \
    '        values = _conservation(0, 0);'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical_unchanged

printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\n' "$KILLED" "$SURVIVED" "$ERRORS"
printf 'evidence: %s\n' "$RESULT_DIR"

if [[ "$KILLED" -ne 15 || "$SURVIVED" -ne 0 || "$ERRORS" -ne 0 ]]; then
    exit 1
fi
