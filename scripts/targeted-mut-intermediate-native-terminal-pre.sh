#!/usr/bin/env bash
# Pre-edit L7 campaign for deriving IntermediateSettlement4626.nativeTerminal from retained lifecycle facts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/IntermediateSettlement4626.sol'
TEST_PATH='test/IntermediateNativeTerminalDerivationEquivalence.t.sol'
EXPECTED_HASH='c6c5207b73c4fd92c2e97238167a3806eeb9c30ea804255b262f01afb6a670c0'
EXPECTED_TESTS=9
EXPECTED_MUTANTS=17
CANONICAL_TARGET="$ROOT/$TARGET_REL"
SANDBOX="$(mktemp -d /private/tmp/membrane-intermediate-native-terminal-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/IntermediateNativeTerminalDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/IntermediateSettlement4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
assert_canonical() {
    local actual
    actual="$(hash_file "$CANONICAL_TARGET")"
    [[ "$actual" == "$EXPECTED_HASH" ]] || {
        printf 'ERROR: canonical hash drift: %s\n' "$actual" >&2
        exit 3
    }
}
cleanup() {
    if [[ -f "$ORIGINAL_TARGET" && -d "$(dirname "$SANDBOX_TARGET")" ]]; then
        cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    fi
    if [[ -f "$CANONICAL_TARGET" && "$(hash_file "$CANONICAL_TARGET")" != "$EXPECTED_HASH" ]]; then
        printf 'ERROR: canonical target changed while runner was active.\n' >&2
    fi
}
trap cleanup EXIT INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import sys

s = Path(sys.argv[1]).read_text()
declaration = "    bool public override nativeTerminal;"
if s.count(declaration) != 1:
    raise SystemExit("ERROR: pre-state must contain exactly one stored public nativeTerminal bool")
if s.count("        nativeTerminal = terminal;") != 1:
    raise SystemExit("ERROR: pre-state must mirror claim terminal into nativeTerminal exactly once")
if s.count("        nativeTerminal = false;") != 1:
    raise SystemExit("ERROR: pre-state must clear nativeTerminal exactly once")
for fact in (
    "    uint256 public override activeTicketId;",
    "    uint256 public override activeRemainingClaim;",
    "    uint256 public override activeOutstandingIntermediate;",
):
    if s.count(fact) != 1:
        raise SystemExit(f"ERROR: retained lifecycle fact mismatch: {fact}")
PY

if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x forge >/dev/null 2>&1 || pgrep -x solc >/dev/null 2>&1 || pgrep -x solc-0.8.28 >/dev/null 2>&1; then
        printf 'ERROR: another forge/solc process is active.\n' >&2
        exit 3
    fi
fi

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
    (
        cd "$SANDBOX"
        FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vv
    ) >"$log" 2>&1
}

printf 'runner\t%s\ncanonical\t%s\nsandbox\t%s\nsource_sha256\t%s\n' \
    "$ROOT/scripts/targeted-mut-intermediate-native-terminal-pre.sh" "$CANONICAL_TARGET" "$SANDBOX" "$EXPECTED_HASH" \
    >"$RESULT_DIR/run-meta.txt"
printf 'command\tFOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path %s -vv\n' \
    "$TEST_PATH" >>"$RESULT_DIR/run-meta.txt"
printf 'structural_prestate\tstored bool public override nativeTerminal plus retained activeTicketId/activeRemainingClaim/activeOutstandingIntermediate facts\n' \
    >>"$RESULT_DIR/run-meta.txt"
printf 'equivalent_exclusions\tclear activeRemainingClaim omission; conversion nativeTerminal-only; terminal vs afterRemaining == 0\n' \
    >>"$RESULT_DIR/run-meta.txt"
printf '== intermediate nativeTerminal pre-edit mutation campaign ==\ncanonical: %s\nsandbox: %s\n' \
    "$CANONICAL_TARGET" "$SANDBOX"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
run_focused "$BASELINE_LOG" || { printf 'BASELINE-FAIL: %s\n' "$BASELINE_LOG" >&2; exit 2; }
grep -q 'Compiler run successful' "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: compiler success was not recorded.\n' >&2
    exit 2
}
grep -Eq "${EXPECTED_TESTS} tests passed, 0 failed, 0 skipped" "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: expected exactly %d passing tests.\n' "$EXPECTED_TESTS" >&2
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
        else
            printf 'SURVIVED   %-43s %s\n' "$id" "$description"
            printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"
            SURVIVED=$((SURVIVED + 1))
        fi
    elif ! grep -q 'Compiler run successful' "$log"; then
        printf 'RUN-ERROR  %-43s compiler did not succeed\n' "$id"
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

run_mutant declaration_initializer_true 'stored nativeTerminal initializes true' 1 \
    '    bool public override nativeTerminal;' \
    '    bool public override nativeTerminal = true;'
run_mutant claim_terminal_assignment_omitted 'claim omits nativeTerminal update' 1 \
    '        nativeTerminal = terminal;' \
    '        // MUTANT: nativeTerminal update omitted.'
run_mutant claim_terminal_assignment_false 'claim stores constant false terminal state' 1 \
    '        nativeTerminal = terminal;' \
    '        nativeTerminal = false;'
run_mutant claim_terminal_assignment_inverted 'claim stores inverted terminal state' 1 \
    '        nativeTerminal = terminal;' \
    '        nativeTerminal = !terminal;'
run_mutant claim_terminal_wrong_outstanding 'claim derives terminal from outstanding intermediate units' 1 \
    '        nativeTerminal = terminal;' \
    '        nativeTerminal = activeOutstandingIntermediate == 0;'
run_mutant clear_native_terminal_omitted 'settlement leaves nativeTerminal stale true' 1 \
    '        nativeTerminal = false;' \
    '        // MUTANT: nativeTerminal clear omitted.'
run_mutant claim_remaining_update_omitted 'claim omits activeRemainingClaim update' 1 \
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
run_mutant conversion_settlement_disabled 'conversion settlement predicate is constant false' 1 \
    '        if (nativeTerminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    '        if (false) settled = _settleAndClear(ticketId);'
run_mutant conversion_settle_outstanding_nonzero 'conversion settles only while outstanding units remain nonzero' 1 \
    '        if (nativeTerminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    '        if (nativeTerminal && activeOutstandingIntermediate != 0) settled = _settleAndClear(ticketId);'
run_mutant claim_settle_before_state_writes 'claim settlement check precedes remaining and terminal writes' 1 \
    $'        terminal = afterTerminal;\n        activeRemainingClaim = afterRemaining;\n        nativeTerminal = terminal;\n        bool settled;\n        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    $'        terminal = afterTerminal;\n        bool settled;\n        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);\n        activeRemainingClaim = afterRemaining;\n        nativeTerminal = terminal;'
run_mutant conversion_decrement_after_settle 'conversion decrements outstanding units after its settlement check' 1 \
    $'        activeOutstandingIntermediate = outstanding - units;\n        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);\n        if (nativeTerminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' \
    $'        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);\n        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));\n        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);\n        if (nativeTerminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);\n        activeOutstandingIntermediate = outstanding - units;'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical
printf '== result: ATTEMPTED=%d KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
printf 'attempted\t%d\nkilled\t%d\nsurvived\t%d\nerrors\t%d\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" >>"$RESULT_DIR/run-meta.txt"
[[ "$ATTEMPTED" -eq "$EXPECTED_MUTANTS" && "$KILLED" -eq "$EXPECTED_MUTANTS" \
    && "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 ]]
