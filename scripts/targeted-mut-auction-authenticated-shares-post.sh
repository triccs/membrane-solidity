#!/usr/bin/env bash
# Post-edit L7 campaign for the derived AuctionStreaming4626 authenticated-share getter.
set -euo pipefail
export LC_ALL=C LANG=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/AuctionStreaming4626.sol'
TEST_PATH='test/AuctionAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/IAuctionStreaming4626.sol'
VENUE_INTERFACE_REL='contracts/interfaces/IAuctionStreamingVenue.sol'
FACTORY_REL='contracts/vaults/AuctionStreaming4626Factory.sol'
LEDGER_REL='contracts/vaults/AsyncExitLedger.sol'
LEDGER_INTERFACE_REL='contracts/interfaces/IAsyncExitLedger.sol'
EXTERNAL_VENUE_INTERFACE_REL='contracts/interfaces/IExternalVenue4626.sol'
EXPECTED_HASH='332974906ac21f25c1feb65e89724bdf136b554735f983b5814d77b2c206c42a'
EXPECTED_TEST_HASH='11f31e44111ca419c1e15c1616f79a84914d91e1d5024f1a2c8dbaa7fb9dc45c'
EXPECTED_INTERFACE_HASH='4339d4af2ad324059f2dd84f6c56ccd183a7ccb911a6637bbac807871831895e'
EXPECTED_VENUE_INTERFACE_HASH='d4e0ada2bb22c7dcb38a3f81dae6366bf8a7d626ce172b8980cc3b4a997e183c'
EXPECTED_FACTORY_HASH='ecf00e1c02b594bd3541bbe5364726f35b58f7ce43280b8d8c632e35022adf5b'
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
EXPECTED_CHILD_ABI_HASH='a2675f553bb6cd1e2ec4b788af3c7f76beb61c2ce88f2934d474dd9d77fbf346'
EXPECTED_FACTORY_ABI_HASH='5a6edee3a2f08026782881023f9ac18a6a86237a69681a2377899cf3ec62d909'
EXPECTED_STORAGE_LAYOUT_HASH='9b1fa906c79d7b2709f78b81ef3b6df735dd71e973e65c15306a629a1cb6a1c9'
EXPECTED_CHILD_CREATION_SIZE=25198
EXPECTED_CHILD_RUNTIME_SIZE=16560
EXPECTED_FACTORY_CREATION_SIZE=29714
EXPECTED_FACTORY_RUNTIME_SIZE=3496
EXPECTED_TESTS=34
EXPECTED_MUTANTS=103
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-auction-authenticated-shares-post.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-auction-authenticated-shares-post.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/AuctionAuthenticatedSharesDerivationPost"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/AuctionStreaming4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
PERSIST_DIR="$ROOT/mutation_campaign/AuctionAuthenticatedSharesDerivationPost"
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
    raise SystemExit("ERROR: post-state must not retain stored authenticatedInnerShares")
getter = "    function authenticatedInnerShares() public view override returns (uint256) {\n        return totalSupply();\n    }"
checks = {
    getter: 1,
    "        _mint(controller, shares);": 1,
    "        _burn(controller, shares);": 1,
    "    error ShareInvariantMismatch(uint256 supply, uint256 authenticated);": 1,
}
for anchor, expected in checks.items():
    if s.count(anchor) != expected:
        raise SystemExit(f"ERROR: structural post-state mismatch for {anchor!r}")
if "authenticatedInnerShares +=" in s or "authenticatedInnerShares -=" in s or "_requireShareInvariant" in s:
    raise SystemExit("ERROR: post-state retains mirror writer or equality helper")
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
cp "$RUNNER" "$RESULT_DIR/targeted-mut-auction-authenticated-shares-post.sh"
cp "$SANDBOX/$TEST_PATH" "$RESULT_DIR/AuctionAuthenticatedSharesDerivationEquivalence.t.sol"
assert_hash "$ORIGINAL_TARGET" "$EXPECTED_HASH" 'copied source'

assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:AuctionStreaming4626" abi --json 2>"$RESULT_DIR/logs/child-abi.log" \
        | jq -cS . >"$RESULT_DIR/AuctionStreaming4626.abi.normalized.json"
)
assert_hash "$RESULT_DIR/AuctionStreaming4626.abi.normalized.json" "$EXPECTED_CHILD_ABI_HASH" 'child ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:AuctionStreaming4626Factory" abi --json 2>"$RESULT_DIR/logs/factory-abi.log" \
        | jq -cS . >"$RESULT_DIR/AuctionStreaming4626Factory.abi.normalized.json"
)
assert_hash "$RESULT_DIR/AuctionStreaming4626Factory.abi.normalized.json" "$EXPECTED_FACTORY_ABI_HASH" 'factory ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:AuctionStreaming4626" storage-layout --json \
        2>"$RESULT_DIR/logs/storage-layout.log" | jq -cS . >"$RESULT_DIR/AuctionStreaming4626.storage-layout.normalized.json"
)
assert_hash "$RESULT_DIR/AuctionStreaming4626.storage-layout.normalized.json" "$EXPECTED_STORAGE_LAYOUT_HASH" 'storage layout'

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
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:AuctionStreaming4626" bytecode >"$RESULT_DIR/child.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:AuctionStreaming4626" deployedBytecode >"$RESULT_DIR/child.runtime"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:AuctionStreaming4626Factory" bytecode >"$RESULT_DIR/factory.bytecode"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:AuctionStreaming4626Factory" deployedBytecode >"$RESULT_DIR/factory.runtime"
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
    (cd "$SANDBOX" && AUCTION_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vvv) >"$log" 2>&1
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

DEPOSIT_COMMIT=$'        _mint(controller, shares);\n        emit Deposit(controller, controller, assets, shares);'
START_EVENT=$'        emit ExitStarted(\n            ticketId,\n            workRoot,\n            attemptId,\n            epoch,\n            shares,\n            reservedPrincipalBasis,\n            opened.remainingUnits,\n            opened.cumulativePaid,\n            opened.deadline,\n            terminal\n        );'
CHECKPOINT_EVENT=$'        emit ExitCheckpointed(\n            ticketId,\n            workRoot,\n            msg.sender,\n            nextStateIndex,\n            nextReceiptIndex,\n            observed.remainingUnits,\n            terminalReceipt,\n            terminal\n        );'
REKICK_EVENT='        emit ExitRekicked(ticketId, workRoot, previousAttemptId, newAttemptId, attemptIndex, afterState.deadline);'

run_mutant getter_returns_zero 'derived getter discards all active rights' 1 '        return totalSupply();' '        return 0;'
run_mutant getter_off_by_one 'derived getter invents one active right' 1 '        return totalSupply();' '        return totalSupply() + 1;'
run_mutant getter_uses_physical_total 'derived getter authenticates donated physical shares' 1 '        return totalSupply();' '        return _checkedVenueBalance();'
run_mutant total_assets_uses_physical 'totalAssets counts donated physical shares' 1 '        uint256 authenticated = totalSupply();' '        uint256 authenticated = _checkedVenueBalance();'
run_mutant deposit_mint_omitted 'deposit omits outer mint' 1 '        _mint(controller, shares);' '        // MUTANT: outer mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints twice' 1 '        _mint(controller, shares);' $'        _mint(controller, shares);\n        _mint(controller, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal assets' 1 '        _mint(controller, shares);' '        _mint(controller, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to child' 1 '        _mint(controller, shares);' '        _mint(address(this), shares);'
run_mutant deposit_reintroduces_removed_mirror 'deposit reintroduces a slot-5 mirror write' 1 '        _mint(controller, shares);' $'        assembly (\"memory-safe\") { sstore(5, shares) }\n        _mint(controller, shares);'
run_mutant deposit_announce_before_commits 'deposit announces before rights commit' 1 "$DEPOSIT_COMMIT" $'        emit Deposit(controller, controller, assets, shares);\n        _mint(controller, shares);'
run_mutant deposit_backing_guard_removed 'deposit accepts callback-created active-share deficit' 1 $'        if (innerBefore < activeShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);\n        }\n        token.forceApprove(venue, assets);' $'        // MUTANT: post-transfer backing guard omitted.\n        token.forceApprove(venue, assets);'

run_mutant start_burn_omitted 'start omits outer burn' 1 '        _burn(controller, shares);' '        // MUTANT: outer burn omitted.'
run_mutant start_burn_duplicated 'start burns twice' 1 '        _burn(controller, shares);' $'        _burn(controller, shares);\n        _burn(controller, shares);'
run_mutant start_burn_wrong_amount 'start burns one fewer share' 1 '        _burn(controller, shares);' '        _burn(controller, shares - 1);'
run_mutant start_burn_wrong_recipient 'start burns child balance' 1 '        _burn(controller, shares);' '        _burn(address(this), shares);'
run_mutant start_retired_delta_guard_removed 'start accepts short venue-share retirement' 1 '        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);' '        // MUTANT: exact retirement guard omitted.'
run_mutant start_controller_asset_guard_removed 'start loses the pre-delivery controller-balance exact-error boundary' 1 '        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));' '        // MUTANT: pre-delivery controller immobility guard omitted.'
run_mutant start_blank_root_guard_removed 'start accepts a nonblank native work root' 1 $'        if (\n            blank.currentAttempt != bytes32(0) || blank.remainingUnits != 0 || blank.cumulativePaid != 0\n                || blank.deadline != 0 || blank.terminal\n        ) revert NativeWorkNotBlank(workRoot);' '        // MUTANT: blank-root guard omitted.'
run_mutant start_zero_attempt_guard_removed 'start accepts zero attempt id' 1 '        if (attemptId == bytes32(0)) revert InvalidAttemptId(attemptId);' '        // MUTANT: zero attempt guard omitted.'
run_mutant start_attempt_replay_guard_removed 'start reuses an attempt in the same root' 1 '        if (attemptUsed[workRoot][attemptId]) revert AttemptAlreadyUsed(workRoot, attemptId);' '        // MUTANT: start attempt replay guard omitted.'
run_mutant start_terminal_relation_removed 'terminal start accepts nonzero current attempt or remaining' 1 $'            if (opened.currentAttempt != bytes32(0) || opened.remainingUnits != 0) {\n                revert InvalidNativeTerminalState(opened.currentAttempt, opened.remainingUnits, true);\n            }' '            // MUTANT: terminal relation guard omitted.'
run_mutant start_active_relation_removed 'active start accepts wrong attempt, zero remaining, or expired deadline' 1 $'            if (opened.currentAttempt != attemptId || opened.remainingUnits == 0 || opened.deadline <= block.timestamp)\n            {\n                revert NativeWorkNotOpened(workRoot, attemptId);\n            }' '            // MUTANT: active opening relation guard omitted.'
run_mutant start_terminal_attempt_state_removed 'terminal start ignores retired attempt state' 1 '            _requireAttemptState(workRoot, attemptId, 2);' '            // MUTANT: terminal attempt-state guard omitted.'
run_mutant start_active_attempt_state_removed 'active start ignores live attempt state' 1 '            _requireAttemptState(workRoot, attemptId, 1);' '            // MUTANT: active attempt-state guard omitted.'
run_mutant start_physical_receipt_guard_removed 'start trusts cumulative counter without physical receipt' 1 $'        if (childAssetsAfter < childAssetsBefore + immediateReceipt) {\n            revert InsufficientPhysicalReceipt(childAssetsBefore + immediateReceipt, childAssetsAfter);\n        }' '        // MUTANT: immediate physical receipt guard omitted.'
run_mutant start_receipt_uses_physical_delta 'start attributes inert child custody as receipt' 1 '        immediateReceipt = opened.cumulativePaid;' '        immediateReceipt = childAssetsAfter - childAssetsBefore;'
run_mutant start_wrong_beneficiary 'ledger assigns pending right to venue' 1 '            beneficiary: controller,' '            beneficiary: venue,'
run_mutant start_wrong_retired_units 'ledger records native remaining instead of retired shares' 1 '            retiredReceiptUnits: shares,' '            retiredReceiptUnits: opened.remainingUnits,'
run_mutant start_wrong_reserved_basis 'ledger records retired shares as basis' 1 '            reservedPrincipalBasis: reservedPrincipalBasis,' '            reservedPrincipalBasis: shares,'
run_mutant start_wrong_external_key 'ledger loses attempt provenance key' 1 '            externalKey: externalKey,' '            externalKey: bytes32(0),'
run_mutant start_wrong_immediate_receipt 'ledger omits immediate authenticated receipt' 1 '            immediateTerminalReceipt: immediateReceipt,' '            immediateTerminalReceipt: 0,'
run_mutant start_reintroduces_removed_mirror 'start reintroduces a slot-5 mirror write' 1 '        _burn(controller, shares);' $'        assembly (\"memory-safe\") { sstore(5, shares) }\n        _burn(controller, shares);'
run_mutant start_ticket_open_after_burn 'start opens ledger after committed-rights retirement' 1 $'        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);\n\n        _burn(controller, shares);' $'        _burn(controller, shares);\n        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);'
run_mutant start_work_epoch_not_updated 'start leaves work epoch stale' 1 '        workEpoch = epoch;' '        // MUTANT: work epoch not committed.'
run_mutant start_work_epoch_wrong 'start persists the wrong shifted epoch value' 1 '        workEpoch = epoch;' '        workEpoch = epoch + 1;'
run_mutant start_root_used_omitted 'start does not consume work root' 1 '        workRootUsed[workRoot] = true;' '        // MUTANT: work root not consumed.'
run_mutant start_attempt_used_omitted 'start does not consume attempt id' 1 '        attemptUsed[workRoot][attemptId] = true;' '        // MUTANT: attempt id not consumed.'
run_mutant start_attempt_index_wrong 'start stores zero attempt index' 1 '        attemptIndex = 1;' '        attemptIndex = 0;'
run_mutant start_state_index_wrong 'start stores zero state index' 1 '        stateIndex = 1;' '        stateIndex = 0;'
run_mutant start_receipt_index_wrong 'start ignores immediate receipt index' 1 '        receiptIndex = immediateReceipt == 0 ? 0 : 1;' '        receiptIndex = 0;'
run_mutant start_inert_uses_total_child 'start treats authenticated receipt as inert custody' 1 '        uint256 nextInert = childAssetsAfter - immediateReceipt;' '        uint256 nextInert = childAssetsAfter;'
run_mutant start_immediate_settlement_omitted 'terminal start leaves ledger open' 1 $'        if (terminal) {\n            IAsyncExitLedger(asyncExitLedger).settle(ticketId);\n        } else {' $'        if (terminal) {\n            // MUTANT: immediate settlement omitted.\n        } else {'
run_mutant start_active_ticket_wrong 'start stores zero active ticket' 1 '            activeTicketId = ticketId;' '            activeTicketId = 0;'
run_mutant start_active_root_wrong 'start stores zero work root' 1 '            activeWorkRoot = workRoot;' '            activeWorkRoot = bytes32(0);'
run_mutant start_active_attempt_wrong 'start stores zero attempt' 1 '            activeAttemptId = attemptId;' '            activeAttemptId = bytes32(0);'
run_mutant start_active_remaining_wrong 'start stores retired shares as remaining work' 1 '            activeRemainingUnits = opened.remainingUnits;' '            activeRemainingUnits = shares;'
run_mutant start_active_paid_wrong 'start stores zero cumulative paid' 1 '            activeCumulativePaid = opened.cumulativePaid;' '            activeCumulativePaid = 0;'
run_mutant start_active_deadline_wrong 'start stores zero deadline' 1 '            activeDeadline = opened.deadline;' '            activeDeadline = 0;'
run_mutant start_send_omitted 'start does not deliver immediate receipt' 1 '        if (immediateReceipt != 0) _sendExact(token, controller, immediateReceipt);' '        // MUTANT: immediate delivery omitted.'
run_mutant exact_increase_guards_removed 'exact receiver-increase checks become inert' 1 $'    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {\n        if (afterBalance < beforeBalance) revert InvalidTerminalAssetDirection(beforeBalance, afterBalance);\n        uint256 actual = afterBalance - beforeBalance;\n        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);\n    }' $'    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {\n        beforeBalance;\n        afterBalance;\n        expected;\n    }'
run_mutant send_child_decrease_guard_removed 'delivery accepts child-side surcharge' 1 '        _requireDecrease(childBefore, token.balanceOf(address(this)), amount);' '        // MUTANT: child decrease guard omitted.'
run_mutant start_post_send_share_guard_removed 'start delivery may mutate active venue shares' 1 '        if (innerAfterSend != innerAfter) revert InvalidInnerShareDelta(innerAfter, innerAfterSend);' '        // MUTANT: post-send share guard omitted.'
run_mutant start_announce_before_commits 'start announces before rights retirement' 1 '        _burn(controller, shares);' $'        emit ExitStarted(ticketId, workRoot, attemptId, epoch, shares, reservedPrincipalBasis, opened.remainingUnits, opened.cumulativePaid, opened.deadline, terminal);\n        _burn(controller, shares);'
run_mutant start_announce_after_burn_before_state 'start announces after burn but before replay, active-state, settlement, and delivery commits' 1 "$START_EVENT" '        // MUTANT: start announcement moved after burn but before remaining commits.' 1 $'        _burn(controller, shares);\n        workEpoch = epoch;' $'        _burn(controller, shares);\n        emit ExitStarted(ticketId, workRoot, attemptId, epoch, shares, reservedPrincipalBasis, opened.remainingUnits, opened.cumulativePaid, opened.deadline, terminal);\n        workEpoch = epoch;'
run_mutant start_backing_guard_removed 'start accepts active-share deficit' 1 $'        if (innerBefore < activeShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);\n        }\n        uint256 epoch = workEpoch + 1;' $'        // MUTANT: start backing guard omitted.\n        uint256 epoch = workEpoch + 1;'

run_mutant checkpoint_remaining_guard_removed 'checkpoint accepts increased remaining work' 1 $'        if (observed.remainingUnits > activeRemainingUnits) {\n            revert NativeRemainingIncreased(activeRemainingUnits, observed.remainingUnits);\n        }' '        // MUTANT: remaining-increase guard omitted.'
run_mutant checkpoint_counter_guard_removed 'checkpoint accepts decreasing cumulative paid' 1 $'        if (observed.cumulativePaid < activeCumulativePaid) {\n            revert NativeCumulativeDecreased(activeCumulativePaid, observed.cumulativePaid);\n        }' '        // MUTANT: cumulative-decrease guard omitted.'
run_mutant checkpoint_terminal_relation_removed 'checkpoint terminal accepts live attempt or remaining work' 1 $'            if (observed.currentAttempt != bytes32(0) || observed.remainingUnits != 0) {\n                revert InvalidNativeTerminalState(observed.currentAttempt, observed.remainingUnits, true);\n            }' '            // MUTANT: terminal relation guard omitted.'
run_mutant checkpoint_active_identity_removed 'checkpoint ignores attempt and deadline drift' 1 $'            if (observed.currentAttempt != activeAttemptId || observed.deadline != activeDeadline) {\n                revert NativeWorkChanged(workRoot);\n            }' '            // MUTANT: active identity guard omitted.'
run_mutant checkpoint_active_zero_remaining_removed 'checkpoint permits nonterminal zero remaining' 1 $'            if (observed.remainingUnits == 0) {\n                revert InvalidNativeTerminalState(observed.currentAttempt, observed.remainingUnits, false);\n            }' '            // MUTANT: nonterminal remaining guard omitted.'
run_mutant checkpoint_terminal_attempt_state_removed 'terminal checkpoint ignores attempt retirement' 1 '            _requireAttemptState(workRoot, activeAttemptId, 2);' '            // MUTANT: terminal attempt-state guard omitted.'
run_mutant checkpoint_active_attempt_state_removed 'active checkpoint ignores live attempt state' 1 '            _requireAttemptState(workRoot, activeAttemptId, 1);' '            // MUTANT: active attempt-state guard omitted.'
run_mutant checkpoint_receipt_uses_total_counter 'checkpoint re-delivers cumulative paid' 1 '        terminalReceipt = observed.cumulativePaid - activeCumulativePaid;' '        terminalReceipt = observed.cumulativePaid;'
run_mutant checkpoint_physical_guard_removed 'checkpoint trusts counter without physical custody' 1 '        if (childBefore < requiredPhysical) revert InsufficientPhysicalReceipt(requiredPhysical, childBefore);' '        // MUTANT: checkpoint physical guard omitted.'
run_mutant checkpoint_objective_guard_removed 'checkpoint accepts no objective progress' 1 $'        if (observed.remainingUnits == activeRemainingUnits && terminalReceipt == 0 && !terminal) {\n            revert NoObjectiveProgress();\n        }' '        // MUTANT: objective progress guard omitted.'
run_mutant checkpoint_receipt_record_omitted 'checkpoint omits ledger receipt accounting' 1 '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);' '        // MUTANT: receipt record omitted.'
run_mutant checkpoint_receipt_record_wrong 'checkpoint records one fewer receipt' 1 '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);' '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt - 1);'
run_mutant checkpoint_state_index_not_advanced 'checkpoint state index stays unchanged' 1 '        uint256 nextStateIndex = stateIndex + 1;' '        uint256 nextStateIndex = stateIndex;'
run_mutant checkpoint_receipt_index_not_advanced 'paid checkpoint receipt index stays unchanged' 1 '            nextReceiptIndex += 1;' '            nextReceiptIndex += 0;'
run_mutant checkpoint_inert_not_updated 'checkpoint leaves stale inert custody' 1 $'        if (terminalReceipt != 0) {\n            nextReceiptIndex += 1;\n            receiptIndex = nextReceiptIndex;\n        }\n        inertTerminalBalance = nextInert;' $'        if (terminalReceipt != 0) {\n            nextReceiptIndex += 1;\n            receiptIndex = nextReceiptIndex;\n        }\n        // MUTANT: inert custody not updated.'
run_mutant checkpoint_settlement_omitted 'terminal checkpoint omits ledger settlement' 1 $'        if (terminal) {\n            IAsyncExitLedger(asyncExitLedger).settle(ticketId);\n            _clearActive();' $'        if (terminal) {\n            // MUTANT: terminal settlement omitted.\n            _clearActive();'
run_mutant checkpoint_clear_omitted 'terminal checkpoint leaves active state live' 1 '            _clearActive();' '            // MUTANT: active state not cleared.'
run_mutant checkpoint_announce_before_settle_clear_delivery 'terminal checkpoint announces before ledger settlement, active clear, and delivery' 1 "$CHECKPOINT_EVENT" '        // MUTANT: terminal checkpoint announcement moved before settlement, clear, and delivery.' 1 $'        if (terminalReceipt != 0) {\n            nextReceiptIndex += 1;\n            receiptIndex = nextReceiptIndex;\n        }\n        inertTerminalBalance = nextInert;\n        if (terminal) {' $'        if (terminalReceipt != 0) {\n            nextReceiptIndex += 1;\n            receiptIndex = nextReceiptIndex;\n        }\n        inertTerminalBalance = nextInert;\n        if (terminal) {\n            emit ExitCheckpointed(ticketId, workRoot, msg.sender, nextStateIndex, nextReceiptIndex, observed.remainingUnits, terminalReceipt, true);'
run_mutant checkpoint_remaining_not_updated 'nonterminal checkpoint leaves stale remaining work' 1 '            activeRemainingUnits = observed.remainingUnits;' '            // MUTANT: active remaining not updated.'
run_mutant checkpoint_paid_not_updated 'nonterminal checkpoint leaves stale paid counter' 1 '            activeCumulativePaid = observed.cumulativePaid;' '            // MUTANT: active paid not updated.'
run_mutant checkpoint_send_omitted 'checkpoint does not deliver receipt' 1 '        if (terminalReceipt != 0) _sendExact(token, controller, terminalReceipt);' '        // MUTANT: checkpoint delivery omitted.'
run_mutant checkpoint_post_send_share_guard_removed 'checkpoint delivery may mutate active venue shares' 1 $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n        emit ExitCheckpointed(' $'        // MUTANT: checkpoint share guard omitted.\n        emit ExitCheckpointed('

run_mutant rekick_deadline_guard_removed 'rekick starts before deadline' 1 '        if (block.timestamp < deadline) revert AttemptNotExpired(deadline, block.timestamp);' '        // MUTANT: deadline guard omitted.'
run_mutant rekick_prestate_guard_removed 'rekick ignores exact stored native prestate' 1 $'        if (\n            beforeState.terminal || beforeState.currentAttempt != activeAttemptId\n                || beforeState.remainingUnits != activeRemainingUnits\n                || beforeState.cumulativePaid != activeCumulativePaid || beforeState.deadline != deadline\n        ) revert NativeWorkChanged(workRoot);' '        // MUTANT: rekick prestate guard omitted.'
run_mutant rekick_old_live_state_removed 'rekick ignores old attempt live state' 1 $'        _requireAttemptState(workRoot, activeAttemptId, 1);\n\n        IERC20 token' $'        // MUTANT: old live attempt guard omitted.\n\n        IERC20 token'
run_mutant rekick_new_id_guard_removed 'rekick accepts zero or repeated attempt id' 1 '        if (newAttemptId == bytes32(0) || newAttemptId == previousAttemptId) revert InvalidAttemptId(newAttemptId);' '        // MUTANT: new attempt id guard omitted.'
run_mutant rekick_replay_guard_removed 'rekick reuses an attempt id in the same root' 1 '        if (attemptUsed[workRoot][newAttemptId]) revert AttemptAlreadyUsed(workRoot, newAttemptId);' '        // MUTANT: rekick replay guard omitted.'
run_mutant rekick_poststate_guard_removed 'rekick accepts identity, value, or deadline drift' 1 $'        if (\n            afterState.terminal || afterState.currentAttempt != newAttemptId\n                || afterState.remainingUnits != beforeState.remainingUnits\n                || afterState.cumulativePaid != beforeState.cumulativePaid || afterState.deadline <= block.timestamp\n        ) revert NativeWorkChanged(workRoot);' '        // MUTANT: rekick poststate guard omitted.'
run_mutant rekick_old_retired_state_removed 'rekick ignores old attempt retirement' 1 '        _requireAttemptState(workRoot, previousAttemptId, 2);' '        // MUTANT: old retirement guard omitted.'
run_mutant rekick_new_active_state_removed 'rekick ignores new attempt activation' 1 '        _requireAttemptState(workRoot, newAttemptId, 1);' '        // MUTANT: new active attempt guard omitted.'
run_mutant rekick_child_asset_guard_removed 'rekick permits child terminal-asset mutation' 1 '        _requireUnchanged(childBefore, token.balanceOf(address(this)));' '        // MUTANT: child asset guard omitted.'
run_mutant rekick_controller_asset_guard_removed 'rekick permits controller terminal-asset mutation' 1 '        _requireUnchanged(controllerBefore, token.balanceOf(controller));' '        // MUTANT: controller asset guard omitted.'
run_mutant rekick_share_guard_removed 'rekick permits active venue-share mutation' 1 $'        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);\n\n        bytes32 nextExternalKey' $'        // MUTANT: rekick share guard omitted.\n\n        bytes32 nextExternalKey'
run_mutant rekick_ledger_omitted 'rekick omits durable ledger attempt update' 1 '        IAsyncExitLedger(asyncExitLedger).rekick(ticketId, nextExternalKey, afterState.deadline);' '        // MUTANT: ledger rekick omitted.'
run_mutant rekick_attempt_used_omitted 'rekick does not consume new attempt id' 1 '        attemptUsed[workRoot][newAttemptId] = true;' '        // MUTANT: new attempt id not consumed.'
run_mutant rekick_active_attempt_wrong 'rekick stores old attempt id' 1 '        activeAttemptId = newAttemptId;' '        activeAttemptId = previousAttemptId;'
run_mutant rekick_deadline_not_updated 'rekick leaves stale deadline' 1 '        activeDeadline = afterState.deadline;' '        // MUTANT: active deadline not updated.'
run_mutant rekick_attempt_index_not_advanced 'rekick attempt index stays unchanged' 1 '        attemptIndex += 1;' '        attemptIndex += 0;'
run_mutant rekick_state_index_not_advanced 'rekick state index stays unchanged' 1 '        stateIndex += 1;' '        stateIndex += 0;'
run_mutant rekick_announce_before_commits 'rekick announces before ledger and active state updates' 1 '        IAsyncExitLedger(asyncExitLedger).rekick(ticketId, nextExternalKey, afterState.deadline);' $'        emit ExitRekicked(ticketId, workRoot, previousAttemptId, newAttemptId, attemptIndex + 1, afterState.deadline);\n        IAsyncExitLedger(asyncExitLedger).rekick(ticketId, nextExternalKey, afterState.deadline);'
run_mutant rekick_announce_after_ledger_before_local_commits 'rekick announces after ledger but before replay and active-state commits' 1 "$REKICK_EVENT" '        // MUTANT: rekick announcement moved before local commits.' 1 $'        IAsyncExitLedger(asyncExitLedger).rekick(ticketId, nextExternalKey, afterState.deadline);\n        attemptUsed[workRoot][newAttemptId] = true;' $'        IAsyncExitLedger(asyncExitLedger).rekick(ticketId, nextExternalKey, afterState.deadline);\n        emit ExitRekicked(ticketId, workRoot, previousAttemptId, newAttemptId, attemptIndex + 1, afterState.deadline);\n        attemptUsed[workRoot][newAttemptId] = true;'

run_mutant max_deposit_backing_guard_removed 'maxDeposit reports capacity despite deficient backing' 1 '        if (!balanceOk || physical < activeShares) return 0;' '        if (!balanceOk) return 0;'
run_mutant max_deposit_runtime_removed 'maxDeposit ignores venue runtime mutation' 1 '        if (receiver != controller || !_runtimeMatches()) return 0;' '        if (receiver != controller) return 0;'
run_mutant view_backing_guard_removed 'authenticated views ignore physical backing below rights' 1 $'        if (physical < activeShares) {\n            revert InsufficientAuthenticatedBacking(physical, activeShares);\n        }' '        // MUTANT: physical backing guard omitted.'
run_mutant deposit_runtime_guard_removed 'deposit loses typed runtime-mutation error' 1 $'        if (assets == 0) revert ZeroAssets();\n        _requireRuntime();' '        if (assets == 0) revert ZeroAssets();'
run_mutant start_runtime_guard_removed 'start loses typed runtime-mutation error' 1 $'        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);\n        _requireRuntime();' '        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);'
run_mutant checkpoint_runtime_guard_removed 'checkpoint loses typed runtime-mutation error' 1 $'        if (ticketId == 0) revert NoActiveRequest();\n        _requireRuntime();\n        workRoot = activeWorkRoot;\n        NativeStatus memory observed' $'        if (ticketId == 0) revert NoActiveRequest();\n        workRoot = activeWorkRoot;\n        NativeStatus memory observed'
run_mutant rekick_runtime_guard_removed 'rekick loses typed runtime-mutation error' 1 $'        if (ticketId == 0) revert NoActiveRequest();\n        _requireRuntime();\n        workRoot = activeWorkRoot;\n        uint64 deadline' $'        if (ticketId == 0) revert NoActiveRequest();\n        workRoot = activeWorkRoot;\n        uint64 deadline'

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
