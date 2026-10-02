#!/usr/bin/env bash
# Pre-edit L7 campaign for deriving Keeper Operation.processed from amountNative.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/KeeperExecutionReserveLedger.sol'
TEST_PATH='test/KeeperOperationProcessedDerivationEquivalence.t.sol'
EXPECTED_HASH='d5e43897066a7c4817c77be484f264a360108ae4d55c3797855a92c7d0a693f9'
EXPECTED_TESTS=12
EXPECTED_MUTANTS=25
CANONICAL_TARGET="$ROOT/$TARGET_REL"
SANDBOX="$(mktemp -d /private/tmp/membrane-keeper-processed-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/KeeperProcessedDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/KeeperExecutionReserveLedger.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
assert_canonical() {
    local actual="$(hash_file "$CANONICAL_TARGET")"
    [[ "$actual" == "$EXPECTED_HASH" ]] || { printf 'ERROR: canonical hash drift: %s\n' "$actual" >&2; exit 3; }
}
cleanup() {
    [[ ! -f "$ORIGINAL_TARGET" || ! -d "$(dirname "$SANDBOX_TARGET")" ]] || cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if [[ -f "$CANONICAL_TARGET" && "$(hash_file "$CANONICAL_TARGET")" != "$EXPECTED_HASH" ]]; then
        printf 'ERROR: canonical target changed while runner was active.\n' >&2
    fi
}
trap cleanup EXIT INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import re, sys
s = Path(sys.argv[1]).read_text()
struct = r"struct Operation \{\s*uint256 amountNative;\s*bool processed;\s*\}"
if len(re.findall(struct, s)) != 1:
    raise SystemExit("ERROR: pre-state Operation must contain amountNative then bool processed exactly once")
for shape in (
    "mapping(bytes32 withdrawalId => Operation facts) private _withdrawalFacts;",
    "mapping(bytes32 executionKey => Operation facts) private _executionFacts;",
):
    if s.count(shape) != 1:
        raise SystemExit(f"ERROR: pre-state mapping shape mismatch: {shape}")
PY

if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active.\n' >&2; exit 3
    fi
fi
for dir in contracts test lib script; do
    [[ -d "$ROOT/$dir" ]] || { printf 'ERROR: missing %s\n' "$ROOT/$dir" >&2; exit 3; }
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"; done
cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
[[ "$(hash_file "$ORIGINAL_TARGET")" == "$EXPECTED_HASH" ]] || { printf 'ERROR: copied source hash mismatch.\n' >&2; exit 3; }

apply_exact_count() {
    local file="$1" expected="$2" find="$3" replacement="$4"
    python3 - "$file" "$expected" "$find" "$replacement" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); expected = int(sys.argv[2]); find = sys.argv[3]; replacement = sys.argv[4]
s = p.read_text(); count = s.count(find)
if count != expected: raise SystemExit(f"anchor count for {find!r}: expected {expected}, got {count}")
p.write_text(s.replace(find, replacement))
PY
}
run_focused() {
    local log="$1"
    (cd "$SANDBOX" && FOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path "$TEST_PATH" -vv) >"$log" 2>&1
}

printf 'runner\t%s\ncanonical\t%s\nsandbox\t%s\nsource_sha256\t%s\n' "$ROOT/scripts/targeted-mut-keeper-processed-pre.sh" "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH" >"$RESULT_DIR/run-meta.txt"
printf 'command\tFOUNDRY_JOBS=1 FOUNDRY_FUZZ_RUNS=10000 forge test --offline --threads 1 --match-path %s -vv\n' "$TEST_PATH" >>"$RESULT_DIR/run-meta.txt"
printf 'structural_prestate\tOperation{uint256 amountNative; bool processed;} plus two Operation mappings\n' >>"$RESULT_DIR/run-meta.txt"
printf '== keeper processed pre-edit mutation campaign ==\ncanonical: %s\nsandbox: %s\n' "$CANONICAL_TARGET" "$SANDBOX"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
run_focused "$BASELINE_LOG" || { printf 'BASELINE-FAIL: %s\n' "$BASELINE_LOG" >&2; exit 2; }
grep -Eq "${EXPECTED_TESTS} tests passed, 0 failed, 0 skipped" "$BASELINE_LOG" || { printf 'BASELINE-FAIL: expected exactly %d passing tests.\n' "$EXPECTED_TESTS" >&2; exit 2; }
printf 'BASELINE-PASS: exactly %d tests at 10,000 fuzz runs.\n' "$EXPECTED_TESTS"
assert_canonical

printf 'id\tstatus\tmutation\n' >"$SUMMARY"; KILLED=0; SURVIVED=0; ERRORS=0
run_mutant() {
    local id="$1" description="$2" expected="$3" find="$4" replacement="$5"
    local log="$RESULT_DIR/logs/$id.log" setup="$RESULT_DIR/logs/$id.setup.log" diff_file="$RESULT_DIR/diffs/$id.diff" ds=0
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exact_count "$SANDBOX_TARGET" "$expected" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-39s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS+1)); assert_canonical; return
    fi
    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || ds=$?
    if [[ "$ds" -ne 1 ]]; then printf 'SETUP-FAIL %-39s invalid diff\n' "$id"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS+1)); assert_canonical; return; fi
    if run_focused "$log"; then
        printf 'SURVIVED   %-39s %s\n' "$id" "$description"; printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"; SURVIVED=$((SURVIVED+1))
    elif ! grep -q 'Compiler run successful' "$log"; then
        printf 'RUN-ERROR  %-39s compiler did not succeed\n' "$id"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS+1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-39s %s\n' "$id" "$description"; printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"; KILLED=$((KILLED+1))
    else
        printf 'RUN-ERROR  %-39s non-test failure\n' "$id"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS+1))
    fi
    assert_canonical
}

WRET=$'        Operation storage facts = _withdrawalFacts[withdrawalId];\n        return (facts.amountNative, facts.processed);'
ERET=$'        Operation storage facts = _executionFacts[keccak256(abi.encode(ticketId, executionId))];\n        return (facts.amountNative, facts.processed);'
run_mutant getter_bool_inverted 'withdrawal processed getter is inverted' 1 "$WRET" $'        Operation storage facts = _withdrawalFacts[withdrawalId];\n        return (facts.amountNative, !facts.processed);'
run_mutant getter_bool_true 'withdrawal processed getter is constant true' 1 "$WRET" $'        Operation storage facts = _withdrawalFacts[withdrawalId];\n        return (facts.amountNative, true);'
run_mutant getter_bool_false 'execution processed getter is constant false' 1 "$ERET" $'        Operation storage facts = _executionFacts[keccak256(abi.encode(ticketId, executionId))];\n        return (facts.amountNative, false);'
run_mutant getter_bool_available 'execution processed getter uses global availableNative' 1 "$ERET" $'        Operation storage facts = _executionFacts[keccak256(abi.encode(ticketId, executionId))];\n        return (facts.amountNative, availableNative != 0);'
run_mutant getter_bool_max_false 'withdrawal getter special-cases max amount as unprocessed' 1 "$WRET" $'        Operation storage facts = _withdrawalFacts[withdrawalId];\n        return (facts.amountNative, facts.processed && facts.amountNative != type(uint256).max);'
run_mutant replay_predicate_deleted 'withdrawal and execution replay predicates are disabled' 2 '        if (prior.processed) {' '        if (false) {'
run_mutant replay_predicate_inverted 'withdrawal and execution replay predicates are inverted' 2 '        if (prior.processed) {' '        if (!prior.processed) {'
run_mutant replay_predicate_constant 'withdrawal and execution replay predicates are constant true' 2 '        if (prior.processed) {' '        if (true) {'
run_mutant replay_amount_weakened 'withdrawal replay accepts any nonzero stored amount' 1 '            if (prior.amountNative != amountNative) revert WithdrawalConflict(withdrawalId);' '            if (prior.amountNative == 0) revert WithdrawalConflict(withdrawalId);'
run_mutant reserve_before_replay 'withdrawal reserve check precedes replay and conflict' 1 $'        Operation storage prior = _withdrawalFacts[withdrawalId];\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert WithdrawalConflict(withdrawalId);\n            return false;\n        }\n        uint256 available = availableNative;\n        if (amountNative > available) revert InsufficientReserve(amountNative, available);' $'        Operation storage prior = _withdrawalFacts[withdrawalId];\n        uint256 available = availableNative;\n        if (amountNative > available) revert InsufficientReserve(amountNative, available);\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert WithdrawalConflict(withdrawalId);\n            return false;\n        }'
run_mutant withdrawal_processed_false 'withdrawal stores processed false' 1 '        _withdrawalFacts[withdrawalId] = Operation({amountNative: amountNative, processed: true});' '        _withdrawalFacts[withdrawalId] = Operation({amountNative: amountNative, processed: false});'
run_mutant execution_processed_false 'execution stores processed false' 1 '        _executionFacts[key] = Operation({amountNative: amountNative, processed: true});' '        _executionFacts[key] = Operation({amountNative: amountNative, processed: false});'
run_mutant withdrawal_amount_zero 'withdrawal stores zero amount' 1 '        _withdrawalFacts[withdrawalId] = Operation({amountNative: amountNative, processed: true});' '        _withdrawalFacts[withdrawalId] = Operation({amountNative: 0, processed: true});'
run_mutant execution_amount_zero 'execution stores zero amount' 1 '        _executionFacts[key] = Operation({amountNative: amountNative, processed: true});' '        _executionFacts[key] = Operation({amountNative: 0, processed: true});'
run_mutant withdrawal_amount_cleared 'withdrawal amount is cleared after application' 1 $'        _withdrawalFacts[withdrawalId] = Operation({amountNative: amountNative, processed: true});\n        availableNative = available - amountNative;' $'        _withdrawalFacts[withdrawalId] = Operation({amountNative: amountNative, processed: true});\n        _withdrawalFacts[withdrawalId].amountNative = 0;\n        availableNative = available - amountNative;'
run_mutant execution_amount_cleared 'execution amount is cleared after application' 1 $'        _executionFacts[key] = Operation({amountNative: amountNative, processed: true});\n        availableNative = available - amountNative;' $'        _executionFacts[key] = Operation({amountNative: amountNative, processed: true});\n        _executionFacts[key].amountNative = 0;\n        availableNative = available - amountNative;'
run_mutant withdrawal_tuple_amount_bool 'withdrawal amount tuple word is replaced by bool word' 1 "$WRET" $'        Operation storage facts = _withdrawalFacts[withdrawalId];\n        return (facts.processed ? 1 : 0, facts.processed);'
KEY='keccak256(abi.encode(ticketId, executionId))'
run_mutant execution_key_ticket_only 'execution key omits executionId in write and getter' 2 "$KEY" 'keccak256(abi.encode(ticketId))'
run_mutant execution_key_execution_only 'execution key omits ticketId in write and getter' 2 "$KEY" 'keccak256(abi.encode(executionId))'
run_mutant execution_key_sorted_pair 'execution key sorts the ordered pair in write and getter' 2 "$KEY" 'keccak256(abi.encode(ticketId < executionId ? ticketId : executionId, ticketId < executionId ? executionId : ticketId))'
run_mutant execution_key_reversed_pair 'execution write key reverses the ordered pair while the getter retains canonical order' 1 '        bytes32 key = keccak256(abi.encode(ticketId, executionId));' '        bytes32 key = keccak256(abi.encode(executionId, ticketId));'
run_mutant zero_guard_below_replay 'withdrawal zero-amount guard moves below replay lookup' 1 $'        if (amountNative == 0) revert InvalidAmount();\n        Operation storage prior = _withdrawalFacts[withdrawalId];\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert WithdrawalConflict(withdrawalId);\n            return false;\n        }' $'        Operation storage prior = _withdrawalFacts[withdrawalId];\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert WithdrawalConflict(withdrawalId);\n            return false;\n        }\n        if (amountNative == 0) revert InvalidAmount();'
run_mutant identity_amount_order_swapped 'withdrawal validates amount before identity' 1 $'        if (withdrawalId == bytes32(0)) revert InvalidIdentity();\n        if (amountNative == 0) revert InvalidAmount();' $'        if (amountNative == 0) revert InvalidAmount();\n        if (withdrawalId == bytes32(0)) revert InvalidIdentity();'
run_mutant execution_identity_amount_order_swapped 'execution validates amount before pair identity' 1 $'        if (ticketId == bytes32(0) || executionId == bytes32(0)) revert InvalidIdentity();\n        if (amountNative == 0) revert InvalidAmount();' $'        if (amountNative == 0) revert InvalidAmount();\n        if (ticketId == bytes32(0) || executionId == bytes32(0)) revert InvalidIdentity();'
run_mutant execution_conflict_after_reserve 'execution conflict check moves after insufficient reserve' 1 $'        Operation storage prior = _executionFacts[key];\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert ExecutionConflict(ticketId, executionId);\n            return false;\n        }\n        uint256 available = availableNative;\n        if (amountNative > available) revert InsufficientReserve(amountNative, available);' $'        Operation storage prior = _executionFacts[key];\n        uint256 available = availableNative;\n        if (amountNative > available) revert InsufficientReserve(amountNative, available);\n        if (prior.processed) {\n            if (prior.amountNative != amountNative) revert ExecutionConflict(ticketId, executionId);\n            return false;\n        }'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"; assert_canonical
printf '== result: KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
printf 'killed\t%d\nsurvived\t%d\nerrors\t%d\n' "$KILLED" "$SURVIVED" "$ERRORS" >>"$RESULT_DIR/run-meta.txt"
[[ "$KILLED" -eq "$EXPECTED_MUTANTS" && "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 ]]
