#!/usr/bin/env bash
# Targeted negative controls for the CuratorRegistry observed-rate invariant gate.
#
# Every mutation is applied serially in an isolated /private/tmp copy. The
# canonical checkout is hash-checked after every run and is never rewritten.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TEST_PATH='test/invariants/CuratorRegistryInvariants.t.sol'
SANDBOX="$(mktemp -d /private/tmp/membrane-registry-observed-invariants.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/CuratorRegistryObservedInvariants"
PERSIST_DIR="$ROOT/mutation_campaign/CuratorRegistryObservedInvariants"
INDEX_REL='contracts/CuratorRateIndex.sol'
FACET_REL='contracts/CuratorRegistryRateFacet.sol'
REGISTRY_REL='contracts/CuratorRegistry.sol'
HARNESS_REL="$TEST_PATH"

mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs" "$PERSIST_DIR"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }

INDEX_HASH="$(hash_file "$ROOT/$INDEX_REL")"
FACET_HASH="$(hash_file "$ROOT/$FACET_REL")"
REGISTRY_HASH="$(hash_file "$ROOT/$REGISTRY_REL")"
HARNESS_HASH="$(hash_file "$ROOT/$HARNESS_REL")"

assert_canonical_unchanged() {
    [[ "$(hash_file "$ROOT/$INDEX_REL")" == "$INDEX_HASH" ]] || {
        printf 'ERROR: canonical CuratorRateIndex changed during campaign.\n' >&2; exit 3;
    }
    [[ "$(hash_file "$ROOT/$FACET_REL")" == "$FACET_HASH" ]] || {
        printf 'ERROR: canonical CuratorRegistryRateFacet changed during campaign.\n' >&2; exit 3;
    }
    [[ "$(hash_file "$ROOT/$REGISTRY_REL")" == "$REGISTRY_HASH" ]] || {
        printf 'ERROR: canonical CuratorRegistry changed during campaign.\n' >&2; exit 3;
    }
    [[ "$(hash_file "$ROOT/$HARNESS_REL")" == "$HARNESS_HASH" ]] || {
        printf 'ERROR: canonical invariant harness changed during campaign.\n' >&2; exit 3;
    }
}

assert_no_compiler_active() {
    command -v pgrep >/dev/null 2>&1 || return
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active; refusing a concurrent run.\n' >&2
        exit 3
    fi
}

apply_exactly_once() {
    python3 - "$1" "$2" "$3" <<'PY'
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
        FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vv
    ) >"$log" 2>&1
}

assert_canonical_unchanged
assert_no_compiler_active
for dir in contracts test lib script; do
    [[ -d "$ROOT/$dir" ]] || { printf 'ERROR: missing directory %s\n' "$ROOT/$dir" >&2; exit 3; }
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do
    [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"
done

ORIGINAL_INDEX="$RESULT_DIR/CuratorRateIndex.original.sol"
ORIGINAL_FACET="$RESULT_DIR/CuratorRegistryRateFacet.original.sol"
ORIGINAL_REGISTRY="$RESULT_DIR/CuratorRegistry.original.sol"
ORIGINAL_HARNESS="$RESULT_DIR/CuratorRegistryInvariants.original.t.sol"
cp "$SANDBOX/$INDEX_REL" "$ORIGINAL_INDEX"
cp "$SANDBOX/$FACET_REL" "$ORIGINAL_FACET"
cp "$SANDBOX/$REGISTRY_REL" "$ORIGINAL_REGISTRY"
cp "$SANDBOX/$HARNESS_REL" "$ORIGINAL_HARNESS"

restore_sandbox() {
    cp "$ORIGINAL_INDEX" "$SANDBOX/$INDEX_REL"
    cp "$ORIGINAL_FACET" "$SANDBOX/$FACET_REL"
    cp "$ORIGINAL_REGISTRY" "$SANDBOX/$REGISTRY_REL"
    cp "$ORIGINAL_HARNESS" "$SANDBOX/$HARNESS_REL"
}
trap 'restore_sandbox; assert_canonical_unchanged' EXIT INT TERM

META="$RESULT_DIR/run-meta.txt"
SUMMARY="$RESULT_DIR/results.tsv"
printf 'sandbox\t%s\nindex_sha256\t%s\nfacet_sha256\t%s\nregistry_sha256\t%s\nharness_sha256\t%s\n' \
    "$SANDBOX" "$INDEX_HASH" "$FACET_HASH" "$REGISTRY_HASH" "$HARNESS_HASH" >"$META"
printf 'command\tFOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path %s -vv\n' "$TEST_PATH" >>"$META"
printf 'id\tstatus\tmutation\n' >"$SUMMARY"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
if ! run_focused "$BASELINE_LOG"; then
    printf 'BASELINE-FAIL: see %s\n' "$BASELINE_LOG" >&2
    exit 2
fi
grep -q 'Suite result: ok. 25 passed; 0 failed; 0 skipped' "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: expected exactly 25 passing tests.\n' >&2; exit 2;
}
printf 'BASELINE-PASS: 25 tests.\n'
assert_canonical_unchanged

KILLED=0
SURVIVED=0
ERRORS=0

run_mutant() {
    local id="$1" description="$2" target_rel="$3" find="$4" replacement="$5"
    local target="$SANDBOX/$target_rel" original diff_file log setup diff_status=0
    if [[ -n "${MUTANT_FILTER:-}" && ",${MUTANT_FILTER}," != *",${id},"* ]]; then
        return
    fi
    case "$target_rel" in
        "$INDEX_REL") original="$ORIGINAL_INDEX" ;;
        "$FACET_REL") original="$ORIGINAL_FACET" ;;
        "$REGISTRY_REL") original="$ORIGINAL_REGISTRY" ;;
        "$HARNESS_REL") original="$ORIGINAL_HARNESS" ;;
        *) printf 'ERROR: unsupported mutation target %s\n' "$target_rel" >&2; exit 3 ;;
    esac
    restore_sandbox
    diff_file="$RESULT_DIR/diffs/$id.diff"
    log="$RESULT_DIR/logs/$id.log"
    setup="$RESULT_DIR/logs/$id.setup.log"
    if ! apply_exactly_once "$target" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-34s %s\n' "$id" "$description"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        return
    fi
    diff -u "$original" "$target" >"$diff_file" || diff_status=$?
    if [[ "$diff_status" -ne 1 ]]; then
        printf 'SETUP-FAIL %-34s invalid diff status %s\n' "$id" "$diff_status"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        return
    fi
    if run_focused "$log"; then
        printf 'SURVIVED   %-34s %s\n' "$id" "$description"
        printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
        SURVIVED=$((SURVIVED + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-34s %s\n' "$id" "$description"
        grep -E '^\[FAIL:|Suite result: FAILED|Encountered [0-9]+ failing test' "$log" | head -n 3 || true
        printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"
        KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-34s %s\n' "$id" "$description"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    fi
    assert_canonical_unchanged
}

run_mutant presence_inverted 'invert live-exposure presence bit' "$INDEX_REL" \
    '        state.present = liveExposure != 0;' \
    '        state.present = liveExposure == 0;'

run_mutant quantization_plus_one 'shift every positive observed-rate band by one' "$INDEX_REL" \
    '        uint256 newBand = liveExposure == 0 ? 0 : bandForRate(realizedRateWad);' \
    '        uint256 newBand = liveExposure == 0 ? 0 : bandForRate(realizedRateWad) + 1;'

run_mutant swap_pop_reverse_index_omitted 'omit moved member reverse-index repair' "$INDEX_REL" \
    '            _vaultState[moved].memberIndexPlusOne = uint96(indexPlusOne);' \
    '            // MUTANT: moved member retains its stale reverse index.'

run_mutant swap_pop_pop_omitted 'leave removed vault in the abandoned member page' "$INDEX_REL" \
    '        members.pop();' \
    '        // MUTANT: removed member remains in the band array.'

run_mutant old_live_band_not_debited 'leave live AUM and bitmap occupancy in the abandoned band' "$INDEX_REL" \
    '            _liveBandAum[oldBand] -= oldAum;' \
    '            // MUTANT: old live-band AUM is not debited.'

run_mutant tree_new_aum_reuses_old 'leave aggregate tree at prior indexed AUM' "$INDEX_REL" \
    '        _moveTree(oldBand, oldIndexedAum, newBand, newIndexedAum);' \
    '        _moveTree(oldBand, oldIndexedAum, newBand, oldIndexedAum);'

run_mutant registry_cache_plus_one 'desynchronize Registry exposure cache from ledger and index' "$REGISTRY_REL" \
    '        redemptionExposure[vault] = next;' \
    '        redemptionExposure[vault] = next + 1;'

run_mutant declaration_buys_rank 'publish declared rate directly into observed membership' "$HARNESS_REL" \
    $'        try reg.declareRate(v, rateWad) {\n            _checkRankNeutral(v, rankBefore);' \
    $'        try reg.declareRate(v, rateWad) {\n            address indexAddress = reg.rateIndex();\n            uint256 live = reg.redemptionExposure(v);\n            vm.prank(address(reg));\n            CuratorRateIndex(indexAddress).syncVault(v, live, 0, rateWad);\n            _checkRankNeutral(v, rankBefore);'

run_mutant pending_activation_buys_rank 'publish pending declaration directly into observed membership' "$HARNESS_REL" \
    $'        try reg.applyPendingRate(v) {\n            _checkRankNeutral(v, rankBefore);' \
    $'        try reg.applyPendingRate(v) {\n            address indexAddress = reg.rateIndex();\n            uint256 live = reg.redemptionExposure(v);\n            uint256 declared = reg.declaredRate(v);\n            vm.prank(address(reg));\n            CuratorRateIndex(indexAddress).syncVault(v, live, 0, declared);\n            _checkRankNeutral(v, rankBefore);'

run_mutant primary_payment_buys_rank 'publish primary payment amount directly into observed membership' "$HARNESS_REL" \
    $'        try reg.recordPayment(v, amount) {\n            _checkRankNeutral(v, rankBefore);' \
    $'        try reg.recordPayment(v, amount) {\n            address indexAddress = reg.rateIndex();\n            uint256 live = reg.redemptionExposure(v);\n            vm.prank(address(reg));\n            CuratorRateIndex(indexAddress).syncVault(v, live, 0, amount);\n            _checkRankNeutral(v, rankBefore);'

run_mutant payment_buys_rank 'publish payment amount directly into observed membership' "$HARNESS_REL" \
    $'        try reg.settlePayment(amount) {\n            _checkRankNeutral(v, rankBefore);' \
    $'        try reg.settlePayment(amount) {\n            address indexAddress = reg.rateIndex();\n            uint256 live = reg.redemptionExposure(v);\n            vm.prank(address(reg));\n            CuratorRateIndex(indexAddress).syncVault(v, live, 0, amount);\n            _checkRankNeutral(v, rankBefore);'

run_mutant exposure_mismatch_accepted 'remove post-checkpoint exposure validation' "$FACET_REL" \
    '        if (live != expectedLive) revert ExposureCheckpointMismatch(expectedLive, live);' \
    '        // MUTANT: accept ledger live exposure that differs from Registry authority.'

restore_sandbox
assert_canonical_unchanged
printf 'killed\t%s\nsurvived\t%s\nerrors\t%s\n' "$KILLED" "$SURVIVED" "$ERRORS" >>"$META"
cp "$SUMMARY" "$PERSIST_DIR/results.tsv"
cp "$META" "$PERSIST_DIR/run-meta.txt"
mkdir -p "$PERSIST_DIR/diffs"
cp "$RESULT_DIR"/diffs/*.diff "$PERSIST_DIR/diffs/"

printf '\nRESULT: killed=%s survived=%s errors=%s\n' "$KILLED" "$SURVIVED" "$ERRORS"
printf 'sandbox: %s\npersisted: %s\n' "$SANDBOX" "$PERSIST_DIR"
EXPECTED_KILLS="${EXPECTED_KILLS:-12}"
[[ "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 && "$KILLED" -eq "$EXPECTED_KILLS" ]]
