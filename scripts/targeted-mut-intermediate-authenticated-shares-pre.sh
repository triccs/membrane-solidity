#!/usr/bin/env bash
# Pre-edit L7 campaign for the stored IntermediateSettlement4626 authenticated-share mirror.
set -euo pipefail
export LC_ALL=C LANG=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/IntermediateSettlement4626.sol'
TEST_PATH='test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/IIntermediateSettlement4626.sol'
VENUE_INTERFACE_REL='contracts/interfaces/IIntermediateSettlementVenue.sol'
CONVERTER_INTERFACE_REL='contracts/interfaces/IIntermediateConverter.sol'
FACTORY_REL='contracts/vaults/IntermediateSettlement4626Factory.sol'
LEDGER_REL='contracts/vaults/AsyncExitLedger.sol'
LEDGER_INTERFACE_REL='contracts/interfaces/IAsyncExitLedger.sol'
EXTERNAL_VENUE_INTERFACE_REL='contracts/interfaces/IExternalVenue4626.sol'
EXPECTED_HASH='effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476'
EXPECTED_TEST_HASH='fbd7b248c7a04e35b78f1ba7ec897be2cf9352594b216a622dc0183a0ffb3909'
EXPECTED_INTERFACE_HASH='5a56a3124857d35a4808f81792d83a6980fbe6b728934dd9ee0e76ab3b914a0e'
EXPECTED_VENUE_INTERFACE_HASH='42a0835f6a5f76f8f505a00ce0f4b2311ede0f4421197b41406ded66a07018e8'
EXPECTED_CONVERTER_INTERFACE_HASH='ff362e96d387ea9bf4610992de5b411d99c60fada90c84f4a231b81598140fbb'
EXPECTED_FACTORY_HASH='d980868b3aaf66ad47f89b3c6d6f805cba1402bdd00a9952379cb6e9c8140d40'
EXPECTED_LEDGER_HASH='4e6bc0035a9dfda40480984642c7be0ec572d35401f60f6a1e60acee9c698018'
EXPECTED_LEDGER_INTERFACE_HASH='53489cf53778d015e83d9d69a9e6241cdc572f9bbe48ad7b94a1665f522e7f12'
EXPECTED_EXTERNAL_VENUE_INTERFACE_HASH='b81372f34d827ec14c0130c24f2666489b15d035ca03ceb8cb821db69aa50343'
EXPECTED_FOUNDRY_HASH='e9474316ed6eddeabef8c020b20a568237c6757913ff2da9ba4e095c1325818d'
EXPECTED_FOUNDRY_LOCK_HASH='0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f'
EXPECTED_REMAPPINGS_HASH='2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51'
EXPECTED_OPENZEPPELIN_TREE_HASH='7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a'
EXPECTED_FORGE_STD_TREE_HASH='a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5'
EXPECTED_ERC20_HASH='50f34ae16a067a41c2c1091445d11d63788e54c717677cb6d6b0e4cdea2ad21d'
EXPECTED_ERC4626_HASH='e4753424e90eaba391e8ba78bc86c32cf2a38497a2211061f017ae5e93abc08a'
EXPECTED_SAFE_ERC20_HASH='2a29d6f5e9789cd48c1630fa7fa9b870316bf88e53f0a5af7882fe09610ca1eb'
EXPECTED_REENTRANCY_HASH='94e409e8f6e3184236651a6cc2b1a6a3ea0f0a25eb85b71e524ad5791bb2fbc8'
EXPECTED_MATH_HASH='bdfdbe133991c0c78042957ff5cd97167926fcaf6d15664f3835a076cb066457'
EXPECTED_CHILD_ABI_HASH='bfd66120821d10078077d500ace2588c3e1589ccc659f53cb3fb02bf518bf2d1'
EXPECTED_FACTORY_ABI_HASH='41bb4da752bbffa925ce4f60eb18a2282d4df3185bcee9d0131b4c139d108d52'
EXPECTED_STORAGE_LAYOUT_HASH='d2ead34cef3db9b807f4f5c95a628822c547039ef863b259b9932c70301a108a'
EXPECTED_CHILD_CREATION_SIZE=26303
EXPECTED_CHILD_RUNTIME_SIZE=17077
EXPECTED_FACTORY_CREATION_SIZE=30868
EXPECTED_FACTORY_RUNTIME_SIZE=3545
EXPECTED_TESTS=26
EXPECTED_MUTANTS=98
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-intermediate-authenticated-shares-pre.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-intermediate-authenticated-shares-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/IntermediateAuthenticatedSharesDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/IntermediateSettlement4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
PERSIST_DIR="$ROOT/mutation_campaign/IntermediateAuthenticatedSharesDerivationPre"
mkdir -p "$RESULT_DIR/diffs" "$RESULT_DIR/logs" "$RESULT_DIR/mutants"

hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
hash_tree() {
    python3 - "$1" <<'PY'
from pathlib import Path
import hashlib, sys
root = Path(sys.argv[1])
h = hashlib.sha256()
for path in sorted((p for p in root.rglob("*") if p.is_file()), key=lambda p: p.relative_to(root).as_posix()):
    h.update(path.relative_to(root).as_posix().encode())
    h.update(b"\0")
    h.update(path.read_bytes())
    h.update(b"\0")
print(h.hexdigest())
PY
}
assert_hash() {
    local path="$1" expected="$2" label="$3" actual
    actual="$(hash_file "$path")"
    [[ "$actual" == "$expected" ]] || { printf 'ERROR: %s hash drift: %s\n' "$label" "$actual" >&2; exit 3; }
}
assert_tree_hash() {
    local path="$1" expected="$2" label="$3" actual
    actual="$(hash_tree "$path")"
    [[ "$actual" == "$expected" ]] || { printf 'ERROR: %s tree hash drift: %s\n' "$label" "$actual" >&2; exit 3; }
}
RUNNER_HASH="$(hash_file "$RUNNER")"

assert_canonical() {
    assert_hash "$CANONICAL_TARGET" "$EXPECTED_HASH" 'canonical target'
    assert_hash "$CANONICAL_TEST" "$EXPECTED_TEST_HASH" 'focused test'
    assert_hash "$ROOT/$INTERFACE_REL" "$EXPECTED_INTERFACE_HASH" 'child interface'
    assert_hash "$ROOT/$VENUE_INTERFACE_REL" "$EXPECTED_VENUE_INTERFACE_HASH" 'venue interface'
    assert_hash "$ROOT/$CONVERTER_INTERFACE_REL" "$EXPECTED_CONVERTER_INTERFACE_HASH" 'converter interface'
    assert_hash "$ROOT/$FACTORY_REL" "$EXPECTED_FACTORY_HASH" 'factory'
    assert_hash "$ROOT/$LEDGER_REL" "$EXPECTED_LEDGER_HASH" 'ledger'
    assert_hash "$ROOT/$LEDGER_INTERFACE_REL" "$EXPECTED_LEDGER_INTERFACE_HASH" 'ledger interface'
    assert_hash "$ROOT/$EXTERNAL_VENUE_INTERFACE_REL" "$EXPECTED_EXTERNAL_VENUE_INTERFACE_HASH" 'external venue interface'
    assert_hash "$ROOT/foundry.toml" "$EXPECTED_FOUNDRY_HASH" 'foundry.toml'
    assert_hash "$ROOT/foundry.lock" "$EXPECTED_FOUNDRY_LOCK_HASH" 'foundry.lock'
    assert_hash "$ROOT/remappings.txt" "$EXPECTED_REMAPPINGS_HASH" 'remappings.txt'
    assert_tree_hash "$ROOT/lib/openzeppelin-contracts/contracts" "$EXPECTED_OPENZEPPELIN_TREE_HASH" 'OpenZeppelin contracts'
    assert_tree_hash "$ROOT/lib/forge-std/src" "$EXPECTED_FORGE_STD_TREE_HASH" 'forge-std src'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol" "$EXPECTED_ERC20_HASH" 'OpenZeppelin ERC20'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/extensions/ERC4626.sol" "$EXPECTED_ERC4626_HASH" 'OpenZeppelin ERC4626'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol" "$EXPECTED_SAFE_ERC20_HASH" 'OpenZeppelin SafeERC20'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol" "$EXPECTED_REENTRANCY_HASH" 'OpenZeppelin ReentrancyGuard'
    assert_hash "$ROOT/lib/openzeppelin-contracts/contracts/utils/math/Math.sol" "$EXPECTED_MATH_HASH" 'OpenZeppelin Math'
    [[ "$(hash_file "$RUNNER")" == "$RUNNER_HASH" ]] || { printf 'ERROR: runner changed during campaign.\n' >&2; exit 3; }
}

assert_no_compiler_active() {
    local status output
    command -v pgrep >/dev/null 2>&1 || { printf 'ERROR: pgrep required.\n' >&2; exit 3; }
    if output="$(pgrep -alf '(^|/)(forge|solc)(-[^ /]+)?([[:space:]]|$)' 2>&1)"; then
        status=0
    else
        status=$?
    fi
    [[ "$status" -eq 1 ]] || {
        [[ "$status" -eq 0 ]] && printf 'ERROR: another forge/solc process is active:\n%s\n' "$output" >&2
        [[ "$status" -ne 0 ]] && printf 'ERROR: could not inspect forge/solc processes:\n%s\n' "$output" >&2
        exit 3
    }
}

cleanup() {
    [[ ! -f "$ORIGINAL_TARGET" || ! -d "$(dirname "$SANDBOX_TARGET")" ]] || cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

assert_canonical
python3 - "$CANONICAL_TARGET" <<'PY'
from pathlib import Path
import re, sys
s = Path(sys.argv[1]).read_text()
if len(re.findall(r"\buint256\s+public\s+override\s+authenticatedInnerShares\s*;", s)) != 1:
    raise SystemExit("ERROR: pre-state must contain exactly one stored authenticatedInnerShares word")
checks = {
    "        authenticatedInnerShares += shares;": 1,
    "        _mint(controller, shares);": 1,
    "        authenticatedInnerShares -= shares;": 1,
    "        _burn(controller, shares);": 1,
}
for anchor, expected in checks.items():
    if s.count(anchor) != expected:
        raise SystemExit(f"ERROR: structural pre-state mismatch for {anchor!r}")
PY
assert_no_compiler_active

mkdir -p "$SANDBOX/contracts/vaults" "$SANDBOX/contracts/interfaces"
for file in \
    "$TARGET_REL" \
    "$FACTORY_REL" \
    "$LEDGER_REL" \
    "$INTERFACE_REL" \
    "$VENUE_INTERFACE_REL" \
    "$CONVERTER_INTERFACE_REL" \
    "$LEDGER_INTERFACE_REL" \
    'contracts/interfaces/IExternalVenue4626.sol'
do
    cp "$ROOT/$file" "$SANDBOX/$file"
done
ln -s "$ROOT/lib" "$SANDBOX/lib"
mkdir -p "$SANDBOX/test"
cp "$CANONICAL_TEST" "$SANDBOX/$TEST_PATH"
for file in foundry.toml remappings.txt foundry.lock; do [[ ! -f "$ROOT/$file" ]] || cp "$ROOT/$file" "$SANDBOX/$file"; done
cp "$SANDBOX_TARGET" "$ORIGINAL_TARGET"
cp "$RUNNER" "$RESULT_DIR/targeted-mut-intermediate-authenticated-shares-pre.sh"
cp "$SANDBOX/$TEST_PATH" "$RESULT_DIR/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol"
assert_hash "$ORIGINAL_TARGET" "$EXPECTED_HASH" 'copied source'

assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:IntermediateSettlement4626" abi --json 2>"$RESULT_DIR/logs/child-abi.log" \
        | jq -cS . >"$RESULT_DIR/IntermediateSettlement4626.abi.normalized.json"
)
assert_hash "$RESULT_DIR/IntermediateSettlement4626.abi.normalized.json" "$EXPECTED_CHILD_ABI_HASH" 'child ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:IntermediateSettlement4626Factory" abi --json 2>"$RESULT_DIR/logs/factory-abi.log" \
        | jq -cS . >"$RESULT_DIR/IntermediateSettlement4626Factory.abi.normalized.json"
)
assert_hash "$RESULT_DIR/IntermediateSettlement4626Factory.abi.normalized.json" "$EXPECTED_FACTORY_ABI_HASH" 'factory ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:IntermediateSettlement4626" storage-layout --json \
        2>"$RESULT_DIR/logs/storage-layout.log" | jq -cS . >"$RESULT_DIR/IntermediateSettlement4626.storage-layout.normalized.json"
)
assert_hash "$RESULT_DIR/IntermediateSettlement4626.storage-layout.normalized.json" "$EXPECTED_STORAGE_LAYOUT_HASH" 'storage layout'

byte_size() {
    python3 - "$1" <<'PY'
import sys
s = open(sys.argv[1]).read().strip()
if s.startswith("0x"): s = s[2:]
if len(s) % 2: raise SystemExit(1)
print(len(s) // 2)
PY
}
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:IntermediateSettlement4626" bytecode >"$RESULT_DIR/child.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:IntermediateSettlement4626" deployedBytecode >"$RESULT_DIR/child.runtime"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:IntermediateSettlement4626Factory" bytecode >"$RESULT_DIR/factory.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:IntermediateSettlement4626Factory" deployedBytecode >"$RESULT_DIR/factory.runtime"
)
[[ "$(byte_size "$RESULT_DIR/child.bytecode")" -eq "$EXPECTED_CHILD_CREATION_SIZE" ]] || { printf 'ERROR: child creation size drift.\n' >&2; exit 3; }
[[ "$(byte_size "$RESULT_DIR/child.runtime")" -eq "$EXPECTED_CHILD_RUNTIME_SIZE" ]] || { printf 'ERROR: child runtime size drift.\n' >&2; exit 3; }
[[ "$(byte_size "$RESULT_DIR/factory.bytecode")" -eq "$EXPECTED_FACTORY_CREATION_SIZE" ]] || { printf 'ERROR: factory creation size drift.\n' >&2; exit 3; }
[[ "$(byte_size "$RESULT_DIR/factory.runtime")" -eq "$EXPECTED_FACTORY_RUNTIME_SIZE" ]] || { printf 'ERROR: factory runtime size drift.\n' >&2; exit 3; }

apply_exact_count() {
    local file="$1" expected="$2" find="$3" replacement="$4"
    python3 - "$file" "$expected" "$find" "$replacement" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); expected = int(sys.argv[2]); find = sys.argv[3]; repl = sys.argv[4]
s = p.read_text(); count = s.count(find)
if count != expected: raise SystemExit(f"anchor count for {find!r}: expected {expected}, got {count}")
p.write_text(s.replace(find, repl))
PY
}

run_focused() {
    local log="$1"
    assert_no_compiler_active
    (cd "$SANDBOX" && INTERMEDIATE_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vvv) >"$log" 2>&1
}

compiler_succeeded() {
    local log="$1"
    ! grep -Eq 'Compiler run failed|Error: Compilation failed|^Error \([0-9]+\):' "$log" &&
        grep -Eq 'Solc [^ ]+ finished|Compiler run successful|No files changed, compilation skipped' "$log"
}

assert_exact_test_total() {
    python3 - "$1" "$EXPECTED_TESTS" <<'PY'
from pathlib import Path
import re, sys
text = Path(sys.argv[1]).read_text(); expected = int(sys.argv[2])
matches = re.findall(r"Suite result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) skipped;", text)
if len(matches) != 1: raise SystemExit(1)
passed, failed, skipped = map(int, matches[0])
if passed + failed + skipped != expected: raise SystemExit(1)
PY
}

BASELINE="$RESULT_DIR/logs/baseline.log"
run_focused "$BASELINE"
compiler_succeeded "$BASELINE" || { printf 'ERROR: baseline did not compile successfully.\n' >&2; exit 3; }
assert_exact_test_total "$BASELINE" || { printf 'ERROR: baseline test count mismatch.\n' >&2; exit 3; }
grep -q "Suite result: ok. $EXPECTED_TESTS passed; 0 failed; 0 skipped;" "$BASELINE" || {
    printf 'ERROR: baseline focused suite failed.\n' >&2; exit 3;
}

printf 'id\tstatus\tmutation\n' >"$SUMMARY"
KILLED=0; SURVIVED=0; ERRORS=0; ATTEMPTED=0
run_mutant() {
    local id="$1" description="$2" expected="$3" find="$4" replacement="$5"
    local expected2="${6:-}" find2="${7:-}" replacement2="${8:-}"
    local log="$RESULT_DIR/logs/$id.log" setup="$RESULT_DIR/logs/$id.setup.log" ds=0
    ATTEMPTED=$((ATTEMPTED + 1))
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exact_count "$SANDBOX_TARGET" "$expected" "$find" "$replacement" >"$setup" 2>&1; then
        printf 'SETUP-FAIL %-43s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1)); return
    fi
    if [[ "$#" -eq 8 ]] && ! apply_exact_count "$SANDBOX_TARGET" "$expected2" "$find2" "$replacement2" >>"$setup" 2>&1; then
        printf 'SETUP-FAIL %-43s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1)); return
    fi
    cp "$SANDBOX_TARGET" "$RESULT_DIR/mutants/$id.sol"
    diff -u "$ORIGINAL_TARGET" "$SANDBOX_TARGET" >"$RESULT_DIR/diffs/$id.diff" || ds=$?
    if [[ "$ds" -ne 1 ]]; then
        printf 'SETUP-FAIL %-43s invalid diff\n' "$id"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1)); return
    fi
    local status
    if run_focused "$log"; then status=0; else status=$?; fi
    if ! compiler_succeeded "$log" || ! assert_exact_test_total "$log"; then
        printf 'RUN-ERROR  %-43s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1))
    elif [[ "$status" -eq 0 ]]; then
        printf 'SURVIVED   %-43s %s\n' "$id" "$description"; printf '%s\tSURVIVED\t%s\n' "$id" "$description" >>"$SUMMARY"; SURVIVED=$((SURVIVED + 1))
    elif grep -Eq '^\[FAIL:|Suite result: FAILED|Failing tests:|Encountered [0-9]+ failing test' "$log"; then
        printf 'KILLED     %-43s %s\n' "$id" "$description"; printf '%s\tKILLED\t%s\n' "$id" "$description" >>"$SUMMARY"; KILLED=$((KILLED + 1))
    else
        printf 'RUN-ERROR  %-43s %s\n' "$id" "$description"; printf '%s\tERROR\t%s\n' "$id" "$description" >>"$SUMMARY"; ERRORS=$((ERRORS + 1))
    fi
    assert_canonical
}

DEPOSIT_COMMIT=$'        authenticatedInnerShares += shares;\n        _mint(controller, shares);\n        emit Deposit(controller, controller, assets, shares);'
REQUEST_PAIR=$'        authenticatedInnerShares -= shares;\n        _burn(controller, shares);'
REQUEST_EVENT='        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis, remainingClaim);'
CLAIM_EVENT=$'        emit IntermediateClaimed(\n            ticketId, requestId, msg.sender, nextProgressIndex, afterRemaining, intermediateReceipt, terminal, settled\n        );'
CONVERT_EVENT='        emit IntermediateConverted(ticketId, msg.sender, units, terminalReceipt, outstanding - units, settled);'

run_mutant deposit_mirror_resets_prior_rights 'deposit discards previously authenticated rights' 1 '        authenticatedInnerShares += shares;' $'        authenticatedInnerShares = 0;\n        authenticatedInnerShares += shares;'
run_mutant total_assets_uses_physical 'totalAssets counts donated physical shares' 1 '        uint256 authenticated = authenticatedInnerShares;' '        uint256 authenticated = _checkedVenueBalance();'
run_mutant deposit_mirror_omitted 'deposit omits mirror increase' 1 '        authenticatedInnerShares += shares;' '        // MUTANT: mirror increase omitted.'
run_mutant deposit_mirror_duplicated 'deposit increases mirror twice' 1 '        authenticatedInnerShares += shares;' $'        authenticatedInnerShares += shares;\n        authenticatedInnerShares += shares;'
run_mutant deposit_mirror_wrong_amount 'deposit increases mirror by terminal assets' 1 '        authenticatedInnerShares += shares;' '        authenticatedInnerShares += assets;'
run_mutant deposit_mirror_uses_physical_total 'deposit assigns donated physical total' 1 '        authenticatedInnerShares += shares;' '        authenticatedInnerShares = innerAfter;'
run_mutant deposit_mint_omitted 'deposit omits outer mint' 1 '        _mint(controller, shares);' '        // MUTANT: outer mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints twice' 1 '        _mint(controller, shares);' $'        _mint(controller, shares);\n        _mint(controller, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal assets' 1 '        _mint(controller, shares);' '        _mint(controller, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to child' 1 '        _mint(controller, shares);' '        _mint(address(this), shares);'
run_mutant deposit_pair_reversed 'deposit supply commits before mirror' 1 $'        authenticatedInnerShares += shares;\n        _mint(controller, shares);' $'        _mint(controller, shares);\n        authenticatedInnerShares += shares;'
run_mutant deposit_announce_before_commits 'deposit announces before rights commits' 1 "$DEPOSIT_COMMIT" $'        emit Deposit(controller, controller, assets, shares);\n        authenticatedInnerShares += shares;\n        _mint(controller, shares);'
run_mutant deposit_backing_guard_removed 'deposit accepts callback-created active-share deficit' 1 $'        if (innerBefore < authenticatedInnerShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedInnerShares);\n        }\n        token.forceApprove(venue, assets);' $'        // MUTANT: post-transfer backing guard omitted.\n        token.forceApprove(venue, assets);'
run_mutant deposit_inner_growth_guard_removed 'deposit accepts zero venue shares' 1 '        if (innerAfter <= innerBefore) revert InvalidInnerShareDelta(type(uint256).max, 0);' '        // MUTANT: positive venue-share delta guard omitted.'

run_mutant request_mirror_omitted 'request omits mirror retirement' 1 '        authenticatedInnerShares -= shares;' '        // MUTANT: mirror retirement omitted.'
run_mutant request_mirror_duplicated 'request retires mirror twice' 1 '        authenticatedInnerShares -= shares;' $'        authenticatedInnerShares -= shares;\n        authenticatedInnerShares -= shares;'
run_mutant request_mirror_wrong_amount 'request retires one fewer mirror unit' 1 '        authenticatedInnerShares -= shares;' '        authenticatedInnerShares -= shares - 1;'
run_mutant request_mirror_uses_physical_total 'request assigns post-retirement physical total' 1 '        authenticatedInnerShares -= shares;' '        authenticatedInnerShares = innerAfter;'
run_mutant request_burn_omitted 'request omits outer burn' 1 '        _burn(controller, shares);' '        // MUTANT: outer burn omitted.'
run_mutant request_burn_duplicated 'request burns twice' 1 '        _burn(controller, shares);' $'        _burn(controller, shares);\n        _burn(controller, shares);'
run_mutant request_burn_wrong_amount 'request burns one fewer share' 1 '        _burn(controller, shares);' '        _burn(controller, shares - 1);'
run_mutant request_burn_wrong_recipient 'request burns child balance' 1 '        _burn(controller, shares);' '        _burn(address(this), shares);'
run_mutant request_pair_reversed 'request supply commits before mirror' 1 "$REQUEST_PAIR" $'        _burn(controller, shares);\n        authenticatedInnerShares -= shares;'
run_mutant request_retired_delta_guard_removed 'request accepts short venue-share retirement' 1 '        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);' '        // MUTANT: exact retirement guard omitted.'
run_mutant request_backing_guard_removed 'request accepts active-share deficit' 1 $'        if (innerBefore < authenticatedInnerShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedInnerShares);\n        }\n        IERC20 terminalToken' $'        // MUTANT: request backing guard omitted.\n        IERC20 terminalToken'
run_mutant request_child_terminal_guard_removed 'request permits child terminal balance mutation' 1 $'        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));\n        _requireUnchanged(intermediateToken, childIntermediateBefore, intermediateToken.balanceOf(address(this)));' $'        // MUTANT: child terminal guard omitted.\n        _requireUnchanged(intermediateToken, childIntermediateBefore, intermediateToken.balanceOf(address(this)));'
run_mutant request_child_intermediate_guard_removed 'request permits child intermediate balance mutation' 1 '        _requireUnchanged(intermediateToken, childIntermediateBefore, intermediateToken.balanceOf(address(this)));' '        // MUTANT: child intermediate guard omitted.'
run_mutant request_controller_terminal_guard_removed 'request permits controller terminal balance mutation' 1 $'        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));\n        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));' $'        // MUTANT: controller terminal guard omitted.\n        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));'
run_mutant request_controller_intermediate_guard_removed 'request permits controller intermediate balance mutation' 1 $'        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));\n\n        (uint256 remainingClaim, bool terminal)' $'        // MUTANT: controller intermediate guard omitted.\n\n        (uint256 remainingClaim, bool terminal)'
run_mutant request_replay_guard_removed 'request reuses a native request id' 1 '        if (nativeRequestUsed[requestId]) revert NativeRequestAlreadyUsed(requestId);' '        // MUTANT: native request replay guard omitted.'
run_mutant request_opening_guard_removed 'request accepts terminal or zero-remaining native work' 1 '        if (remainingClaim == 0 || terminal) revert NativeRequestNotOpened(requestId, remainingClaim, terminal);' '        // MUTANT: opening-status guard omitted.'
run_mutant request_epoch_not_incremented 'request leaves epoch unchanged' 1 '        uint256 epoch = ++requestEpoch;' '        uint256 epoch = requestEpoch;'
run_mutant request_external_key_omits_epoch 'request provenance key omits epoch' 1 '        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, requestId, epoch));' '        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, requestId));'
run_mutant request_wrong_beneficiary 'ledger assigns pending right to venue' 1 '            beneficiary: controller,' '            beneficiary: venue,'
run_mutant request_wrong_retired_units 'ledger records remaining claim instead of retired shares' 1 '            retiredReceiptUnits: shares,' '            retiredReceiptUnits: remainingClaim,'
run_mutant request_wrong_reserved_basis 'ledger records retired shares as basis' 1 '            reservedPrincipalBasis: reservedPrincipalBasis,' '            reservedPrincipalBasis: shares,'
run_mutant request_wrong_external_key 'ledger loses request provenance key' 1 '            externalKey: externalKey,' '            externalKey: bytes32(0),'
run_mutant request_immediate_receipt_nonzero 'ledger invents immediate terminal receipt' 1 '            immediateTerminalReceipt: 0,' '            immediateTerminalReceipt: 1,'
run_mutant request_ticket_open_after_burn 'request opens ledger after committed-rights retirement' 1 $'        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);\n\n        authenticatedInnerShares -= shares;\n        _burn(controller, shares);' $'        authenticatedInnerShares -= shares;\n        _burn(controller, shares);\n        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);'
run_mutant request_replay_not_committed 'request does not persist native request consumption' 1 '        nativeRequestUsed[requestId] = true;' '        // MUTANT: native request not consumed.'
run_mutant request_active_ticket_wrong 'request stores zero active ticket' 1 '        activeTicketId = ticketId;' '        activeTicketId = 0;'
run_mutant request_active_key_wrong 'request stores zero active key' 1 '        activeExternalKey = externalKey;' '        activeExternalKey = bytes32(0);'
run_mutant request_active_id_wrong 'request stores zero native id' 1 '        activeRequestId = requestId;' '        activeRequestId = 0;'
run_mutant request_active_remaining_wrong 'request stores retired shares as remaining' 1 '        activeRemainingClaim = remainingClaim;' '        activeRemainingClaim = shares;'
run_mutant request_announce_before_rights 'request announces before rights retirement' 1 '        authenticatedInnerShares -= shares;' $'        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis, remainingClaim);\n        authenticatedInnerShares -= shares;'
run_mutant request_announce_before_state 'request announces before replay and active state commits' 1 "$REQUEST_EVENT" '        // MUTANT: request announcement moved.' 1 $'        _burn(controller, shares);\n        nativeRequestUsed[requestId] = true;' $'        _burn(controller, shares);\n        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis, remainingClaim);\n        nativeRequestUsed[requestId] = true;'

run_mutant claim_before_state_guard_removed 'claim ignores native prestate drift' 1 $'        if (beforeRemaining != expectedRemaining || beforeTerminal) {\n            revert NativeRequestChanged(expectedRemaining, beforeRemaining, false, beforeTerminal);\n        }' '        // MUTANT: native prestate guard omitted.'
run_mutant claim_terminal_relation_removed 'claim accepts contradictory finality' 1 $'        if (afterTerminal != (afterRemaining == 0)) {\n            revert InvalidNativeTerminalState(afterRemaining, afterTerminal);\n        }' '        // MUTANT: terminal relation guard omitted.'
run_mutant claim_remaining_increase_guard_removed 'claim accepts increased remaining work' 1 '        if (afterRemaining > beforeRemaining) revert NativeRemainingIncreased(beforeRemaining, afterRemaining);' '        // MUTANT: remaining-increase guard omitted.'
run_mutant claim_objective_guard_removed 'claim accepts no objective progress' 1 '        if (afterRemaining == beforeRemaining) revert NoObjectiveProgress();' '        // MUTANT: objective-progress guard omitted.'
run_mutant claim_share_guard_removed 'claim permits active venue-share mutation' 1 $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n        uint256 childAfter' $'        // MUTANT: claim share guard omitted.\n        uint256 childAfter'
run_mutant claim_child_direction_removed 'claim permits child intermediate decrease' 1 $'        if (childAfter < childBefore) {\n            revert InvalidAssetDirection(intermediateAsset, childBefore, childAfter);\n        }' '        // MUTANT: child intermediate direction guard omitted.'
run_mutant claim_receipt_uses_total_child 'claim attributes preexisting donation as receipt' 1 '        intermediateReceipt = childAfter - childBefore;' '        intermediateReceipt = childAfter;'
run_mutant claim_controller_intermediate_guard_removed 'claim permits direct controller intermediate payment' 1 $'        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));\n        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));' $'        // MUTANT: controller intermediate guard omitted.\n        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));'
run_mutant claim_child_terminal_guard_removed 'claim permits child terminal mutation' 1 $'        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));\n        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));' $'        // MUTANT: claim child terminal guard omitted.\n        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));'
run_mutant claim_controller_terminal_guard_removed 'claim permits controller terminal mutation' 1 $'        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));\n\n        if (intermediateReceipt != 0)' $'        // MUTANT: claim controller terminal guard omitted.\n\n        if (intermediateReceipt != 0)'
run_mutant claim_receipt_record_omitted 'claim omits durable intermediate receipt' 1 '            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);' '            // MUTANT: intermediate receipt record omitted.'
run_mutant claim_outstanding_not_increased 'claim omits outstanding intermediate custody' 1 '            activeOutstandingIntermediate += intermediateReceipt;' '            // MUTANT: outstanding custody not increased.'
run_mutant claim_progress_not_advanced 'claim leaves progress index stale' 1 '        uint256 nextProgressIndex = progressIndex + 1;' '        uint256 nextProgressIndex = progressIndex;'
run_mutant claim_remaining_not_updated 'claim leaves active remaining stale' 1 '        activeRemainingClaim = afterRemaining;' '        // MUTANT: active remaining not updated.'
run_mutant claim_early_settlement 'claim settles at terminal despite outstanding intermediate' 1 '        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' '        if (terminal) settled = _settleAndClear(ticketId);'
run_mutant claim_announce_before_commits 'claim announces before ledger and active-state updates' 1 "$CLAIM_EVENT" '        // MUTANT: claim announcement moved.' 1 $'        if (intermediateReceipt != 0) {\n            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);' $'        emit IntermediateClaimed(ticketId, requestId, msg.sender, progressIndex + 1, afterRemaining, intermediateReceipt, afterTerminal, false);\n        if (intermediateReceipt != 0) {\n            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);'
run_mutant claim_announce_after_ledger_before_local_state 'claim announces after ledger receipt but before outstanding, progress, and remaining commits' 1 "$CLAIM_EVENT" '        // MUTANT: claim announcement moved before local state.' 1 $'            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);\n            activeOutstandingIntermediate += intermediateReceipt;' $'            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);\n            emit IntermediateClaimed(ticketId, requestId, msg.sender, progressIndex + 1, afterRemaining, intermediateReceipt, afterTerminal, false);\n            activeOutstandingIntermediate += intermediateReceipt;'
run_mutant claim_zero_receipt_announce_before_settle 'terminal zero-receipt claim announces before ledger settlement and active clear' 1 "$CLAIM_EVENT" $'        if (!(terminal && activeOutstandingIntermediate == 0)) {\n            emit IntermediateClaimed(\n                ticketId, requestId, msg.sender, nextProgressIndex, afterRemaining, intermediateReceipt, terminal, settled\n            );\n        }' 1 '        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' $'        if (terminal && activeOutstandingIntermediate == 0) {\n            emit IntermediateClaimed(\n                ticketId, requestId, msg.sender, nextProgressIndex, afterRemaining, intermediateReceipt, terminal, false\n            );\n            settled = _settleAndClear(ticketId);\n        }'

run_mutant convert_all_units_guard_removed 'conversion permits partial outstanding conversion' 1 '        if (units != outstanding) revert IntermediateMustConsumeAll(units, outstanding);' '        // MUTANT: all-outstanding conversion guard omitted.'
run_mutant convert_binding_guard_removed 'conversion ignores converter asset rebinding' 1 '        _requireConverterBinding();' '        // MUTANT: converter binding guard omitted.'
run_mutant convert_native_pre_guard_removed 'conversion ignores native state before converter call' 1 $'        _requireConverterBinding();\n        _requireNativeStateUnchanged();' $'        _requireConverterBinding();\n        // MUTANT: pre-conversion native state guard omitted.'
run_mutant convert_allowance_guard_removed 'conversion accepts lingering converter allowance' 1 '        if (allowanceAfter != 0) revert LingeringConverterAllowance(allowanceAfter);' '        // MUTANT: allowance-clear guard omitted.'
run_mutant convert_input_decrease_guard_removed 'conversion accepts short input consumption' 1 '        _requireDecrease(input, inputBefore, inputAfter, units);' '        // MUTANT: exact input consumption guard omitted.'
run_mutant convert_output_direction_removed 'conversion accepts output decrease' 1 '        if (outputAfter < outputBefore) revert InvalidAssetDirection(terminalAsset, outputBefore, outputAfter);' '        // MUTANT: output direction guard omitted.'
run_mutant convert_receipt_uses_total_child 'conversion attributes preexisting terminal donation' 1 '        terminalReceipt = outputAfter - outputBefore;' '        terminalReceipt = outputAfter;'
run_mutant convert_return_guard_removed 'conversion trusts mismatched returned output' 1 '        if (returnedOutput != terminalReceipt) revert ConverterReturnMismatch(returnedOutput, terminalReceipt);' '        // MUTANT: converter-return guard omitted.'
run_mutant convert_share_guard_removed 'conversion permits active venue-share mutation' 1 $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n        _requireNativeStateUnchanged();' $'        // MUTANT: conversion share guard omitted.\n        _requireNativeStateUnchanged();'
run_mutant convert_native_post_guard_removed 'conversion ignores native state after converter call' 1 $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n        _requireNativeStateUnchanged();' $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n        // MUTANT: post-conversion native state guard omitted.'
run_mutant convert_ledger_record_omitted 'conversion omits durable input/output accounting' 1 '        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);' '        // MUTANT: conversion record omitted.'
run_mutant convert_ledger_wrong_units 'conversion records one fewer consumed unit' 1 '        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);' '        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units - 1, terminalReceipt);'
run_mutant convert_ledger_wrong_output 'conversion records one fewer terminal receipt' 1 '        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);' '        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt - 1);'
run_mutant convert_outstanding_not_reduced 'conversion leaves outstanding custody live' 1 '        activeOutstandingIntermediate = outstanding - units;' '        activeOutstandingIntermediate = outstanding;'
run_mutant convert_send_omitted 'conversion does not deliver terminal receipt' 1 '        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);' '        // MUTANT: terminal delivery omitted.'
run_mutant convert_controller_input_guard_removed 'conversion permits controller intermediate mutation' 1 '        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));' '        // MUTANT: controller input guard omitted.'
run_mutant convert_controller_output_guard_removed 'conversion loses aggregate receiver exactness' 1 '        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);' '        // MUTANT: aggregate controller output guard omitted.'
run_mutant convert_settlement_omitted 'conversion never settles completed ticket' 1 '        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);' '        // MUTANT: conversion settlement omitted.'
run_mutant convert_announce_before_accounting 'conversion announces before ledger, delivery, and settlement' 1 "$CONVERT_EVENT" '        // MUTANT: conversion announcement moved.' 1 $'        unitsConsumed = units;\n        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);' $'        unitsConsumed = units;\n        emit IntermediateConverted(ticketId, msg.sender, units, terminalReceipt, outstanding, false);\n        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);'
run_mutant settle_ledger_omitted 'terminal clear omits durable ledger settlement' 1 '        IAsyncExitLedger(asyncExitLedger).settle(ticketId);' '        // MUTANT: ledger settlement omitted.'
run_mutant settle_ticket_not_cleared 'terminal clear leaves ticket active' 1 '        activeTicketId = 0;' '        // MUTANT: active ticket not cleared.'
run_mutant settle_key_not_cleared 'terminal clear leaves provenance key active' 1 '        activeExternalKey = bytes32(0);' '        // MUTANT: active external key not cleared.'
run_mutant settle_request_not_cleared 'terminal clear leaves request active' 1 '        activeRequestId = 0;' '        // MUTANT: active request id not cleared.'
run_mutant send_child_decrease_guard_removed 'delivery accepts child-side surcharge' 1 '        _requireDecrease(token, childBefore, token.balanceOf(address(this)), amount);' '        // MUTANT: child decrease guard omitted.'
run_mutant send_receiver_increase_guard_removed 'delivery accepts taxed receiver output' 1 '        _requireIncrease(token, receiverBefore, token.balanceOf(receiver), amount);' '        // MUTANT: receiver increase guard omitted.'

run_mutant max_deposit_backing_guard_removed 'maxDeposit reports capacity despite deficient backing' 1 '        if (!balanceOk || physical < authenticatedInnerShares) return 0;' '        if (!balanceOk) return 0;'
run_mutant max_deposit_equality_removed 'maxDeposit ignores mirror-supply corruption' 1 '        if (receiver != controller || !_runtimeMatches() || totalSupply() != authenticatedInnerShares) return 0;' '        if (receiver != controller || !_runtimeMatches()) return 0;'
run_mutant max_deposit_runtime_removed 'maxDeposit ignores runtime mutation' 1 '        if (receiver != controller || !_runtimeMatches() || totalSupply() != authenticatedInnerShares) return 0;' '        if (receiver != controller || totalSupply() != authenticatedInnerShares) return 0;'
run_mutant view_equality_removed 'authenticated views ignore mirror-supply corruption' 1 '        if (!_runtimeMatches() || totalSupply() != authenticatedInnerShares) revert AuthenticatedValueUnavailable();' '        if (!_runtimeMatches()) revert AuthenticatedValueUnavailable();'
run_mutant view_backing_guard_removed 'authenticated views ignore physical backing below rights' 1 $'        if (physical < authenticatedInnerShares) {\n            revert InsufficientAuthenticatedBacking(physical, authenticatedInnerShares);\n        }' '        // MUTANT: physical backing guard omitted.'
run_mutant deposit_runtime_guard_removed 'deposit loses typed runtime-mutation error' 1 $'        if (assets == 0) revert ZeroAssets();\n        _requireRuntime();\n        _requireShareInvariant();' $'        if (assets == 0) revert ZeroAssets();\n        _requireShareInvariant();'
run_mutant request_runtime_guard_removed 'request loses typed runtime-mutation error' 1 $'        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);\n        _requireRuntime();\n        _requireShareInvariant();' $'        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);\n        _requireShareInvariant();'
run_mutant claim_runtime_guard_removed 'claim loses typed runtime-mutation error' 1 $'        if (ticketId == 0) revert NoActiveRequest();\n        _requireRuntime();\n        requestId = activeRequestId;' $'        if (ticketId == 0) revert NoActiveRequest();\n        requestId = activeRequestId;'
run_mutant convert_runtime_guard_removed 'conversion loses typed runtime-mutation error' 1 $'        if (units != outstanding) revert IntermediateMustConsumeAll(units, outstanding);\n        _requireRuntime();\n        _requireConverterBinding();' $'        if (units != outstanding) revert IntermediateMustConsumeAll(units, outstanding);\n        _requireConverterBinding();'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical
printf '== result: ATTEMPTED=%d KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
{
    printf 'runner_sha256\t%s\n' "$RUNNER_HASH"
    printf 'target_sha256\t%s\n' "$EXPECTED_HASH"
    printf 'focused_test_sha256\t%s\n' "$EXPECTED_TEST_HASH"
    printf 'storage_layout_sha256\t%s\n' "$EXPECTED_STORAGE_LAYOUT_HASH"
    printf 'child_creation_size\t%d\n' "$EXPECTED_CHILD_CREATION_SIZE"
    printf 'child_runtime_size\t%d\n' "$EXPECTED_CHILD_RUNTIME_SIZE"
    printf 'factory_creation_size\t%d\n' "$EXPECTED_FACTORY_CREATION_SIZE"
    printf 'factory_runtime_size\t%d\n' "$EXPECTED_FACTORY_RUNTIME_SIZE"
    printf 'foundry_lock_sha256\t%s\n' "$EXPECTED_FOUNDRY_LOCK_HASH"
    printf 'remappings_sha256\t%s\n' "$EXPECTED_REMAPPINGS_HASH"
    printf 'openzeppelin_contracts_tree_sha256\t%s\n' "$EXPECTED_OPENZEPPELIN_TREE_HASH"
    printf 'forge_std_src_tree_sha256\t%s\n' "$EXPECTED_FORGE_STD_TREE_HASH"
    printf 'attempted\t%d\nkilled\t%d\nsurvived\t%d\nerrors\t%d\n' "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS"
} >"$META"
[[ "$ATTEMPTED" -eq "$EXPECTED_MUTANTS" && "$KILLED" -eq "$EXPECTED_MUTANTS" && "$SURVIVED" -eq 0 && "$ERRORS" -eq 0 ]] || exit 1
mkdir -p "$PERSIST_DIR"
cp "$SUMMARY" "$PERSIST_DIR/results.tsv"
cp "$META" "$PERSIST_DIR/run-meta.txt"
