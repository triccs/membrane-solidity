#!/usr/bin/env bash
# Post-edit L7 campaign for the supply-derived CancellableStreaming4626 authenticated-share getter.
set -euo pipefail
export LC_ALL=C LANG=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/CancellableStreaming4626.sol'
TEST_PATH='test/CancellableAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/ICancellableStreaming4626.sol'
VENUE_INTERFACE_REL='contracts/interfaces/ICancellableStreamingVenue.sol'
FACTORY_REL='contracts/vaults/CancellableStreaming4626Factory.sol'
LEDGER_REL='contracts/vaults/AsyncExitLedger.sol'
LEDGER_INTERFACE_REL='contracts/interfaces/IAsyncExitLedger.sol'
EXTERNAL_VENUE_INTERFACE_REL='contracts/interfaces/IExternalVenue4626.sol'
EXPECTED_HASH='00601f80d9499a81eeb4f429151dd3bcff850ae269ac4fcf1a44b3531c9603be'
EXPECTED_TEST_HASH='dd13ee95035b82764c1f09c585caf8ac8800e89b6e05e4a781ec7689b4c48804'
EXPECTED_INTERFACE_HASH='bc996ebcb3a32bda0a6da37e224d29547a86142b540d04f9974ab5de8d45190f'
EXPECTED_VENUE_INTERFACE_HASH='751990ec4aacead7a7372e5b5a4d7c7d2a94c0ded2ee50ec7892b4f0f1bad8cb'
EXPECTED_FACTORY_HASH='edc32b7e2cd3d63f9144390a048e761262575717c0605e395f5792558207daa7'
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
EXPECTED_CHILD_ABI_HASH='adf7efb88f2273f53b3f491baf4c05a7ecc89d6771bd148d91c7a57aca05befd'
EXPECTED_FACTORY_ABI_HASH='5a6edee3a2f08026782881023f9ac18a6a86237a69681a2377899cf3ec62d909'
EXPECTED_STORAGE_LAYOUT_HASH='2a39c7cdbe4f795477525b3688229de6bf481f03072dd8bc1b78aa4bbb42d77b'
EXPECTED_CHILD_CREATION_SIZE=22728
EXPECTED_CHILD_RUNTIME_SIZE=14160
EXPECTED_FACTORY_CREATION_SIZE=27244
EXPECTED_FACTORY_RUNTIME_SIZE=3496
EXPECTED_TESTS=16
EXPECTED_MUTANTS=80
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-cancellable-authenticated-shares-post.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-cancellable-authenticated-shares-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/CancellableAuthenticatedSharesDerivationPost"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/CancellableStreaming4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
PERSIST_DIR="$ROOT/mutation_campaign/CancellableAuthenticatedSharesDerivationPost"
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
if re.search(r"\buint256\s+public\s+override\s+authenticatedInnerShares\s*;", s):
    raise SystemExit("ERROR: post-state must not contain a stored authenticatedInnerShares word")
checks = {
    "    function authenticatedInnerShares() public view override returns (uint256) {\n        return totalSupply();\n    }": 1,
    "        _mint(controller, shares);": 1,
    "        _burn(controller, shares);": 1,
    "        _mint(controller, returnedShares);": 1,
    "        uint256 activeShares = totalSupply();": 4,
    "    error ShareInvariantMismatch(uint256 supply, uint256 authenticated);": 1,
}
for anchor, expected in checks.items():
    if s.count(anchor) != expected:
        raise SystemExit(f"ERROR: structural post-state mismatch for {anchor!r}")
PY
assert_no_compiler_active

mkdir -p "$SANDBOX/contracts/vaults" "$SANDBOX/contracts/interfaces"
for file in \
    "$TARGET_REL" \
    "$FACTORY_REL" \
    "$LEDGER_REL" \
    "$INTERFACE_REL" \
    "$VENUE_INTERFACE_REL" \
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
cp "$RUNNER" "$RESULT_DIR/targeted-mut-cancellable-authenticated-shares-post.sh"
cp "$SANDBOX/$TEST_PATH" "$RESULT_DIR/CancellableAuthenticatedSharesDerivationEquivalence.t.sol"
assert_hash "$ORIGINAL_TARGET" "$EXPECTED_HASH" 'copied source'

assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:CancellableStreaming4626" abi --json 2>"$RESULT_DIR/logs/child-abi.log" \
        | jq -cS . >"$RESULT_DIR/CancellableStreaming4626.abi.normalized.json"
)
assert_hash "$RESULT_DIR/CancellableStreaming4626.abi.normalized.json" "$EXPECTED_CHILD_ABI_HASH" 'child ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:CancellableStreaming4626Factory" abi --json 2>"$RESULT_DIR/logs/factory-abi.log" \
        | jq -cS . >"$RESULT_DIR/CancellableStreaming4626Factory.abi.normalized.json"
)
assert_hash "$RESULT_DIR/CancellableStreaming4626Factory.abi.normalized.json" "$EXPECTED_FACTORY_ABI_HASH" 'factory ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:CancellableStreaming4626" storage-layout --json \
        2>"$RESULT_DIR/logs/storage-layout.log" | jq -cS . >"$RESULT_DIR/CancellableStreaming4626.storage-layout.normalized.json"
)
assert_hash "$RESULT_DIR/CancellableStreaming4626.storage-layout.normalized.json" "$EXPECTED_STORAGE_LAYOUT_HASH" 'storage layout'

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
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:CancellableStreaming4626" bytecode >"$RESULT_DIR/child.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:CancellableStreaming4626" deployedBytecode >"$RESULT_DIR/child.runtime"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:CancellableStreaming4626Factory" bytecode >"$RESULT_DIR/factory.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:CancellableStreaming4626Factory" deployedBytecode >"$RESULT_DIR/factory.runtime"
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
    (cd "$SANDBOX" && CANCELLABLE_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vvv) >"$log" 2>&1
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
    local log="$RESULT_DIR/logs/$id.log" setup="$RESULT_DIR/logs/$id.setup.log" ds=0
    ATTEMPTED=$((ATTEMPTED + 1))
    cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
    if ! apply_exact_count "$SANDBOX_TARGET" "$expected" "$find" "$replacement" >"$setup" 2>&1; then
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

GETTER=$'    function authenticatedInnerShares() public view override returns (uint256) {\n        return totalSupply();\n    }'
DEPOSIT_COMMIT=$'        _mint(controller, shares);\n        emit Deposit(controller, controller, assets, shares);'
run_mutant getter_constant_zero 'derived getter is constant zero' 1 "$GETTER" $'    function authenticatedInnerShares() public pure override returns (uint256) {\n        return 0;\n    }'
run_mutant getter_off_by_one 'derived getter adds one to nonzero supply' 1 '        return totalSupply();' $'        uint256 supply = totalSupply();\n        return supply == 0 ? 0 : supply + 1;'
run_mutant getter_uses_total_physical 'derived getter substitutes donated physical venue shares' 1 "$GETTER" $'    function authenticatedInnerShares() public view override returns (uint256) {\n        return _checkedVenueBalance();\n    }'
run_mutant reintroduced_stored_getter 'reintroduces the removed mirror storage word' 1 "$GETTER" '    uint256 public override authenticatedInnerShares;'

run_mutant total_assets_uses_physical 'totalAssets counts donated physical shares' 1 '        uint256 authenticated = totalSupply();' '        uint256 authenticated = _checkedVenueBalance();'

run_mutant deposit_mint_omitted 'deposit omits outer mint' 1 '        _mint(controller, shares);' '        // MUTANT: outer mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints twice' 1 '        _mint(controller, shares);' $'        _mint(controller, shares);\n        _mint(controller, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal assets' 1 '        _mint(controller, shares);' '        _mint(controller, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to child' 1 '        _mint(controller, shares);' '        _mint(address(this), shares);'
run_mutant deposit_announce_before_mint 'deposit announces before supply commit' 1 "$DEPOSIT_COMMIT" $'        emit Deposit(controller, controller, assets, shares);\n        _mint(controller, shares);'
run_mutant removed_slot_5_deposit_sstore 'deposit writes the removed mirror slot' 1 '        _mint(controller, shares);' $'        _mint(controller, shares);\n        assembly ("memory-safe") { sstore(5, shares) }'
run_mutant deposit_backing_guard_removed 'deposit accepts callback-created active-share deficit' 1 $'        uint256 activeShares = totalSupply();\n        if (innerBefore < activeShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);\n        }\n        token.forceApprove(venue, assets);' $'        uint256 activeShares = totalSupply();\n        // MUTANT: post-transfer backing guard omitted.\n        token.forceApprove(venue, assets);'

run_mutant request_burn_omitted 'request omits outer burn' 1 '        _burn(controller, shares);' '        // MUTANT: outer burn omitted.'
run_mutant request_burn_duplicated 'request burns twice' 1 '        _burn(controller, shares);' $'        _burn(controller, shares);\n        _burn(controller, shares);'
run_mutant request_burn_wrong_amount 'request burns one fewer share' 1 '        _burn(controller, shares);' '        _burn(controller, shares - 1);'
run_mutant request_burn_wrong_recipient 'request burns child balance' 1 '        _burn(controller, shares);' '        _burn(address(this), shares);'
run_mutant request_delta_guard_removed 'request accepts short venue-share retirement' 1 '        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);' '        // MUTANT: exact retirement guard omitted.'
run_mutant request_child_asset_guard_removed 'request accepts child terminal-asset movement' 1 $'        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);\n        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));' $'        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);\n        // MUTANT: request child asset guard omitted.\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));'
run_mutant request_controller_guard_removed 'request accepts controller terminal-asset movement' 1 $'        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);\n        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));' $'        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);\n        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        // MUTANT: request controller asset guard omitted.'
run_mutant request_open_state_guard_removed 'request accepts wrong native open state' 1 $'        if (state != ICancellableStreamingVenue.State.ACTIVE || remaining != shares) {\n            revert NativeRequestNotOpened(requestId, remaining, uint8(state));\n        }' '        // MUTANT: native open-state guard omitted.'
run_mutant request_replay_guard_removed 'request reuses a consumed native id' 1 '        if (nativeRequestUsed[requestId]) revert NativeRequestAlreadyUsed(requestId);' '        // MUTANT: replay guard omitted.'
run_mutant request_wrong_beneficiary 'ledger assigns pending right to venue' 1 '            beneficiary: controller,' '            beneficiary: venue,'
run_mutant request_wrong_retired_units 'ledger records remaining work minus one' 1 '            retiredReceiptUnits: shares,' '            retiredReceiptUnits: shares - 1,'
run_mutant request_wrong_reserved_basis 'ledger records retired shares as basis' 1 '            reservedPrincipalBasis: reservedPrincipalBasis,' '            reservedPrincipalBasis: shares,'
run_mutant request_wrong_external_key 'ledger loses native provenance key' 1 '            externalKey: externalKey,' '            externalKey: bytes32(0),'
run_mutant request_ticket_open_after_burn 'request opens ledger after rights retirement' 1 $'        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);\n\n        _burn(controller, shares);' $'        _burn(controller, shares);\n        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);'
run_mutant request_native_used_omitted 'request does not consume native id' 1 '        nativeRequestUsed[requestId] = true;' '        // MUTANT: native id not consumed.'
run_mutant request_epoch_not_advanced 'request epoch stays unchanged' 1 '        uint256 epoch = ++requestEpoch;' '        uint256 epoch = requestEpoch;'
run_mutant request_epoch_persisted_wrong_value 'request derives the right key epoch but persists a different epoch' 1 '        uint256 epoch = ++requestEpoch;' $'        uint256 epoch = requestEpoch + 1;\n        requestEpoch = epoch + 1;'
run_mutant request_active_ticket_wrong 'request stores zero active ticket' 1 '        activeTicketId = ticketId;' '        activeTicketId = 0;'
run_mutant request_active_key_wrong 'request stores zero active key' 1 '        activeExternalKey = externalKey;' '        activeExternalKey = bytes32(0);'
run_mutant request_active_id_wrong 'request stores wrong native id' 1 '        activeRequestId = requestId;' '        activeRequestId = requestId + 1;'
run_mutant request_active_remaining_wrong 'request stores one fewer remaining unit' 1 '        activeRemainingReceiptUnits = shares;' '        activeRemainingReceiptUnits = shares - 1;'
run_mutant request_announce_before_burn 'request announces before supply retirement' 1 '        _burn(controller, shares);' $'        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis);\n        _burn(controller, shares);'
run_mutant request_active_writes_after_announcement 'request publishes before persisting its live pending state' 1 $'        activeTicketId = ticketId;\n        activeExternalKey = externalKey;\n        activeRequestId = requestId;\n        activeRemainingReceiptUnits = shares;\n        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis);' $'        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis);\n        activeTicketId = ticketId;\n        activeExternalKey = externalKey;\n        activeRequestId = requestId;\n        activeRemainingReceiptUnits = shares;'
run_mutant removed_slot_5_request_sstore 'request adds a mirror-shaped slot-5 write beside the epoch write' 1 '        _burn(controller, shares);' $'        _burn(controller, shares);\n        assembly ("memory-safe") { sstore(5, shares) }'
run_mutant request_backing_guard_removed 'request accepts an active-share deficit' 1 $'        uint256 activeShares = totalSupply();\n        if (innerBefore < activeShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);\n        }\n        IERC20 token = IERC20(terminalAsset);' $'        uint256 activeShares = totalSupply();\n        // MUTANT: request backing guard omitted.\n        IERC20 token = IERC20(terminalAsset);'

run_mutant native_prestate_guards_removed 'progress and cancel ignore stored native prestate' 2 $'        if (beforeRemaining != expectedRemaining || beforeState != ICancellableStreamingVenue.State.ACTIVE) {\n            revert NativeRequestChanged(expectedRemaining, beforeRemaining, uint8(beforeState));\n        }' '        // MUTANT: native prestate guard omitted.'
run_mutant progress_finality_guard_removed 'progress accepts invalid native finality' 1 '        if (!validActive && !terminal) revert InvalidNativeProgressState(afterRemaining, uint8(afterState));' '        // MUTANT: progress finality guard omitted.'
run_mutant progress_objective_guard_removed 'progress accepts no remaining-unit decrease' 1 $'        if (afterRemaining >= beforeRemaining) {\n            if (afterRemaining > beforeRemaining) revert NativeRemainingIncreased(beforeRemaining, afterRemaining);\n            revert NoObjectiveProgress();\n        }' '        // MUTANT: objective progress guard omitted.'
run_mutant progress_share_guard_removed 'progress permits active venue-share mutation' 1 '        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);' '        // MUTANT: progress share guard omitted.'
run_mutant progress_receipt_direction_removed 'progress accepts child terminal-asset decrease' 1 '        if (childAfterClaim < childBefore) revert InvalidTerminalAssetDirection(childBefore, childAfterClaim);' '        // MUTANT: receipt direction guard omitted.'
run_mutant progress_receipt_uses_total_child 'progress attributes all child custody as receipt' 1 '        terminalReceipt = childAfterClaim - childBefore;' '        terminalReceipt = childAfterClaim;'
run_mutant progress_receipt_record_omitted 'progress omits ledger receipt accounting' 1 '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);' '        // MUTANT: receipt record omitted.'
run_mutant progress_receipt_wrong_amount 'progress records one fewer receipt unit' 1 '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);' '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt - 1);'
run_mutant progress_index_not_advanced 'progress index stays unchanged' 1 '        uint256 nextProgressIndex = progressIndex + 1;' '        uint256 nextProgressIndex = progressIndex;'
run_mutant progress_remaining_not_updated 'progress leaves stale remaining units' 1 '        activeRemainingReceiptUnits = afterRemaining;' '        // MUTANT: active remaining not updated.'
run_mutant progress_settlement_omitted 'terminal progress omits ledger settlement' 1 '            IAsyncExitLedger(asyncExitLedger).settle(ticketId);' '            // MUTANT: terminal settlement omitted.'
run_mutant progress_send_omitted 'progress does not deliver authenticated receipt' 1 '        if (terminalReceipt != 0) _sendExact(token, controller, terminalReceipt);' '        // MUTANT: progress delivery omitted.'
run_mutant exact_increase_guards_removed 'exact receiver-increase checks become inert' 1 $'    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {\n        if (afterBalance < beforeBalance) revert InvalidTerminalAssetDirection(beforeBalance, afterBalance);\n        uint256 actual = afterBalance - beforeBalance;\n        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);\n    }' $'    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {\n        beforeBalance;\n        afterBalance;\n        expected;\n    }'
run_mutant send_child_decrease_guard_removed 'delivery accepts child-side surcharge' 1 '        _requireDecrease(childBefore, token.balanceOf(address(this)), amount);' '        // MUTANT: child decrease guard omitted.'
run_mutant progress_settlement_after_delivery 'terminal settlement occurs after delivery' 1 $'        if (terminal) {\n            IAsyncExitLedger(asyncExitLedger).settle(ticketId);\n            _clearActive();\n        }\n        if (terminalReceipt != 0) _sendExact(token, controller, terminalReceipt);' $'        if (terminalReceipt != 0) _sendExact(token, controller, terminalReceipt);\n        if (terminal) {\n            IAsyncExitLedger(asyncExitLedger).settle(ticketId);\n            _clearActive();\n        }'

run_mutant cancel_authority_removed 'cancel is no longer controller-only' 1 $'    {\n        _requireController();\n        ticketId = activeTicketId;' $'    {\n        // MUTANT: cancel authority omitted.\n        ticketId = activeTicketId;'
run_mutant cancel_poststate_guard_removed 'cancel accepts wrong terminal cancellation state' 1 $'        if (afterRemaining != 0 || afterState != ICancellableStreamingVenue.State.CANCELLED) {\n            revert InvalidNativeCancellationState(afterRemaining, uint8(afterState));\n        }' '        // MUTANT: cancellation finality guard omitted.'
run_mutant cancel_child_asset_guard_removed 'cancel accepts child terminal-asset movement' 1 $'        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));\n        uint256 innerAfter = _checkedVenueBalance();' $'        // MUTANT: cancel child asset guard omitted.\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));\n        uint256 innerAfter = _checkedVenueBalance();'
run_mutant cancel_controller_asset_guard_removed 'cancel accepts controller terminal-asset movement' 1 $'        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));\n        uint256 innerAfter = _checkedVenueBalance();' $'        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        // MUTANT: cancel controller asset guard omitted.\n        uint256 innerAfter = _checkedVenueBalance();'
run_mutant cancel_direction_guard_removed 'cancel accepts physical active-share loss' 1 '        if (innerAfter < innerBefore) revert InvalidInnerShareDelta(expectedRemaining, 0);' '        // MUTANT: cancel direction guard omitted.'
run_mutant cancel_exact_return_guard_removed 'cancel accepts short or excess returned shares' 1 '        if (returnedShares != expectedRemaining) revert InvalidInnerShareDelta(expectedRemaining, returnedShares);' '        // MUTANT: exact cancellation return guard omitted.'
run_mutant cancel_return_uses_physical_total 'cancel restores all physical shares' 1 '        returnedShares = innerAfter - innerBefore;' '        returnedShares = innerAfter;'
run_mutant cancel_ledger_omitted 'cancel omits durable ledger cancellation' 1 '        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);' '        // MUTANT: ledger cancel omitted.'
run_mutant cancel_ledger_zero_return 'cancel records zero returned rights' 1 '        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);' '        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, 0);'
run_mutant cancel_mint_omitted 'cancel omits outer remint' 1 '        _mint(controller, returnedShares);' '        // MUTANT: cancellation remint omitted.'
run_mutant cancel_mint_duplicated 'cancel remints twice' 1 '        _mint(controller, returnedShares);' $'        _mint(controller, returnedShares);\n        _mint(controller, returnedShares);'
run_mutant cancel_mint_wrong_amount 'cancel remints one fewer right' 1 '        _mint(controller, returnedShares);' '        _mint(controller, returnedShares - 1);'
run_mutant cancel_mint_wrong_recipient 'cancel remints to venue' 1 '        _mint(controller, returnedShares);' '        _mint(venue, returnedShares);'
run_mutant removed_slot_5_cancel_sstore 'cancel writes the removed mirror slot' 1 '        _mint(controller, returnedShares);' $'        _mint(controller, returnedShares);\n        assembly ("memory-safe") { sstore(5, returnedShares) }'
run_mutant cancel_ledger_after_remint 'cancel ledger state follows restored rights' 1 $'        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);\n        _mint(controller, returnedShares);' $'        _mint(controller, returnedShares);\n        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);'
run_mutant cancel_clear_after_announcement 'cancel publishes before clearing live pending state' 1 $'        _clearActive();\n        emit ExitCancelled(ticketId, requestId, controller, returnedShares);' $'        emit ExitCancelled(ticketId, requestId, controller, returnedShares);\n        _clearActive();'
run_mutant cancel_clear_before_native_return 'cancel clears live pending state before the venue cancellation callback' 1 $'        uint256 innerBefore = _checkedVenueBalance();\n        _callVoid(\n            venue,\n            abi.encodeCall(ICancellableStreamingVenue.cancel, (requestId)),\n            ICancellableStreamingVenue.cancel.selector\n        );\n        (uint256 afterRemaining, ICancellableStreamingVenue.State afterState) = _checkedStatus(requestId);\n        if (afterRemaining != 0 || afterState != ICancellableStreamingVenue.State.CANCELLED) {\n            revert InvalidNativeCancellationState(afterRemaining, uint8(afterState));\n        }\n        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));\n        uint256 innerAfter = _checkedVenueBalance();\n        if (innerAfter < innerBefore) revert InvalidInnerShareDelta(expectedRemaining, 0);\n        returnedShares = innerAfter - innerBefore;\n        if (returnedShares != expectedRemaining) revert InvalidInnerShareDelta(expectedRemaining, returnedShares);\n\n        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);\n        _mint(controller, returnedShares);\n        _clearActive();' $'        uint256 innerBefore = _checkedVenueBalance();\n        _clearActive();\n        _callVoid(\n            venue,\n            abi.encodeCall(ICancellableStreamingVenue.cancel, (requestId)),\n            ICancellableStreamingVenue.cancel.selector\n        );\n        (uint256 afterRemaining, ICancellableStreamingVenue.State afterState) = _checkedStatus(requestId);\n        if (afterRemaining != 0 || afterState != ICancellableStreamingVenue.State.CANCELLED) {\n            revert InvalidNativeCancellationState(afterRemaining, uint8(afterState));\n        }\n        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));\n        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));\n        uint256 innerAfter = _checkedVenueBalance();\n        if (innerAfter < innerBefore) revert InvalidInnerShareDelta(expectedRemaining, 0);\n        returnedShares = innerAfter - innerBefore;\n        if (returnedShares != expectedRemaining) revert InvalidInnerShareDelta(expectedRemaining, returnedShares);\n\n        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);\n        _mint(controller, returnedShares);'
run_mutant clear_ticket_omitted 'terminal progress or cancel leaves ticket live' 1 '        activeTicketId = 0;' '        // MUTANT: active ticket not cleared.'
run_mutant clear_key_omitted 'terminal progress or cancel leaves key live' 1 '        activeExternalKey = bytes32(0);' '        // MUTANT: active key not cleared.'
run_mutant clear_request_omitted 'terminal progress or cancel leaves request id live' 1 '        activeRequestId = 0;' '        // MUTANT: active request id not cleared.'
run_mutant clear_remaining_omitted 'terminal progress or cancel leaves remaining live' 1 '        activeRemainingReceiptUnits = 0;' '        // MUTANT: active remaining not cleared.'
run_mutant cancel_announce_before_commits 'cancel announces before ledger and rights commits' 1 '        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);' $'        emit ExitCancelled(ticketId, requestId, controller, returnedShares);\n        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);'

run_mutant max_deposit_backing_guard_removed 'maxDeposit reports capacity despite deficient backing' 1 '        if (!balanceOk || physical < activeShares) return 0;' '        if (!balanceOk) return 0;'
run_mutant max_deposit_runtime_removed 'maxDeposit ignores venue runtime mutation' 1 '        if (receiver != controller || !_runtimeMatches()) return 0;' '        if (receiver != controller) return 0;'
run_mutant view_backing_guard_removed 'authenticated views ignore physical backing below rights' 1 $'        if (physical < activeShares) {\n            revert InsufficientAuthenticatedBacking(physical, activeShares);\n        }' '        // MUTANT: physical backing guard omitted.'
run_mutant deposit_runtime_guard_removed 'deposit loses typed runtime-mutation error' 1 $'        if (assets == 0) revert ZeroAssets();\n        _requireRuntime();\n        if (maxDeposit(receiver) < assets) revert IssuanceClosed();' $'        if (assets == 0) revert ZeroAssets();\n        if (maxDeposit(receiver) < assets) revert IssuanceClosed();'
run_mutant request_runtime_guard_removed 'request loses typed runtime-mutation error' 1 $'        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);\n        _requireRuntime();\n        if (shares > balanceOf(controller)) revert ERC4626ExceededMaxRedeem(controller, shares, balanceOf(controller));' $'        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);\n        if (shares > balanceOf(controller)) revert ERC4626ExceededMaxRedeem(controller, shares, balanceOf(controller));'
run_mutant active_exit_runtime_guards_removed 'progress and cancel lose typed runtime errors' 2 $'        if (ticketId == 0) revert NoActiveRequest();\n        _requireRuntime();\n        requestId = activeRequestId;' $'        if (ticketId == 0) revert NoActiveRequest();\n        requestId = activeRequestId;'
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
