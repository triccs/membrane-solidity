#!/usr/bin/env bash
# Post-edit L7 campaign for deriving IntermediateSettlement4626.nativeTerminal from retained lifecycle facts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/IntermediateSettlement4626.sol'
TEST_PATH='test/IntermediateNativeTerminalDerivationEquivalence.t.sol'
EXPECTED_HASH='effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476'
EXPECTED_TEST_HASH='075127df4440c644bd44080c825462097d0b052fde2fbfc94cfc87bb0e5950ba'
EXPECTED_TESTS=9
EXPECTED_MUTANTS=17
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-intermediate-native-terminal-post.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-intermediate-native-terminal-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/IntermediateNativeTerminalDerivationPost"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
SANDBOX_TEST="$SANDBOX/$TEST_PATH"
ORIGINAL_TARGET="$RESULT_DIR/IntermediateSettlement4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
RUNNER_SNAPSHOT="$RESULT_DIR/targeted-mut-intermediate-native-terminal-post.sh"
mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
RUNNER_HASH="$(hash_file "$RUNNER")"

assert_canonical() {
    local actual_target actual_test
    actual_target="$(hash_file "$CANONICAL_TARGET")"
    actual_test="$(hash_file "$CANONICAL_TEST")"
    [[ "$actual_target" == "$EXPECTED_HASH" ]] || {
        printf 'ERROR: canonical target hash drift: %s\n' "$actual_target" >&2
        exit 3
    }
    [[ "$actual_test" == "$EXPECTED_TEST_HASH" ]] || {
        printf 'ERROR: canonical focused-test hash drift: %s\n' "$actual_test" >&2
        exit 3
    }
    [[ "$(hash_file "$RUNNER")" == "$RUNNER_HASH" ]] || {
        printf 'ERROR: mutation runner changed while the campaign was active.\n' >&2
        exit 3
    }
}

assert_no_compiler_active() {
    local status output
    command -v pgrep >/dev/null 2>&1 || {
        printf 'ERROR: pgrep is required to exclude concurrent forge/solc processes.\n' >&2
        exit 3
    }
    set +e
    output="$(pgrep -alf '(^|/)(forge|solc)(-[^ /]+)?([[:space:]]|$)' 2>&1)"
    status=$?
    set -e
    if [[ "$status" -eq 0 ]]; then
        printf 'ERROR: another forge/solc process is active; refusing a concurrent run:\n%s\n' "$output" >&2
        exit 3
    fi
    if [[ "$status" -ne 1 ]]; then
        printf 'ERROR: unable to inspect forge/solc processes; refusing to run:\n%s\n' "$output" >&2
        exit 3
    fi
}

cleanup() {
    if [[ -f "$ORIGINAL_TARGET" && -d "$(dirname "$SANDBOX_TARGET")" ]]; then
        cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    fi
    if [[ -f "$CANONICAL_TARGET" && -f "$CANONICAL_TEST" ]]; then
        if [[ "$(hash_file "$CANONICAL_TARGET")" != "$EXPECTED_HASH" ]]; then
            printf 'ERROR: canonical target changed while runner was active.\n' >&2
        fi
        if [[ "$(hash_file "$CANONICAL_TEST")" != "$EXPECTED_TEST_HASH" ]]; then
            printf 'ERROR: canonical focused test changed while runner was active.\n' >&2
        fi
    fi
}
trap cleanup EXIT INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import re
import sys

s = Path(sys.argv[1]).read_text()
getter = """    function nativeTerminal() public view override returns (bool) {
        return activeTicketId != 0 && activeRemainingClaim == 0;
    }"""
if s.count(getter) != 1:
    raise SystemExit("ERROR: post-state must contain one explicit nativeTerminal getter with the exact retained-fact predicate")
if len(re.findall(r"\bfunction\s+nativeTerminal\s*\(\s*\)", s)) != 1:
    raise SystemExit("ERROR: post-state must contain exactly one explicit nativeTerminal() function")
if re.search(r"\bbool\s+public\s+override\s+nativeTerminal\b", s):
    raise SystemExit("ERROR: post-state must not contain a stored bool public override nativeTerminal")
if re.search(r"\bnativeTerminal\s*=", s):
    raise SystemExit("ERROR: post-state must not assign or clear nativeTerminal")
for fact in (
    "    uint256 public override activeTicketId;",
    "    uint256 public override activeRemainingClaim;",
    "    uint256 public override activeOutstandingIntermediate;",
):
    if s.count(fact) != 1:
        raise SystemExit(f"ERROR: retained lifecycle fact mismatch: {fact}")
PY
assert_no_compiler_active

for dir in contracts test lib script; do
    [[ -d "$ROOT/$dir" ]] || { printf 'ERROR: missing %s\n' "$ROOT/$dir" >&2; exit 3; }
    cp -R "$ROOT/$dir" "$SANDBOX/$dir"
done
for file in foundry.toml remappings.txt foundry.lock; do
    [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"
done
cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
[[ "$(hash_file "$ORIGINAL_TARGET")" == "$EXPECTED_HASH" ]] || {
    printf 'ERROR: copied source hash mismatch.\n' >&2
    exit 3
}
[[ "$(hash_file "$SANDBOX_TEST")" == "$EXPECTED_TEST_HASH" ]] || {
    printf 'ERROR: copied focused-test hash mismatch.\n' >&2
    exit 3
}
cp "$RUNNER" "$RUNNER_SNAPSHOT"
[[ "$(hash_file "$RUNNER_SNAPSHOT")" == "$RUNNER_HASH" ]] || {
    printf 'ERROR: copied runner hash mismatch.\n' >&2
    exit 3
}

apply_exact_count() {
    local file="$1" expected="$2" find="$3" replacement="$4"
    python3 - "$file" "$expected" "$find" "$replacement" <<'PY'
from pathlib import Path
import sys

p = Path(sys.argv[1])
expected = int(sys.argv[2])
find = sys.argv[3]
replacement = sys.argv[4]
s = p.read_text()
count = s.count(find)
if count != expected:
    raise SystemExit(f"anchor count for {find!r}: expected {expected}, got {count}")
p.write_text(s.replace(find, replacement))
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

assert_exact_test_total() {
    local log="$1"
    python3 - "$log" "$EXPECTED_TESTS" <<'PY'
from pathlib import Path
import re
import sys

text = Path(sys.argv[1]).read_text()
expected = int(sys.argv[2])
matches = re.findall(r"Suite result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) skipped;", text)
if len(matches) != 1:
    raise SystemExit(f"expected one suite-result summary, found {len(matches)}")
passed, failed, skipped = map(int, matches[0])
if passed + failed + skipped != expected:
    raise SystemExit(
        f"focused test total mismatch: expected {expected}, got {passed + failed + skipped} "
        f"({passed} passed, {failed} failed, {skipped} skipped)"
    )
PY
}

printf 'runner\t%s\nrunner_sha256\t%s\nrunner_snapshot\t%s\ncanonical\t%s\nfocused_test\t%s\nsandbox\t%s\nsource_sha256\t%s\nfocused_test_sha256\t%s\n' \
    "$RUNNER" "$RUNNER_HASH" "$RUNNER_SNAPSHOT" "$CANONICAL_TARGET" "$CANONICAL_TEST" \
    "$SANDBOX" "$EXPECTED_HASH" "$EXPECTED_TEST_HASH" \
    >"$META"
printf 'command\tFOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path %s -vv\n' \
    "$TEST_PATH" >>"$META"
printf 'structural_poststate\tone explicit nativeTerminal() getter with exact predicate activeTicketId != 0 && activeRemainingClaim == 0; no stored bool; no nativeTerminal assignment or clear\n' \
    >>"$META"
printf 'equivalent_exclusions\tclear activeRemainingClaim omission after ticket clear; local terminal vs derived getter after remaining write; conversion nativeTerminal-only; checked-status remaining == 0 vs nativeTerminal after consistency guard\n' \
    >>"$META"
printf '== intermediate nativeTerminal post-edit mutation campaign ==\ncanonical: %s\nsandbox: %s\n' \
    "$CANONICAL_TARGET" "$SANDBOX"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
run_focused "$BASELINE_LOG" || { printf 'BASELINE-FAIL: %s\n' "$BASELINE_LOG" >&2; exit 2; }
grep -q 'Compiler run successful' "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: compiler success was not recorded.\n' >&2
    exit 2
}
assert_exact_test_total "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: expected exactly %d passing tests.\n' "$EXPECTED_TESTS" >&2
    exit 2
}
grep -Eq "Suite result: ok\. ${EXPECTED_TESTS} passed; 0 failed; 0 skipped;" "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: expected all %d focused tests to pass.\n' "$EXPECTED_TESTS" >&2
    exit 2
}
printf 'BASELINE-PASS: exactly %d tests.\n' "$EXPECTED_TESTS"
assert_canonical

printf 'id\tstatus\tmutation\n' >"$SUMMARY"
KILLED=0
SURVIVED=0
ERRORS=0
ATTEMPTED=0
run_mutant() {
    local id="$1" description="$2" expected="$3" find="$4" replacement="$5"
    local log="$RESULT_DIR/logs/$id.log"
    local setup="$RESULT_DIR/logs/$id.setup.log"
    local diff_file="$RESULT_DIR/diffs/$id.diff"
    local ds=0
    ATTEMPTED=$((ATTEMPTED + 1))
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exact_count "$SANDBOX_TARGET" "$expected" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-43s %s\n' "$id" "$description"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical
        return
    fi
    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$diff_file" || ds=$?
    if [[ "$ds" -ne 1 ]]; then
        printf 'SETUP-FAIL %-43s invalid diff\n' "$id"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical
        return
    fi
    if run_focused "$log"; then
        if ! grep -q 'Compiler run successful' "$log"; then
            printf 'RUN-ERROR  %-43s compiler success was not recorded\n' "$id"
            printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
            ERRORS=$((ERRORS + 1))
        elif ! assert_exact_test_total "$log"; then
            printf 'RUN-ERROR  %-43s exact focused-test count was not recorded\n' "$id"
            printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
            ERRORS=$((ERRORS + 1))
        else
            printf 'SURVIVED   %-43s %s\n' "$id" "$description"
            printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
            SURVIVED=$((SURVIVED + 1))
        fi
    elif ! grep -q 'Compiler run successful' "$log"; then
        printf 'RUN-ERROR  %-43s compiler did not succeed\n' "$id"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    elif ! assert_exact_test_total "$log"; then
        printf 'RUN-ERROR  %-43s exact focused-test count was not recorded\n' "$id"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-43s %s\n' "$id" "$description"
        printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"
        KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-43s non-test failure\n' "$id"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
    fi
    assert_canonical
}

GETTER=$'    function nativeTerminal() public view override returns (bool) {\n        return activeTicketId != 0 && activeRemainingClaim == 0;\n    }'
run_mutant getter_constant_false 'derived getter is constant false' 1 "$GETTER" \
    $'    function nativeTerminal() public pure override returns (bool) {\n        return false;\n    }'
run_mutant getter_constant_true 'derived getter is constant true' 1 "$GETTER" \
    $'    function nativeTerminal() public pure override returns (bool) {\n        return true;\n    }'
run_mutant getter_missing_ticket_guard 'derived getter omits the active-ticket guard' 1 \
    '        return activeTicketId != 0 && activeRemainingClaim == 0;' \
    '        return activeRemainingClaim == 0;'
run_mutant getter_inverted_remaining 'derived getter requires a nonzero remaining claim' 1 \
    '        return activeTicketId != 0 && activeRemainingClaim == 0;' \
    '        return activeTicketId != 0 && activeRemainingClaim != 0;'
run_mutant getter_wrong_outstanding 'derived getter uses outstanding intermediate units' 1 \
    '        return activeTicketId != 0 && activeRemainingClaim == 0;' \
    '        return activeTicketId != 0 && activeOutstandingIntermediate == 0;'
run_mutant claim_terminal_guard_inverted 'claim rejects nonterminal requests instead of terminal requests' 1 \
    '        if (nativeTerminal()) revert NativeAlreadyTerminal(requestId);' \
    '        if (!nativeTerminal()) revert NativeAlreadyTerminal(requestId);'
run_mutant claim_outstanding_update_omitted 'claim omits the outstanding-intermediate fact update' 1 \
    '            activeOutstandingIntermediate += intermediateReceipt;' \
    '            // MUTANT: outstanding-intermediate fact update omitted.'
run_mutant claim_remaining_update_omitted 'claim omits the activeRemainingClaim update' 1 \
    '        activeRemainingClaim = afterRemaining;' \
    '        // MUTANT: activeRemainingClaim update omitted.'
run_mutant claim_remaining_uses_before 'claim retains beforeRemaining instead of afterRemaining' 1 \
    '        activeRemainingClaim = afterRemaining;' \
    '        activeRemainingClaim = beforeRemaining;'
run_mutant request_remaining_assignment_omitted 'request omits initial activeRemainingClaim assignment' 1 \
    '        activeRemainingClaim = remainingClaim;' \
    '        // MUTANT: initial activeRemainingClaim assignment omitted.'
run_mutant request_ticket_assignment_omitted 'request omits activeTicketId assignment' 1 \
    '        activeTicketId = ticketId;' \
    '        // MUTANT: activeTicketId assignment omitted.'
run_mutant clear_ticket_omitted 'settlement leaves activeTicketId stale' 1 \
    '        activeTicketId = 0;' \
    '        // MUTANT: activeTicketId clear omitted.'
run_mutant claim_settle_terminal_only 'claim settles on terminal without requiring zero outstanding units' 1 \
    '        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    '        if (terminal) settled = _settleAndClear(ticketId);'
run_mutant claim_settle_requires_receipt 'claim requires a nonzero receipt before zero-outstanding settlement' 1 \
    '        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    '        if (terminal && activeOutstandingIntermediate == 0 && intermediateReceipt != 0) settled = _settleAndClear(ticketId);'
run_mutant claim_settle_before_remaining_write 'claim consults the derived getter before updating remaining claim' 1 \
    $'        terminal = afterTerminal;\n        activeRemainingClaim = afterRemaining;\n        bool settled;\n        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    $'        terminal = afterTerminal;\n        bool settled;\n        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);\n        activeRemainingClaim = afterRemaining;'
run_mutant conversion_decrement_after_settle 'conversion decrements outstanding units after its settlement check' 1 \
    $'        activeOutstandingIntermediate = outstanding - units;\n        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);\n        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    $'        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);\n        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);\n        activeOutstandingIntermediate = outstanding - units;'
run_mutant conversion_settle_before_delivery 'conversion settles and clears before terminal-asset delivery' 1 \
    $'        activeOutstandingIntermediate = outstanding - units;\n        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);\n        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    $'        activeOutstandingIntermediate = outstanding - units;\n        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);\n        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical
printf '== result: ATTEMPTED=%d KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
printf 'attempted\t%d\nkilled\t%d\nsurvived\t%d\nerrors\t%d\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" >>"$META"
printf 'canonical_sha256_after\t%s\n' "$(hash_file "$CANONICAL_TARGET")" >>"$META"
printf 'focused_test_sha256_after\t%s\n' "$(hash_file "$CANONICAL_TEST")" >>"$META"
assert_canonical
[[ "$ATTEMPTED" -eq "$EXPECTED_MUTANTS" && "$KILLED" -eq "$EXPECTED_MUTANTS" \
    && "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 ]]
