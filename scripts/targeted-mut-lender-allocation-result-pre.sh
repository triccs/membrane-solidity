#!/usr/bin/env bash
# Targeted L7 campaign for the pre-refactor allocation-result/origin mirrors.
# The canonical checkout is never mutated. Each compile-valid fault is applied
# serially in one unique /private/tmp project copy and must fail the frozen
# allocation-result derivation-equivalence suite.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/LenderYieldAllocationLedger.sol'
TEST_PATH='test/LenderYieldAllocationResultDerivationEquivalence.t.sol'
EXPECTED_HASH='5a4c4070fdc6f53037365039b2a3be8e1a3e4d19d03e67160ee2c548c27d5df8'
EXPECTED_TESTS=12
EXPECTED_MUTANTS=18
CANONICAL_TARGET="$ROOT/$TARGET_REL"
SANDBOX="$(mktemp -d /private/tmp/membrane-lender-allocation-result-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/LenderAllocationResultDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/LenderYieldAllocationLedger.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"

mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }

assert_canonical_unchanged() {
    local current_hash
    current_hash="$(hash_file "$CANONICAL_TARGET")"
    if [[ "$current_hash" != "$EXPECTED_HASH" ]]; then
        printf 'ERROR: canonical target hash drifted (expected %s, got %s).\n' "$EXPECTED_HASH" "$current_hash" >&2
        exit 3
    fi
}

cleanup() {
    if [[ -f "$ORIGINAL_TARGET" && -d "$(dirname "$SANDBOX_TARGET")" ]]; then
        cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    fi
    if [[ -f "$CANONICAL_TARGET" && "$(hash_file "$CANONICAL_TARGET")" != "$EXPECTED_HASH" ]]; then
        printf 'ERROR: canonical target hash changed while runner was active.\n' >&2
    fi
}
trap cleanup EXIT INT TERM

assert_canonical_unchanged
for shape in \
    '        uint256 indexedNative = amountNative - remainderNative;' \
    '        indexedNative += Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        if (indexedFraction == 0) {' \
    '            unallocatedNative = amountNative - indexedNative - 1;' \
    '            unallocatedFraction = ALLOCATION_SCALE - indexedFraction;' \
    '            originVault: vault,' \
    '            vault,' \
    '        return keccak256(abi.encode(vault, settlementKey, liabilityId, amountNative));' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);'
do
    count="$(grep -Fxc "$shape" "$CANONICAL_TARGET" || true)"
    if [[ "$count" != 1 ]]; then
        printf 'ERROR: source-shape guard expected one exact line, got %s: %s\n' "$count" "$shape" >&2
        exit 3
    fi
done

if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active; retry after it exits.\n' >&2
        exit 3
    fi
fi

for dir in contracts test lib script; do
    [[ -d "$ROOT/$dir" ]] || { printf 'ERROR: required directory missing: %s\n' "$ROOT/$dir" >&2; exit 3; }
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do
    [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"
done
cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
[[ "$(hash_file "$ORIGINAL_TARGET")" == "$EXPECTED_HASH" ]] || { printf 'ERROR: sandbox copy hash mismatch.\n' >&2; exit 3; }

apply_exactly_once() {
    local file="$1" find="$2" replacement="$3"
    python3 - "$file" "$find" "$replacement" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
find, replacement = sys.argv[2], sys.argv[3]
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

printf 'runner\t%s\ncanonical\t%s\nsandbox\t%s\nsource_sha256\t%s\n' \
    "$ROOT/scripts/targeted-mut-lender-allocation-result-pre.sh" "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH" \
    >"$RESULT_DIR/run-meta.txt"
printf 'command\tFOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path %s -vv\n' \
    "$TEST_PATH" >>"$RESULT_DIR/run-meta.txt"

printf '== pre-refactor lender allocation-result targeted mutation campaign ==\n'
printf 'canonical: %s\nsandbox:   %s\nsource sha256: %s\n' "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
if ! run_focused "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: see %s\n' "$BASELINE_LOG" >&2
    exit 2
fi
if ! grep -Eq "${EXPECTED_TESTS} tests passed, 0 failed, 0 skipped" "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: expected exactly %d passing tests; see %s\n' "$EXPECTED_TESTS" "$BASELINE_LOG" >&2
    exit 2
fi
printf 'BASELINE-PASS: exactly %d tests, including configured 10,000-run full-width fuzz.\n' "$EXPECTED_TESTS"
assert_canonical_unchanged

printf 'id\tstatus\tmutation\n' >"$SUMMARY"
KILLED=0
SURVIVED=0
ERRORS=0

run_mutant() {
    local id="$1" description="$2" find="$3" replacement="$4"
    local log="$RESULT_DIR/logs/$id.log" setup="$RESULT_DIR/logs/$id.setup.log"
    local diff_file="$RESULT_DIR/diffs/$id.diff" diff_status=0

    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exactly_once "$SANDBOX_TARGET" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-40s %s\n' "$id" "$description"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1)); assert_canonical_unchanged; return
    fi
    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || diff_status=$?
    if [[ "$diff_status" -ne 1 ]]; then
        printf 'SETUP-FAIL %-40s invalid diff status %s\n' "$id" "$diff_status"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1)); assert_canonical_unchanged; return
    fi

    if run_focused "$log"; then
        printf 'SURVIVED   %-40s %s\n' "$id" "$description"
        printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
        SURVIVED=$((SURVIVED + 1))
    elif ! grep -q 'Compiler run successful' "$log"; then
        printf 'RUN-ERROR  %-40s compiler did not succeed\n' "$id"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-40s %s\n' "$id" "$description"
        printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"
        KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-40s non-test failure; see %s\n' "$id" "$log"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    fi
    assert_canonical_unchanged
}

run_mutant indexed_native_omits_remainder \
    'stored indexedNative omits native remainder subtraction' \
    '        uint256 indexedNative = amountNative - remainderNative;' \
    '        uint256 indexedNative = amountNative;'
run_mutant indexed_native_zero \
    'stored indexedNative is zeroed' \
    '            indexedNative: indexedNative,' \
    '            indexedNative: 0,'
run_mutant indexed_fraction_zero \
    'stored indexedFraction is zeroed' \
    '            indexedFraction: indexedFraction,' \
    '            indexedFraction: 0,'
run_mutant indexed_fraction_wrong_modulus \
    'indexedFraction mulmod uses totalSeconds as modulus' \
    '        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, totalSeconds);'
run_mutant zero_branch_uses_index_fraction \
    'zero branch tests retained indexFraction instead of product remainder' \
    '        if (indexedFraction == 0) {' \
    '        if (indexFraction == 0) {'
run_mutant fractional_whole_carry_omitted \
    'indexedNative omits fractional-product whole carry' \
    '        indexedNative += Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedNative += 0;'
run_mutant fractional_borrow_omitted \
    'fractional unallocated native omits one-unit borrow' \
    '            unallocatedNative = amountNative - indexedNative - 1;' \
    '            unallocatedNative = amountNative - indexedNative;'
run_mutant unallocated_fraction_wrong_complement \
    'unallocated fraction duplicates indexed fraction' \
    '            unallocatedFraction = ALLOCATION_SCALE - indexedFraction;' \
    '            unallocatedFraction = indexedFraction;'
run_mutant unsafe_direct_product \
    'mulmod is replaced by overflow-prone direct multiplication' \
    '        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        uint256 indexedFraction = (indexFraction * totalSeconds) % ALLOCATION_SCALE;'
run_mutant origin_stored_zero \
    'stored funding originVault is zero' \
    '            originVault: vault,' \
    '            originVault: address(0),'
run_mutant origin_getter_zero \
    'fundingRecord returns zero originVault' \
    '            originVault: facts.originVault,' \
    '            originVault: address(0),'
run_mutant funding_event_origin_zero \
    'FundingRecorded emits zero origin' \
    $'            vault,\n            settlementKey,' \
    $'            address(0),\n            settlementKey,'
run_mutant funding_hash_vault_zero \
    'funding facts hash omits bound vault identity' \
    '        return keccak256(abi.encode(vault, settlementKey, liabilityId, amountNative));' \
    '        return keccak256(abi.encode(address(0), settlementKey, liabilityId, amountNative));'
run_mutant funding_guard_removed \
    'fundingRecord invalid-id guard is disabled' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' \
    '        if (false) revert FundingNotFound(fundingId);'
run_mutant funding_guard_wrong_boundary \
    'fundingRecord invalid-id guard uses strict greater-than' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' \
    '        if (fundingId > fundingCount) revert FundingNotFound(fundingId);'
run_mutant lot_guard_removed \
    'allocationLot invalid-id guard is disabled' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);' \
    '        if (false) revert LotNotFound(lotId);'
run_mutant lot_guard_wrong_boundary \
    'allocationLot invalid-id guard uses strict greater-than' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);' \
    '        if (lotId > lotCount) revert LotNotFound(lotId);'
run_mutant allocation_result_field_swap \
    'stored indexed and unallocated fractional fields are swapped' \
    $'            indexedFraction: indexedFraction,\n            unallocatedNative: unallocatedNative,\n            unallocatedFraction: unallocatedFraction' \
    $'            indexedFraction: unallocatedFraction,\n            unallocatedNative: unallocatedNative,\n            unallocatedFraction: indexedFraction'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical_unchanged
printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\n' "$KILLED" "$SURVIVED" "$ERRORS"
printf 'evidence: %s\n' "$RESULT_DIR"
printf 'killed\t%d\nsurvived\t%d\nerrors\t%d\n' "$KILLED" "$SURVIVED" "$ERRORS" >>"$RESULT_DIR/run-meta.txt"

if [[ "$KILLED" -ne "$EXPECTED_MUTANTS" || "$SURVIVED" -ne 0 || "$ERRORS" -ne 0 ]]; then
    exit 1
fi
