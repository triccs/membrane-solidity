#!/usr/bin/env bash
# Targeted L7 campaign for the post-refactor allocation-result/origin derivations.
# Every fault is applied serially inside one unique /private/tmp project copy.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/LenderYieldAllocationLedger.sol'
TEST_PATH='test/LenderYieldAllocationResultDerivationEquivalence.t.sol'
EXPECTED_HASH='f43f6b8f24a66e0db776be86862ea10e44dd045c1a1ec669e8df4f4432b5258d'
EXPECTED_TESTS=12
EXPECTED_MUTANTS=22
CANONICAL_TARGET="$ROOT/$TARGET_REL"
RUNNER_PATH="$ROOT/scripts/targeted-mut-lender-allocation-result-post.sh"
REPORT_PATH="$ROOT/mutation_campaign/LenderAllocationResultDerivationPost/REPORT.md"
SANDBOX="$(mktemp -d /private/tmp/membrane-lender-allocation-result-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/LenderAllocationResultDerivationPost"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/LenderYieldAllocationLedger.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"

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

assert_no_compiler_active() {
    command -v pgrep >/dev/null 2>&1 || return
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active; refusing a concurrent run.\n' >&2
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

structural_gate() {
    python3 - "$1" <<'PY'
from pathlib import Path
import re, sys

source = Path(sys.argv[1]).read_text()

def body(kind, name):
    match = re.search(rf"\b{kind}\s+{name}\b[^{{]*{{", source)
    if not match:
        raise SystemExit(f"STRUCTURAL-FAIL: missing {kind} {name}")
    start = match.end()
    depth = 1
    for pos in range(start, len(source)):
        if source[pos] == "{": depth += 1
        elif source[pos] == "}":
            depth -= 1
            if depth == 0: return source[start:pos]
    raise SystemExit(f"STRUCTURAL-FAIL: unterminated {kind} {name}")

funding = body("struct", "CompactFundingRecord")
lot = body("struct", "CompactAllocationLot")
allocation = body("function", "_allocationResults")
append = body("function", "_appendLot")

if re.search(r"\boriginVault\b", funding):
    raise SystemExit("STRUCTURAL-FAIL: CompactFundingRecord still stores originVault")
for forbidden in ("indexedNative", "indexedFraction", "unallocatedNative", "unallocatedFraction"):
    if re.search(rf"\b{forbidden}\b", lot):
        raise SystemExit(f"STRUCTURAL-FAIL: CompactAllocationLot still stores {forbidden}")
if not re.search(r"mapping\s*\(\s*uint256\s+lotId\s*=>\s*CompactAllocationLot\s+facts\s*\)\s+private\s+_lots\s*;", source):
    raise SystemExit("STRUCTURAL-FAIL: _lots is not CompactAllocationLot storage")
if re.search(r"mapping\s*\([^;\n]*=>\s*AllocationLot\b", source):
    raise SystemExit("STRUCTURAL-FAIL: AllocationLot storage mapping remains")
if re.search(r"\bindexFraction\s*\*\s*totalSeconds\b|\btotalSeconds\s*\*\s*indexFraction\b", allocation + append):
    raise SystemExit("STRUCTURAL-FAIL: forbidden direct fractional multiplication remains")
print("STRUCTURAL-PASS: compact storage and overflow-safe source shape")
PY
}

assert_canonical_unchanged
structural_gate "$CANONICAL_TARGET" | tee "$RESULT_DIR/structural-gate.txt"

for shape in \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '            _allocationResults(facts.amountNative, facts.totalShareSeconds, facts.indexFraction);' \
    '            originVault: vault,' \
    '            vault,' \
    '        return keccak256(abi.encode(vault, settlementKey, liabilityId, amountNative));' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);' \
    '            indexWhole: indexWhole,' \
    '            indexFraction: indexFraction' \
    '            indexWhole: facts.indexWhole,'
do
    count="$(grep -Fxc "$shape" "$CANONICAL_TARGET" || true)"
    if [[ "$count" != 1 ]]; then
        printf 'ERROR: source-shape guard expected one exact line, got %s: %s\n' "$count" "$shape" >&2
        exit 3
    fi
done
[[ "$(grep -Fxc '        if (indexedFraction == 0) {' "$CANONICAL_TARGET" || true)" == 2 ]] || {
    printf 'ERROR: source-shape guard expected exactly two write/derive zero branches.\n' >&2; exit 3;
}

assert_no_compiler_active
for dir in contracts test lib script; do
    [[ -d "$ROOT/$dir" ]] || { printf 'ERROR: required directory missing: %s\n' "$ROOT/$dir" >&2; exit 3; }
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do
    [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"
done
cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
[[ "$(hash_file "$ORIGINAL_TARGET")" == "$EXPECTED_HASH" ]] || { printf 'ERROR: sandbox copy hash mismatch.\n' >&2; exit 3; }
structural_gate "$ORIGINAL_TARGET" >/dev/null

apply_exactly_once() {
    python3 - "$1" "$2" "$3" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1]); find, replacement = sys.argv[2], sys.argv[3]
source = path.read_text(); count = source.count(find)
if count != 1: raise SystemExit(f"anchor count for {find!r}: expected 1, got {count}")
path.write_text(source.replace(find, replacement, 1))
PY
}

run_focused() {
    local log="$1"
    assert_no_compiler_active
    (cd "$SANDBOX" && FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 \
        forge test --offline --threads 1 --match-path "$TEST_PATH" -vv) >"$log" 2>&1
}

printf 'runner\t%s\ncanonical\t%s\nsandbox\t%s\nsource_sha256\t%s\n' \
    "$ROOT/scripts/targeted-mut-lender-allocation-result-post.sh" "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH" >"$META"
printf 'command\tFOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path %s -vv\n' "$TEST_PATH" >>"$META"

printf '== post-refactor lender allocation-result targeted mutation campaign ==\ncanonical: %s\nsandbox:   %s\nsource sha256: %s\n' "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH"
BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
if ! run_focused "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: see %s\n' "$BASELINE_LOG" >&2; exit 2
fi
if ! grep -Eq 'Suite result: ok\. 12 passed; 0 failed; 0 skipped' "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: expected exactly 12 passing tests; see %s\n' "$BASELINE_LOG" >&2; exit 2
fi
grep -q 'Compiler run successful' "$BASELINE_LOG" || { printf 'BASELINE-FAIL: compiler success marker missing.\n' >&2; exit 2; }
printf 'BASELINE-PASS: exactly 12 tests at configured 10,000 fuzz runs.\n'
assert_canonical_unchanged

printf 'id\tstatus\tmutation\n' >"$SUMMARY"
KILLED=0; SURVIVED=0; ERRORS=0
run_mutant() {
    local id="$1" description="$2" find="$3" replacement="$4"
    local log="$RESULT_DIR/logs/$id.log" setup="$RESULT_DIR/logs/$id.setup.log" diff_file="$RESULT_DIR/diffs/$id.diff" diff_status=0
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exactly_once "$SANDBOX_TARGET" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-40s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1)); return
    fi
    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || diff_status=$?
    if [[ "$diff_status" -ne 1 ]]; then
        printf 'SETUP-FAIL %-40s invalid diff status %s\n' "$id" "$diff_status"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1)); return
    fi
    if run_focused "$log"; then
        printf 'SURVIVED   %-40s %s\n' "$id" "$description"; printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"; SURVIVED=$((SURVIVED + 1))
    elif ! grep -q 'Compiler run successful' "$log"; then
        printf 'RUN-ERROR  %-40s compiler did not succeed\n' "$id"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-40s %s\n' "$id" "$description"; printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"; KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-40s non-test failure; see %s\n' "$id" "$log"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1))
    fi
    assert_canonical_unchanged
}

run_mutant indexed_native_omits_remainder 'derived indexed native omits remainder subtraction' \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedNative = amountNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);'
run_mutant indexed_native_wrong_remainder 'derived indexed native subtracts the wrong remainder basis' \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedNative = amountNative - (amountNative % ALLOCATION_SCALE) + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);'
run_mutant fractional_whole_carry_omitted 'derived indexed native omits fractional whole carry' \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedNative = amountNative - remainderNative;'
run_mutant fractional_whole_carry_wrong_basis 'fractional whole carry divides by total seconds' \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, totalSeconds);'
run_mutant indexed_fraction_zero 'derived fractional residue is zeroed' \
    '        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' '        indexedFraction = 0;'
run_mutant indexed_fraction_wrong_modulus 'mulmod uses total seconds as modulus' \
    '        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' '        indexedFraction = mulmod(indexFraction, totalSeconds, totalSeconds);'
run_mutant zero_branch_wrong_predicate 'zero branch tests retained fraction rather than product residue' \
    $'        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);\n        if (indexedFraction == 0) {' \
    $'        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);\n        if (indexFraction == 0) {'
run_mutant fractional_native_borrow_omitted 'nonzero fraction omits one-native-unit borrow' \
    $'        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);\n        if (indexedFraction == 0) {\n            unallocatedNative = amountNative - indexedNative;\n        } else {\n            unallocatedNative = amountNative - indexedNative - 1;' \
    $'        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);\n        if (indexedFraction == 0) {\n            unallocatedNative = amountNative - indexedNative;\n        } else {\n            unallocatedNative = amountNative - indexedNative;'
run_mutant unallocated_fraction_wrong_complement 'unallocated fraction duplicates indexed fraction' \
    $'            unallocatedNative = amountNative - indexedNative - 1;\n            unallocatedFraction = ALLOCATION_SCALE - indexedFraction;\n        }\n    }\n\n    function _addMaterialized' \
    $'            unallocatedNative = amountNative - indexedNative - 1;\n            unallocatedFraction = indexedFraction;\n        }\n    }\n\n    function _addMaterialized'
run_mutant unsafe_direct_multiplication 'mulmod becomes overflow-prone direct multiplication' \
    '        indexedFraction = mulmod(indexFraction, totalSeconds, ALLOCATION_SCALE);' \
    '        indexedFraction = (indexFraction * totalSeconds) % ALLOCATION_SCALE;'
run_mutant allocation_result_tuple_field_swap 'allocationLot swaps indexed and unallocated native result fields' \
    $'            indexedNative: indexedNative,\n            indexedFraction: indexedFraction,\n            unallocatedNative: unallocatedNative,' \
    $'            indexedNative: unallocatedNative,\n            indexedFraction: indexedFraction,\n            unallocatedNative: indexedNative,'
run_mutant allocation_result_wrong_basis_argument 'allocationLot derives results with amount as denominator' \
    '            _allocationResults(facts.amountNative, facts.totalShareSeconds, facts.indexFraction);' \
    '            _allocationResults(facts.amountNative, facts.amountNative, facts.indexFraction);'
run_mutant funding_origin_reconstruction_zero 'fundingRecord reconstructs zero origin' \
    '            originVault: vault,' '            originVault: address(0),'
run_mutant funding_event_origin_zero 'FundingRecorded emits zero origin' \
    $'            consumptionId,\n            vault,\n            settlementKey,' $'            consumptionId,\n            address(0),\n            settlementKey,'
run_mutant funding_hash_vault_domain_zero 'funding hash omits immutable vault domain' \
    '        return keccak256(abi.encode(vault, settlementKey, liabilityId, amountNative));' \
    '        return keccak256(abi.encode(address(0), settlementKey, liabilityId, amountNative));'
run_mutant funding_guard_removed 'fundingRecord invalid-id guard is disabled' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' '        if (false) revert FundingNotFound(fundingId);'
run_mutant funding_guard_wrong_boundary 'fundingRecord invalid-id guard uses strict greater-than' \
    '        if (fundingId >= fundingCount) revert FundingNotFound(fundingId);' '        if (fundingId > fundingCount) revert FundingNotFound(fundingId);'
run_mutant lot_guard_removed 'allocationLot invalid-id guard is disabled' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);' '        if (false) revert LotNotFound(lotId);'
run_mutant lot_guard_wrong_boundary 'allocationLot invalid-id guard uses strict greater-than' \
    '        if (lotId >= lotCount) revert LotNotFound(lotId);' '        if (lotId > lotCount) revert LotNotFound(lotId);'
run_mutant retained_index_whole_write_wrong 'compact lot stores fractional index as whole index' \
    '            indexWhole: indexWhole,' '            indexWhole: indexFraction,'
run_mutant retained_index_fraction_write_zero 'compact lot stores zero fractional index' \
    '            indexFraction: indexFraction' '            indexFraction: 0'
run_mutant retained_index_whole_getter_wrong 'rich lot returns fractional index as whole index' \
    '            indexWhole: facts.indexWhole,' '            indexWhole: facts.indexFraction,'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical_unchanged
[[ "$(hash_file "$SANDBOX_TARGET")" == "$EXPECTED_HASH" ]] || { printf 'ERROR: sandbox target was not restored.\n' >&2; exit 3; }
printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
printf 'structural_gate\tPASS\nkilled\t%d\nsurvived\t%d\nerrors\t%d\n' "$KILLED" "$SURVIVED" "$ERRORS" >>"$META"
if [[ "$KILLED" -ne "$EXPECTED_MUTANTS" || "$SURVIVED" -ne 0 || "$ERRORS" -ne 0 ]]; then exit 1; fi
[[ -f "$RUNNER_PATH" ]] || { printf 'ERROR: runner snapshot source missing: %s\n' "$RUNNER_PATH" >&2; exit 3; }
[[ -f "$REPORT_PATH" ]] || { printf 'ERROR: report snapshot source missing: %s\n' "$REPORT_PATH" >&2; exit 3; }
cp "$RUNNER_PATH" "$RESULT_DIR/targeted-mut-lender-allocation-result-post.sh"
cp "$REPORT_PATH" "$RESULT_DIR/REPORT.md"
printf 'runner_snapshot_sha256\t%s\nreport_snapshot_sha256\t%s\n' \
    "$(hash_file "$RESULT_DIR/targeted-mut-lender-allocation-result-post.sh")" \
    "$(hash_file "$RESULT_DIR/REPORT.md")" >>"$META"
