#!/usr/bin/env bash
# Pre-edit L7 campaign for deriving SynchronousTerminal4626.authenticatedInnerShares from ERC-20 supply.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/SynchronousTerminal4626.sol'
TEST_PATH='test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/ISynchronousTerminal4626.sol'
FACTORY_REL='contracts/vaults/SynchronousTerminal4626Factory.sol'
EXPECTED_HASH='78af39b5d845f291c9d1e526007469827fc5aa643c35c5b6187f7f1e7fb8b5c9'
EXPECTED_TEST_HASH='9ce725f935d521f84ad8af5669921afe2e9950fb8bf7ff7de58652c2cc5321cb'
EXPECTED_INTERFACE_HASH='4b33f8c2f76ccf523973d4dab4aa9589b4c05f3fff04bfddbef48e6ebdf7d70e'
EXPECTED_FACTORY_HASH='26e66879048662c8576738125980120987e9bed03c7d76f801a95082d870ea68'
EXPECTED_FOUNDRY_HASH='e9474316ed6eddeabef8c020b20a568237c6757913ff2da9ba4e095c1325818d'
EXPECTED_ERC20_HASH='50f34ae16a067a41c2c1091445d11d63788e54c717677cb6d6b0e4cdea2ad21d'
EXPECTED_ERC4626_HASH='e4753424e90eaba391e8ba78bc86c32cf2a38497a2211061f017ae5e93abc08a'
EXPECTED_SAFE_ERC20_HASH='2a29d6f5e9789cd48c1630fa7fa9b870316bf88e53f0a5af7882fe09610ca1eb'
EXPECTED_REENTRANCY_HASH='94e409e8f6e3184236651a6cc2b1a6a3ea0f0a25eb85b71e524ad5791bb2fbc8'
EXPECTED_TESTS=7
EXPECTED_MUTANTS=30
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-synchronous-authenticated-shares-pre.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-synchronous-authenticated-shares-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/SynchronousAuthenticatedSharesDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
SANDBOX_TEST="$SANDBOX/$TEST_PATH"
ORIGINAL_TARGET="$RESULT_DIR/SynchronousTerminal4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
RUNNER_SNAPSHOT="$RESULT_DIR/targeted-mut-synchronous-authenticated-shares-pre.sh"
TEST_SNAPSHOT="$RESULT_DIR/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol"
mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs" "$RESULT_DIR/mutants"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }

assert_hash() {
    local path="$1" expected="$2" label="$3" actual
    actual="$(hash_file "$path")"
    [[ "$actual" == "$expected" ]] || {
        printf 'ERROR: %s hash drift: %s\n' "$label" "$actual" >&2
        exit 3
    }
}

RUNNER_HASH="$(hash_file "$RUNNER")"

assert_canonical() {
    assert_hash "$CANONICAL_TARGET" "$EXPECTED_HASH" 'canonical target'
    assert_hash "$CANONICAL_TEST" "$EXPECTED_TEST_HASH" 'focused test'
    assert_hash "$ROOT/$INTERFACE_REL" "$EXPECTED_INTERFACE_HASH" 'interface'
    assert_hash "$ROOT/$FACTORY_REL" "$EXPECTED_FACTORY_HASH" 'factory'
    assert_hash "$ROOT/foundry.toml" "$EXPECTED_FOUNDRY_HASH" 'foundry.toml'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol" "$EXPECTED_ERC20_HASH" 'OpenZeppelin ERC20'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/extensions/ERC4626.sol" "$EXPECTED_ERC4626_HASH" 'OpenZeppelin ERC4626'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol" "$EXPECTED_SAFE_ERC20_HASH" 'OpenZeppelin SafeERC20'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol" "$EXPECTED_REENTRANCY_HASH" 'OpenZeppelin ReentrancyGuard'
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
    if [[ -f "$CANONICAL_TARGET" && "$(hash_file "$CANONICAL_TARGET")" != "$EXPECTED_HASH" ]]; then
        printf 'ERROR: canonical target changed while runner was active.\n' >&2
    fi
    if [[ -f "$CANONICAL_TEST" && "$(hash_file "$CANONICAL_TEST")" != "$EXPECTED_TEST_HASH" ]]; then
        printf 'ERROR: focused test changed while runner was active.\n' >&2
    fi
}
trap cleanup EXIT INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import sys

s = Path(sys.argv[1]).read_text()
checks = {
    "    uint256 public override authenticatedInnerShares;": 1,
    "        authenticatedInnerShares += innerBefore;": 1,
    "        authenticatedInnerShares = authenticatedBefore - innerBurned;": 2,
    "        _mint(receiver, shares);": 1,
    "        _burn(owner, shares);": 2,
}
for anchor, expected in checks.items():
    count = s.count(anchor)
    if count != expected:
        raise SystemExit(f"ERROR: structural pre-state mismatch for {anchor!r}: expected {expected}, got {count}")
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
cp "$SANDBOX_TEST" "$TEST_SNAPSHOT"
cp "$RUNNER" "$RUNNER_SNAPSHOT"
assert_hash "$ORIGINAL_TARGET" "$EXPECTED_HASH" 'copied source'
assert_hash "$TEST_SNAPSHOT" "$EXPECTED_TEST_HASH" 'copied focused test'
assert_hash "$RUNNER_SNAPSHOT" "$RUNNER_HASH" 'copied runner'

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
        SYNCHRONOUS_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 \
            forge test --offline --threads 1 --match-path "$TEST_PATH" -vvv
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
    "$SANDBOX" "$EXPECTED_HASH" "$EXPECTED_TEST_HASH" >"$META"
printf 'interface_sha256\t%s\nfactory_sha256\t%s\nfoundry_sha256\t%s\nerc20_sha256\t%s\nerc4626_sha256\t%s\nsafe_erc20_sha256\t%s\nreentrancy_guard_sha256\t%s\n' \
    "$EXPECTED_INTERFACE_HASH" "$EXPECTED_FACTORY_HASH" "$EXPECTED_FOUNDRY_HASH" "$EXPECTED_ERC20_HASH" \
    "$EXPECTED_ERC4626_HASH" "$EXPECTED_SAFE_ERC20_HASH" "$EXPECTED_REENTRANCY_HASH" >>"$META"
printf 'command\tSYNCHRONOUS_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path %s -vvv\n' \
    "$TEST_PATH" >>"$META"
printf 'structural_prestate\tstored authenticatedInnerShares mirror; one deposit mint; two exit burns; paired mirror writes\n' \
    >>"$META"
printf 'scope\tomit duplicate wrong-amount wrong-recipient mint/burn; donated-physical substitution; zero-output retirement; callback order; physical/native delta guards\n' \
    >>"$META"
printf '== synchronous authenticated-share pre-edit mutation campaign ==\ncanonical: %s\nsandbox: %s\n' \
    "$CANONICAL_TARGET" "$SANDBOX"

BASELINE_LOG="$RESULT_DIR/logs/baseline.log"
run_focused "$BASELINE_LOG" || { printf 'BASELINE-FAIL: %s\n' "$BASELINE_LOG" >&2; exit 2; }
grep -q 'Compiler run successful' "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: compiler success was not recorded.\n' >&2
    exit 2
}
assert_exact_test_total "$BASELINE_LOG" || {
    printf 'BASELINE-FAIL: expected exactly %d tests.\n' "$EXPECTED_TESTS" >&2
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
    local mutant_file="$RESULT_DIR/mutants/$id.sol"
    local ds=0
    ATTEMPTED=$((ATTEMPTED + 1))
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    assert_hash "$SANDBOX_TARGET" "$EXPECTED_HASH" 'restored sandbox source'
    if ! apply_exact_count "$SANDBOX_TARGET" "$expected" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-43s %s\n' "$id" "$description"
        printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"
        ERRORS=$((ERRORS + 1))
        assert_canonical
        return
    fi
    cp "$SANDBOX_TARGET" "$mutant_file"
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

DEPOSIT_COMMIT=$'        authenticatedInnerShares += innerBefore;\n        shares = innerBefore;\n        _mint(receiver, shares);'
WITHDRAW_COMMIT=$'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);\n        _sendExact(token, receiver, assets);'
REDEEM_COMMIT=$'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'

run_mutant deposit_mirror_omitted 'deposit omits authenticated-rights increment' 1 \
    '        authenticatedInnerShares += innerBefore;' \
    '        // MUTANT: authenticated-rights increment omitted.'
run_mutant deposit_mirror_duplicated 'deposit double-counts authenticated rights' 1 \
    '        authenticatedInnerShares += innerBefore;' \
    $'        authenticatedInnerShares += innerBefore;\n        authenticatedInnerShares += innerBefore;'
run_mutant deposit_mirror_wrong_amount 'deposit authenticates terminal assets rather than venue-share delta' 1 \
    '        authenticatedInnerShares += innerBefore;' \
    '        authenticatedInnerShares += assets;'
run_mutant deposit_mint_omitted 'deposit omits outer-share mint' 1 \
    '        _mint(receiver, shares);' \
    '        // MUTANT: outer-share mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints outer shares twice' 1 \
    '        _mint(receiver, shares);' \
    $'        _mint(receiver, shares);\n        _mint(receiver, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal-asset amount' 1 \
    '        _mint(receiver, shares);' \
    '        _mint(receiver, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to payer instead of beneficiary' 1 \
    '        _mint(receiver, shares);' \
    '        _mint(msg.sender, shares);'
run_mutant deposit_uses_total_physical 'deposit substitutes donated physical total for measured operation delta' 1 \
    '        (balanceOk, innerBefore) = _measureInnerIncrease(innerBefore);' \
    '        (balanceOk, innerBefore) = _venueBalance();'
run_mutant deposit_mirror_after_mint 'deposit emits its mint before committing authenticated rights' 1 "$DEPOSIT_COMMIT" \
    $'        shares = innerBefore;\n        _mint(receiver, shares);\n        authenticatedInnerShares += innerBefore;'

run_mutant withdraw_mirror_omitted 'withdraw omits authenticated-rights retirement' 1 "$WITHDRAW_COMMIT" \
    $'        // MUTANT: authenticated-rights retirement omitted.\n        _burn(owner, shares);\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_mirror_wrong_amount 'withdraw retires terminal assets instead of venue shares' 1 "$WITHDRAW_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - assets;\n        _burn(owner, shares);\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_burn_omitted 'withdraw omits outer-share burn' 1 "$WITHDRAW_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        // MUTANT: outer-share burn omitted.\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_burn_duplicated 'withdraw burns outer shares twice' 1 "$WITHDRAW_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);\n        _burn(owner, shares);\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_burn_wrong_amount 'withdraw burns terminal-asset amount' 1 "$WITHDRAW_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, assets);\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_burn_wrong_recipient 'withdraw burns from receiver instead of owner' 1 "$WITHDRAW_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(receiver, shares);\n        _sendExact(token, receiver, assets);'
run_mutant withdraw_mirror_after_burn 'withdraw emits its burn before committing authenticated retirement' 1 "$WITHDRAW_COMMIT" \
    $'        _burn(owner, shares);\n        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _sendExact(token, receiver, assets);'

run_mutant redeem_mirror_omitted 'redeem omits authenticated-rights retirement' 1 "$REDEEM_COMMIT" \
    $'        // MUTANT: authenticated-rights retirement omitted.\n        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_mirror_wrong_amount 'redeem leaves one authenticated right unretired' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - (innerBurned - 1);\n        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_burn_omitted 'redeem omits outer-share burn' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        // MUTANT: outer-share burn omitted.\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_burn_duplicated 'redeem burns outer shares twice' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);\n        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_burn_wrong_amount 'redeem burns one fewer outer share' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares - 1);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_burn_wrong_recipient 'redeem burns from receiver instead of owner' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(receiver, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant zero_output_redeem_skips_retirement 'zero-output redeem skips its outer-share retirement' 1 "$REDEEM_COMMIT" \
    $'        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        if (assets != 0) _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);'
run_mutant redeem_mirror_after_burn 'redeem emits its burn before committing authenticated retirement' 1 "$REDEEM_COMMIT" \
    $'        _burn(owner, shares);\n        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        if (assets != 0) _sendExact(token, receiver, assets);'

run_mutant withdraw_delivery_before_rights 'withdraw delivers assets before retiring rights' 1 "$WITHDRAW_COMMIT" \
    $'        _sendExact(token, receiver, assets);\n        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);'
run_mutant redeem_delivery_before_rights 'redeem delivers assets before retiring rights' 1 "$REDEEM_COMMIT" \
    $'        if (assets != 0) _sendExact(token, receiver, assets);\n        authenticatedInnerShares = authenticatedBefore - innerBurned;\n        _burn(owner, shares);'

run_mutant authenticated_value_physical_guard_removed 'authenticated value ignores a physical-backing shortfall' 1 \
    $'        (bool balanceOk, uint256 physical) = _venueBalance();\n        if (!balanceOk || physical < authenticated) return (false, 0);' \
    $'        (bool balanceOk, uint256 physical) = _venueBalance();\n        if (!balanceOk) return (false, 0);'
run_mutant redeem_physical_guard_removed 'redeem ignores physical backing below authenticated rights' 1 \
    $'        (bool balanceOk, uint256 innerBefore) = _venueBalance();\n        if (!balanceOk || innerBefore < authenticatedBefore) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);\n        }\n        uint256 innerToRetire = shares;' \
    $'        (bool balanceOk, uint256 innerBefore) = _venueBalance();\n        if (!balanceOk) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);\n        }\n        uint256 innerToRetire = shares;'
run_mutant withdraw_native_delta_guard_removed 'withdraw accepts a short venue delivery' 1 \
    '        _requireIncrease(childBefore, childAfterVenue, assets);' \
    '        // MUTANT: venue-delivery delta guard omitted.'
run_mutant final_receiver_delta_guard_removed 'final delivery ignores a taxed receiver shortfall' 1 \
    '        _requireIncrease(receiverBefore, receiverAfter, amount);' \
    '        // MUTANT: receiver delta guard omitted.'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_hash "$SANDBOX_TARGET" "$EXPECTED_HASH" 'final restored sandbox source'
assert_canonical
printf '== result: ATTEMPTED=%d KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
printf 'attempted\t%d\nkilled\t%d\nsurvived\t%d\nerrors\t%d\n' \
    "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" >>"$META"
[[ "$ATTEMPTED" -eq "$EXPECTED_MUTANTS" && "$KILLED" -eq "$EXPECTED_MUTANTS" \
    && "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 ]]
