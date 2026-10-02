#!/usr/bin/env bash
# Targeted L7 campaign for the post-refactor lender split derivations.
#
# The canonical checkout is read-only for this runner. Every mutation is made
# inside a unique /private/tmp copy, one at a time, and only the lender split
# derivation-equivalence suite is run serially/offline. All nineteen mutants
# must compile and be killed by test failures or the runner exits non-zero.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CANONICAL_TARGET="$ROOT/contracts/vaults/LenderYieldAllocationLedger.sol"
TEST_PATH='test/LenderYieldAllocationDerivationEquivalence.t.sol'
SANDBOX="$(mktemp -d /private/tmp/membrane-lender-split-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/LenderSplitDerivationPost"
SANDBOX_TARGET="$SANDBOX/contracts/vaults/LenderYieldAllocationLedger.sol"
ORIGINAL_TARGET="$RESULT_DIR/LenderYieldAllocationLedger.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"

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

assert_no_compiler_active() {
    if ! command -v pgrep >/dev/null 2>&1; then
        return
    fi
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active; refusing a concurrent run.\n' >&2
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

assert_no_compiler_active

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
    assert_no_compiler_active
    (
        cd "$SANDBOX"
        FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 \
            forge test --offline --threads 1 --match-path "$TEST_PATH" -vv
    ) >"$log" 2>&1
}

printf '== post-refactor lender-split targeted mutation campaign ==\n'
printf 'canonical: %s\n' "$CANONICAL_TARGET"
printf 'sandbox:   %s\n' "$SANDBOX"
printf 'source sha256: %s\n' "$CANONICAL_HASH"
printf 'canonical=%s\nsandbox=%s\nsource_sha256=%s\n' "$CANONICAL_TARGET" "$SANDBOX" "$CANONICAL_HASH" >"$META"
printf '%s\n' 'command=FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path test/LenderYieldAllocationDerivationEquivalence.t.sol -vv' >>"$META"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
assert_canonical_unchanged
if ! run_focused "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: focused suite is not green; see %s\n' "$BASELINE_LOG" >&2
    exit 2
fi
if ! grep -Eq 'Suite result: ok\. 10 passed; 0 failed; 0 skipped' "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: expected exactly 10 passed, 0 failed, 0 skipped; see %s\n' "$BASELINE_LOG" >&2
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

    assert_canonical_unchanged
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

run_mutant liability_due_ratio_79 \
    'liability rich view derives junior due at 79%' \
    '        (uint256 juniorDue, uint256 seniorDue) = _split(facts.totalDue);' \
    $'        uint256 juniorDue = Math.mulDiv(facts.totalDue, 79, 100);\n        uint256 seniorDue = facts.totalDue - juniorDue;'

run_mutant liability_due_wrong_complement \
    'liability rich view duplicates junior due as senior due' \
    '        (uint256 juniorDue, uint256 seniorDue) = _split(facts.totalDue);' \
    $'        uint256 juniorDue = Math.mulDiv(facts.totalDue, 80, 100);\n        uint256 seniorDue = juniorDue;'

run_mutant liability_funded_wrong_prefix \
    'liability rich view derives funded split from total due' \
    '        (uint256 juniorFunded, uint256 seniorFunded) = _split(facts.fundedNative);' \
    '        (uint256 juniorFunded, uint256 seniorFunded) = _split(facts.totalDue);'

run_mutant split_seam_ratio_79 \
    'shared production split seam uses 79%' \
    '        junior = Math.mulDiv(amount, 80, 100);' \
    '        junior = Math.mulDiv(amount, 79, 100);'

run_mutant funding_previous_prefix_omitted \
    'funding record derives historical delta from zero prefix' \
    '        uint256 previous = facts.cumulativeFundedAfter - facts.amountNative;' \
    '        uint256 previous = 0;'

run_mutant funding_per_installment_split \
    'funding record rounds each installment independently' \
    '        juniorDelta = juniorAfter - juniorBefore;' \
    '        juniorDelta = Math.mulDiv(facts.amountNative, 80, 100);'

run_mutant replay_current_prefix_as_delta \
    'replay returns current cumulative split as the historical delta' \
    $'            preview.juniorDelta = juniorDelta;\n            preview.seniorDelta = seniorDelta;' \
    $'            preview.juniorDelta = juniorFunded;\n            preview.seniorDelta = seniorFunded;'

run_mutant senior_due_addition \
    'senior due global getter adds retained junior aggregate' \
    '        return totalLiabilityNative - totalJuniorDue;' \
    '        return totalLiabilityNative + totalJuniorDue;'

run_mutant senior_due_reversal \
    'senior due global getter reverses complement operands' \
    '        return totalLiabilityNative - totalJuniorDue;' \
    '        return totalJuniorDue - totalLiabilityNative;'

run_mutant senior_funded_addition \
    'senior funded global getter adds retained junior aggregate' \
    '        return totalFundedNative - totalJuniorFunded;' \
    '        return totalFundedNative + totalJuniorFunded;'

run_mutant senior_funded_reversal \
    'senior funded global getter reverses complement operands' \
    '        return totalFundedNative - totalJuniorFunded;' \
    '        return totalJuniorFunded - totalFundedNative;'

run_mutant senior_funded_wrong_junior_root \
    'senior funded global getter subtracts junior due' \
    '        return totalFundedNative - totalJuniorFunded;' \
    '        return totalFundedNative - totalJuniorDue;'

run_mutant first_lot_id_off_by_one \
    'funding record stores first lot id one too high' \
    '        uint256 firstLotId = lotCount;' \
    '        uint256 firstLotId = lotCount + 1;'

run_mutant junior_no_lot_shape_inverted \
    'zero junior delta returns first lot while nonzero returns NO_LOT' \
    '        juniorLotId = juniorDelta == 0 ? NO_LOT : facts.firstLotId;' \
    '        juniorLotId = juniorDelta == 0 ? facts.firstLotId : NO_LOT;'

run_mutant senior_no_lot_shape_inverted \
    'zero senior delta returns first lot while nonzero returns NO_LOT' \
    '        seniorLotId = seniorDelta == 0 ? NO_LOT : facts.firstLotId + (juniorDelta == 0 ? 0 : 1);' \
    '        seniorLotId = seniorDelta == 0 ? facts.firstLotId : NO_LOT;'

run_mutant senior_lot_offset_omitted \
    'senior lot aliases first lot when junior lot exists' \
    '        seniorLotId = seniorDelta == 0 ? NO_LOT : facts.firstLotId + (juniorDelta == 0 ? 0 : 1);' \
    '        seniorLotId = seniorDelta == 0 ? NO_LOT : facts.firstLotId;'

run_mutant retained_junior_funded_update_omitted \
    'retained junior funded aggregate is not advanced' \
    '        totalJuniorFunded += preview.juniorDelta;' \
    '        totalJuniorFunded += 0;'

run_mutant retained_junior_due_update_omitted \
    'retained junior due aggregate is not advanced' \
    '        totalJuniorDue += juniorDue;' \
    '        totalJuniorDue += 0;'

run_mutant exact_fill_guard_gte \
    'overfund guard rejects an exact fill' \
    '        if (amountNative > outstanding) revert Overfunding(amountNative, outstanding);' \
    '        if (amountNative >= outstanding) revert Overfunding(amountNative, outstanding);'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical_unchanged

printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\n' "$KILLED" "$SURVIVED" "$ERRORS"
printf 'evidence: %s\n' "$RESULT_DIR"
printf 'killed=%d\nsurvived=%d\nerrors=%d\n' "$KILLED" "$SURVIVED" "$ERRORS" >>"$META"

if [[ "$KILLED" -ne 19 || "$SURVIVED" -ne 0 || "$ERRORS" -ne 0 ]]; then
    exit 1
fi
