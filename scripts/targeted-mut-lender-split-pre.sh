#!/usr/bin/env bash
# Targeted L7 campaign for the pre-refactor lender split accounting.
#
# The canonical checkout is read-only for this runner. Every mutation is made
# inside a unique /private/tmp copy, one at a time, and only the lender split
# derivation-equivalence suite is run serially/offline. All fifteen mutants must
# compile and be killed by test failures or the runner exits non-zero.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CANONICAL_TARGET="$ROOT/contracts/vaults/LenderYieldAllocationLedger.sol"
TEST_PATH='test/LenderYieldAllocationDerivationEquivalence.t.sol'
SANDBOX="$(mktemp -d /private/tmp/membrane-lender-split-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/LenderSplitDerivationPre"
SANDBOX_TARGET="$SANDBOX/contracts/vaults/LenderYieldAllocationLedger.sol"
ORIGINAL_TARGET="$RESULT_DIR/LenderYieldAllocationLedger.original.sol"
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
        FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 \
            forge test --offline --threads 1 --match-path "$TEST_PATH" -vv
    ) >"$log" 2>&1
}

printf '== pre-refactor lender-split targeted mutation campaign ==\n'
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
        printf 'SETUP-FAIL %-42s %s\n' "$id" "$description"
        sed -n '1,4p' "$RESULT_DIR/logs/$id.setup.log" >&2
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical_unchanged
        return
    fi

    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || diff_status=$?
    if [[ "$diff_status" -ne 1 ]]; then
        printf 'SETUP-FAIL %-42s expected one non-empty diff (status=%s)\n' "$id" "$diff_status"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical_unchanged
        return
    fi

    if run_focused "$log"; then
        printf 'SURVIVED   %-42s %s\n' "$id" "$description"
        printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
        SURVIVED=$((SURVIVED + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-42s %s\n' "$id" "$description"
        grep -E '^\[FAIL:|Suite result: FAILED|Encountered [0-9]+ failing test' "$log" | head -n 4 || true
        printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"
        KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-42s %s (non-test failure; see %s)\n' "$id" "$description" "$log"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    fi
    assert_canonical_unchanged
}

run_mutant due_ratio_79 \
    'liability junior due uses 79%' \
    '        uint256 juniorDue = Math.mulDiv(totalDue, 80, 100);' \
    '        uint256 juniorDue = Math.mulDiv(totalDue, 79, 100);'

run_mutant due_complement_self \
    'liability senior due duplicates junior due' \
    '        uint256 seniorDue = totalDue - juniorDue;' \
    '        uint256 seniorDue = juniorDue;'

run_mutant fund_ratio_79 \
    'cumulative funding junior target uses 79%' \
    '        uint256 juniorTarget = Math.mulDiv(cumulative, 80, 100);' \
    '        uint256 juniorTarget = Math.mulDiv(cumulative, 79, 100);'

run_mutant fund_per_installment \
    'funding rounds each installment instead of the cumulative prefix' \
    '        uint256 juniorTarget = Math.mulDiv(cumulative, 80, 100);' \
    '        uint256 juniorTarget = facts.juniorFunded + Math.mulDiv(amountNative, 80, 100);'

run_mutant senior_target_installment \
    'senior target complements against the installment' \
    '        uint256 seniorTarget = cumulative - juniorTarget;' \
    '        uint256 seniorTarget = amountNative - juniorTarget;'

run_mutant junior_delta_absolute \
    'junior delta returns the absolute cumulative target' \
    '        preview.juniorDelta = juniorTarget - facts.juniorFunded;' \
    '        preview.juniorDelta = juniorTarget;'

run_mutant senior_delta_wrong_prefix \
    'senior delta subtracts the junior funded prefix' \
    '        preview.seniorDelta = seniorTarget - facts.seniorFunded;' \
    '        preview.seniorDelta = seniorTarget - facts.juniorFunded;'

run_mutant replay_cumulative_original_amount \
    'replay cumulative funding returns the original installment amount' \
    '            preview.cumulativeFundedAfter = priorLiability.fundedNative;' \
    '            preview.cumulativeFundedAfter = prior.amountNative;'

run_mutant replay_junior_current_original_delta \
    'replay current junior funding returns the original junior delta' \
    '            preview.juniorFundedAfter = priorLiability.juniorFunded;' \
    '            preview.juniorFundedAfter = prior.juniorDelta;'

run_mutant replay_senior_delta_swapped \
    'replay senior delta returns the original junior delta' \
    '            preview.seniorDelta = prior.seniorDelta;' \
    '            preview.seniorDelta = prior.juniorDelta;'

run_mutant liability_global_junior_uses_senior \
    'global junior due accumulates senior due' \
    '        totalJuniorDue += juniorDue;' \
    '        totalJuniorDue += seniorDue;'

run_mutant fund_global_total_adds_prefix \
    'global funded total adds the cumulative liability prefix' \
    '        totalFundedNative += amountNative;' \
    '        totalFundedNative += preview.cumulativeFundedAfter;'

run_mutant fund_global_junior_uses_senior \
    'global junior funded accumulates the senior delta' \
    '        totalJuniorFunded += preview.juniorDelta;' \
    '        totalJuniorFunded += preview.seniorDelta;'

run_mutant liability_funded_last_installment \
    'liability funded amount stores only the last installment' \
    '        facts.fundedNative = preview.cumulativeFundedAfter;' \
    '        facts.fundedNative = amountNative;'

run_mutant overfund_rejects_exact_fill \
    'overfund guard rejects an exact fill' \
    '        if (amountNative > outstanding) revert Overfunding(amountNative, outstanding);' \
    '        if (amountNative >= outstanding) revert Overfunding(amountNative, outstanding);'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical_unchanged

printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\n' "$KILLED" "$SURVIVED" "$ERRORS"
printf 'evidence: %s\n' "$RESULT_DIR"

if [[ "$KILLED" -ne 15 || "$SURVIVED" -ne 0 || "$ERRORS" -ne 0 ]]; then
    exit 1
fi
