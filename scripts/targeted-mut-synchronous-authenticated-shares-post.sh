#!/usr/bin/env bash
# Post-edit L7 campaign for deriving SynchronousTerminal4626.authenticatedInnerShares from ERC-20 supply.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/SynchronousTerminal4626.sol'
TEST_PATH='test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/ISynchronousTerminal4626.sol'
FACTORY_REL='contracts/vaults/SynchronousTerminal4626Factory.sol'
EXPECTED_HASH='756ec30bec5baa1d57d5c40b9adb062d9debc32ca4a0784eecf8f656c2d419be'
EXPECTED_TEST_HASH='cf9845f9bb5dd9dbac5f5d1006c7ee2c70a852d4b69863983939be4eb3fd3ad3'
EXPECTED_INTERFACE_HASH='4b33f8c2f76ccf523973d4dab4aa9589b4c05f3fff04bfddbef48e6ebdf7d70e'
EXPECTED_FACTORY_HASH='26e66879048662c8576738125980120987e9bed03c7d76f801a95082d870ea68'
EXPECTED_FOUNDRY_HASH='e9474316ed6eddeabef8c020b20a568237c6757913ff2da9ba4e095c1325818d'
EXPECTED_ERC20_HASH='50f34ae16a067a41c2c1091445d11d63788e54c717677cb6d6b0e4cdea2ad21d'
EXPECTED_ERC4626_HASH='e4753424e90eaba391e8ba78bc86c32cf2a38497a2211061f017ae5e93abc08a'
EXPECTED_SAFE_ERC20_HASH='2a29d6f5e9789cd48c1630fa7fa9b870316bf88e53f0a5af7882fe09610ca1eb'
EXPECTED_REENTRANCY_HASH='94e409e8f6e3184236651a6cc2b1a6a3ea0f0a25eb85b71e524ad5791bb2fbc8'
EXPECTED_CHILD_ABI_HASH='4f8ae03c330070a7723100ebe96583a878c07009710f4c703391338b679d5fef'
EXPECTED_FACTORY_ABI_HASH='0c55710c2158fad39a365e3bb00d44cd207803bf9f3ca94d41454293d8391612'
EXPECTED_TESTS=7
EXPECTED_MUTANTS=30
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-synchronous-authenticated-shares-post.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-synchronous-authenticated-shares-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/SynchronousAuthenticatedSharesDerivationPost"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
SANDBOX_TEST="$SANDBOX/$TEST_PATH"
ORIGINAL_TARGET="$RESULT_DIR/SynchronousTerminal4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
RUNNER_SNAPSHOT="$RESULT_DIR/targeted-mut-synchronous-authenticated-shares-post.sh"
TEST_SNAPSHOT="$RESULT_DIR/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol"
CHILD_ABI_SNAPSHOT="$RESULT_DIR/SynchronousTerminal4626.abi.normalized.json"
FACTORY_ABI_SNAPSHOT="$RESULT_DIR/SynchronousTerminal4626Factory.abi.normalized.json"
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
trap cleanup EXIT
trap 'exit 130' INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import re
import sys

s = Path(sys.argv[1]).read_text()
getter = """    function authenticatedInnerShares() public view override returns (uint256) {
        return totalSupply();
    }"""
if s.count(getter) != 1:
    raise SystemExit("ERROR: post-state must contain one exact totalSupply-derived authenticated getter")
if len(re.findall(r"\bfunction\s+authenticatedInnerShares\s*\(\s*\)", s)) != 1:
    raise SystemExit("ERROR: post-state must contain exactly one authenticatedInnerShares() function")
if re.search(r"\buint256\s+public\s+override\s+authenticatedInnerShares\b", s):
    raise SystemExit("ERROR: post-state must not contain a stored authenticatedInnerShares word")
if re.search(r"\bauthenticatedInnerShares\s*(?:\+=|-=|=)", s):
    raise SystemExit("ERROR: post-state must not assign authenticatedInnerShares")
checks = {
    "        _mint(receiver, shares);": 1,
    "        _burn(owner, shares);": 2,
    "        shares = innerBefore;": 1,
    "        shares = innerBurned;": 1,
}
for anchor, expected in checks.items():
    count = s.count(anchor)
    if count != expected:
        raise SystemExit(f"ERROR: structural post-state mismatch for {anchor!r}: expected {expected}, got {count}")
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
assert_hash "$SANDBOX/$INTERFACE_REL" "$EXPECTED_INTERFACE_HASH" 'copied interface'
assert_hash "$SANDBOX/$FACTORY_REL" "$EXPECTED_FACTORY_HASH" 'copied factory'
assert_hash "$SANDBOX/lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol" "$EXPECTED_ERC20_HASH" 'copied OpenZeppelin ERC20'
assert_hash "$SANDBOX/lib/openzeppelin-contracts/contracts/token/ERC20/extensions/ERC4626.sol" "$EXPECTED_ERC4626_HASH" 'copied OpenZeppelin ERC4626'
assert_hash "$SANDBOX/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol" "$EXPECTED_SAFE_ERC20_HASH" 'copied OpenZeppelin SafeERC20'
assert_hash "$SANDBOX/lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol" "$EXPECTED_REENTRANCY_HASH" 'copied OpenZeppelin ReentrancyGuard'

assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:SynchronousTerminal4626" abi --json 2>"$RESULT_DIR/logs/child-abi.log" \
        | jq -cS . >"$CHILD_ABI_SNAPSHOT"
)
assert_hash "$CHILD_ABI_SNAPSHOT" "$EXPECTED_CHILD_ABI_HASH" 'normalized child ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:SynchronousTerminal4626Factory" abi --json \
        2>"$RESULT_DIR/logs/factory-abi.log" | jq -cS . >"$FACTORY_ABI_SNAPSHOT"
)
assert_hash "$FACTORY_ABI_SNAPSHOT" "$EXPECTED_FACTORY_ABI_HASH" 'normalized factory ABI'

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
printf 'interface_sha256\t%s\nfactory_sha256\t%s\nfoundry_sha256\t%s\nerc20_sha256\t%s\nerc4626_sha256\t%s\nsafe_erc20_sha256\t%s\nreentrancy_guard_sha256\t%s\nchild_abi_sha256\t%s\nfactory_abi_sha256\t%s\n' \
    "$EXPECTED_INTERFACE_HASH" "$EXPECTED_FACTORY_HASH" "$EXPECTED_FOUNDRY_HASH" "$EXPECTED_ERC20_HASH" \
    "$EXPECTED_ERC4626_HASH" "$EXPECTED_SAFE_ERC20_HASH" "$EXPECTED_REENTRANCY_HASH" \
    "$EXPECTED_CHILD_ABI_HASH" "$EXPECTED_FACTORY_ABI_HASH" >>"$META"
printf 'command\tSYNCHRONOUS_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path %s -vvv\n' \
    "$TEST_PATH" >>"$META"
printf 'structural_poststate\tone explicit authenticatedInnerShares() getter returning totalSupply(); no stored word or assignment; one deposit mint and two exit burns\n' \
    >>"$META"
printf 'scope\tderived getter source/off-by-one; mint/burn omit duplicate amount recipient and order; donated physical substitution; removed slot-5 write; zero-output retirement; physical/native/final-recipient guards\n' \
    >>"$META"
printf '== synchronous authenticated-share post-edit mutation campaign ==\ncanonical: %s\nsandbox: %s\n' \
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

GETTER=$'    function authenticatedInnerShares() public view override returns (uint256) {\n        return totalSupply();\n    }'
DEPOSIT_COMMIT=$'        shares = innerBefore;\n        _mint(receiver, shares);\n        emit Deposit(msg.sender, receiver, assets, shares);'
WITHDRAW_COMMIT=$'        _burn(owner, shares);\n        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
REDEEM_COMMIT=$'        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'

run_mutant getter_constant_zero 'derived getter is constant zero' 1 "$GETTER" \
    $'    function authenticatedInnerShares() public pure override returns (uint256) {\n        return 0;\n    }'
run_mutant getter_off_by_one 'derived getter adds one to total supply' 1 \
    '        return totalSupply();' '        return totalSupply() == 0 ? 0 : totalSupply() + 1;'
run_mutant getter_uses_total_physical 'derived getter substitutes donated physical venue shares' 1 "$GETTER" \
    $'    function authenticatedInnerShares() public view override returns (uint256) {\n        return IExternalVenue4626(venue).balanceOf(address(this));\n    }'

run_mutant deposit_mint_omitted 'deposit omits outer-share mint' 1 \
    '        _mint(receiver, shares);' '        // MUTANT: outer-share mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints outer shares twice' 1 \
    '        _mint(receiver, shares);' $'        _mint(receiver, shares);\n        _mint(receiver, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal-asset amount' 1 \
    '        _mint(receiver, shares);' '        _mint(receiver, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to payer instead of beneficiary' 1 \
    '        _mint(receiver, shares);' '        _mint(msg.sender, shares);'
run_mutant deposit_uses_total_physical 'deposit substitutes donated physical total for measured operation delta' 1 \
    '        (balanceOk, innerBefore) = _measureInnerIncrease(innerBefore);' \
    '        (balanceOk, innerBefore) = _venueBalance();'
run_mutant deposit_mint_after_outer_event 'deposit mints after its outer Deposit event' 1 "$DEPOSIT_COMMIT" \
    $'        shares = innerBefore;\n        emit Deposit(msg.sender, receiver, assets, shares);\n        _mint(receiver, shares);'
run_mutant removed_slot_5_sstore 'deposit writes the removed authenticated mirror storage slot' 1 \
    $'        shares = innerBefore;\n        _mint(receiver, shares);' \
    $'        shares = innerBefore;\n        _mint(receiver, shares);\n        assembly ("memory-safe") { sstore(5, shares) }'

run_mutant withdraw_burn_omitted 'withdraw omits outer-share burn' 1 "$WITHDRAW_COMMIT" \
    $'        // MUTANT: outer-share burn omitted.\n        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant withdraw_burn_duplicated 'withdraw burns outer shares twice' 1 "$WITHDRAW_COMMIT" \
    $'        _burn(owner, shares);\n        _burn(owner, shares);\n        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant withdraw_burn_wrong_amount 'withdraw burns terminal-asset amount' 1 "$WITHDRAW_COMMIT" \
    $'        _burn(owner, assets);\n        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant withdraw_burn_wrong_recipient 'withdraw burns from receiver instead of owner' 1 "$WITHDRAW_COMMIT" \
    $'        _burn(receiver, shares);\n        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant withdraw_burn_after_delivery 'withdraw delivers assets before retiring rights' 1 "$WITHDRAW_COMMIT" \
    $'        _sendExact(token, receiver, assets);\n        _burn(owner, shares);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant withdraw_burn_after_outer_event 'withdraw burns after its outer Withdraw event' 1 "$WITHDRAW_COMMIT" \
    $'        _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);\n        _burn(owner, shares);'

run_mutant redeem_burn_omitted 'redeem omits outer-share burn' 1 "$REDEEM_COMMIT" \
    $'        // MUTANT: outer-share burn omitted.\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant redeem_burn_duplicated 'redeem burns outer shares twice' 1 "$REDEEM_COMMIT" \
    $'        _burn(owner, shares);\n        _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant redeem_burn_wrong_amount 'redeem burns one fewer outer share' 1 "$REDEEM_COMMIT" \
    $'        _burn(owner, shares - 1);\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant redeem_burn_wrong_recipient 'redeem burns from receiver instead of owner' 1 "$REDEEM_COMMIT" \
    $'        _burn(receiver, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant zero_output_redeem_skips_retirement 'zero-output redeem skips its outer-share retirement' 1 "$REDEEM_COMMIT" \
    $'        if (assets != 0) _burn(owner, shares);\n        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant redeem_burn_after_delivery 'redeem delivers assets before retiring rights' 1 "$REDEEM_COMMIT" \
    $'        if (assets != 0) _sendExact(token, receiver, assets);\n        _burn(owner, shares);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);'
run_mutant redeem_burn_after_outer_event 'redeem burns after its outer Withdraw event' 1 "$REDEEM_COMMIT" \
    $'        if (assets != 0) _sendExact(token, receiver, assets);\n        emit Withdraw(msg.sender, receiver, owner, assets, shares);\n        _burn(owner, shares);'

run_mutant authenticated_value_physical_guard_removed 'authenticated value ignores physical backing below rights' 1 \
    $'        (bool balanceOk, uint256 physical) = _venueBalance();\n        if (!balanceOk || physical < authenticated) return (false, 0);' \
    $'        (bool balanceOk, uint256 physical) = _venueBalance();\n        if (!balanceOk) return (false, 0);'
run_mutant convert_physical_guard_removed 'convertToAssets ignores physical backing below rights' 1 \
    $'        uint256 authenticated = totalSupply();\n        (bool physicalOk, uint256 physical) = _venueBalance();\n        if (!physicalOk || physical < authenticated) revert AuthenticatedValueUnavailable();\n        (bool previewOk, uint256 value) = _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, shares);' \
    $'        uint256 authenticated = totalSupply();\n        (bool physicalOk, uint256 physical) = _venueBalance();\n        if (!physicalOk) revert AuthenticatedValueUnavailable();\n        (bool previewOk, uint256 value) = _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, shares);'
run_mutant preview_withdraw_physical_guard_removed 'previewWithdraw ignores physical backing below rights' 1 \
    $'        uint256 authenticated = totalSupply();\n        (bool physicalOk, uint256 physical) = _venueBalance();\n        if (!physicalOk || physical < authenticated) revert AuthenticatedValueUnavailable();\n        (bool previewOk, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.previewWithdraw.selector, assets);' \
    $'        uint256 authenticated = totalSupply();\n        (bool physicalOk, uint256 physical) = _venueBalance();\n        if (!physicalOk) revert AuthenticatedValueUnavailable();\n        (bool previewOk, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.previewWithdraw.selector, assets);'
run_mutant max_redeem_physical_guard_removed 'maxRedeem ignores physical backing below rights' 1 \
    '        return physicalOk && physical >= authenticated ? balanceOf(owner) : 0;' \
    '        return physicalOk ? balanceOf(owner) : 0;'
run_mutant redeem_physical_guard_removed 'redeem ignores physical backing below rights' 1 \
    $'        (bool balanceOk, uint256 innerBefore) = _venueBalance();\n        if (!balanceOk || innerBefore < authenticatedBefore) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);\n        }\n        uint256 innerToRetire = shares;' \
    $'        (bool balanceOk, uint256 innerBefore) = _venueBalance();\n        if (!balanceOk) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);\n        }\n        uint256 innerToRetire = shares;'
run_mutant withdraw_native_delta_guard_removed 'withdraw accepts a short venue delivery' 1 \
    '        _requireIncrease(childBefore, childAfterVenue, assets);' \
    '        // MUTANT: venue-delivery delta guard omitted.'
run_mutant final_receiver_delta_guard_removed 'final delivery accepts a taxed receiver shortfall' 1 \
    '        _requireIncrease(receiverBefore, receiverAfter, amount);' \
    '        // MUTANT: receiver delta guard omitted.'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_hash "$SANDBOX_TARGET" "$EXPECTED_HASH" 'final restored sandbox source'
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
