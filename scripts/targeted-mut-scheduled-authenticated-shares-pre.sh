#!/usr/bin/env bash
# Pre-edit L7 campaign for the stored ScheduledOneShot4626 authenticated-share mirror.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_REL='contracts/vaults/ScheduledOneShot4626.sol'
TEST_PATH='test/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol'
INTERFACE_REL='contracts/interfaces/IScheduledOneShot4626.sol'
VENUE_INTERFACE_REL='contracts/interfaces/IScheduledOneShotVenue.sol'
FACTORY_REL='contracts/vaults/ScheduledOneShot4626Factory.sol'
LEDGER_REL='contracts/vaults/AsyncExitLedger.sol'
LEDGER_INTERFACE_REL='contracts/interfaces/IAsyncExitLedger.sol'
EXTERNAL_VENUE_INTERFACE_REL='contracts/interfaces/IExternalVenue4626.sol'
EXPECTED_HASH='2a062524f06a4378c59817ef8c4a2c6c4fb7ea01040fbbd574b23ba26e973751'
EXPECTED_TEST_HASH='ef5867e5316107e25bb2a01ce15742ad2a120e267522b500483e0c8d8393a2c7'
EXPECTED_INTERFACE_HASH='e1315c007ab389413523b05b5e51ff61736f6607a9ccb2c13ae3fc8eb2bb8546'
EXPECTED_VENUE_INTERFACE_HASH='0aea637154809fa2fbde9eca721c531c955610e6af91619b2577e54df274d309'
EXPECTED_FACTORY_HASH='5db0a9a1a4f24061f5010f0c55cc574e49ca2ec53959aa23514eba4c1b3a2d6e'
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
EXPECTED_CHILD_ABI_HASH='7751bf32aa27ee168999a4b80fe11410bc8788d0137140d57d50aa138f2176b0'
EXPECTED_FACTORY_ABI_HASH='a8ea5ce490107448e1788dabafbcb6ba747c8e6d81971eb42aea873ee3df553d'
EXPECTED_TESTS=10
EXPECTED_MUTANTS=37
CANONICAL_TARGET="$ROOT/$TARGET_REL"
CANONICAL_TEST="$ROOT/$TEST_PATH"
RUNNER="$ROOT/scripts/targeted-mut-scheduled-authenticated-shares-pre.sh"
SANDBOX="$(mktemp -d /private/tmp/membrane-scheduled-authenticated-shares-pre.XXXXXX)"
RESULT_DIR="$SANDBOX/mutation-results/ScheduledAuthenticatedSharesDerivationPre"
SANDBOX_TARGET="$SANDBOX/$TARGET_REL"
ORIGINAL_TARGET="$RESULT_DIR/ScheduledOneShot4626.original.sol"
SUMMARY="$RESULT_DIR/results.tsv"
META="$RESULT_DIR/run-meta.txt"
PERSIST_DIR="$ROOT/mutation_campaign/ScheduledAuthenticatedSharesDerivationPre"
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
cp "$RUNNER" "$RESULT_DIR/targeted-mut-scheduled-authenticated-shares-pre.sh"
cp "$SANDBOX/$TEST_PATH" "$RESULT_DIR/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol"
assert_hash "$ORIGINAL_TARGET" "$EXPECTED_HASH" 'copied source'

assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$TARGET_REL:ScheduledOneShot4626" abi --json 2>"$RESULT_DIR/logs/child-abi.log" \
        | jq -cS . >"$RESULT_DIR/ScheduledOneShot4626.abi.normalized.json"
)
assert_hash "$RESULT_DIR/ScheduledOneShot4626.abi.normalized.json" "$EXPECTED_CHILD_ABI_HASH" 'child ABI'
assert_no_compiler_active
(
    cd "$SANDBOX"
    FOUNDRY_JOBS=1 forge inspect "$FACTORY_REL:ScheduledOneShot4626Factory" abi --json 2>"$RESULT_DIR/logs/factory-abi.log" \
        | jq -cS . >"$RESULT_DIR/ScheduledOneShot4626Factory.abi.normalized.json"
)
assert_hash "$RESULT_DIR/ScheduledOneShot4626Factory.abi.normalized.json" "$EXPECTED_FACTORY_ABI_HASH" 'factory ABI'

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
    (cd "$SANDBOX" && SCHEDULED_AUTH_ORDER_TRACE=1 FOUNDRY_JOBS=1 forge test --offline --threads 1 --match-path "$TEST_PATH" -vvv) >"$log" 2>&1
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

DEPOSIT_COMMIT=$'        authenticatedInnerShares += shares;\n        _mint(controller, shares);\n        emit Deposit(controller, controller, assets, shares);'
REQUEST_COMMIT=$'        authenticatedInnerShares -= shares;\n        _burn(controller, shares);\n        activeTicketId = ticketId;\n        activeExternalKey = externalKey;\n        _activeUnlockAt = unlockAt;\n        _activePendingAssets = pendingAssets;\n        emit ExitRequested(ticketId, externalKey, epoch, shares, reservedPrincipalBasis, unlockAt, pendingAssets);'

run_mutant deposit_mirror_omitted 'deposit omits mirror increase' 1 '        authenticatedInnerShares += shares;' '        // MUTANT: mirror increase omitted.'
run_mutant deposit_mirror_duplicated 'deposit increases mirror twice' 1 '        authenticatedInnerShares += shares;' $'        authenticatedInnerShares += shares;\n        authenticatedInnerShares += shares;'
run_mutant deposit_mirror_wrong_amount 'deposit increases mirror by assets' 1 '        authenticatedInnerShares += shares;' '        authenticatedInnerShares += assets;'
run_mutant deposit_mirror_uses_physical_total 'deposit assigns donated physical total' 1 '        authenticatedInnerShares += shares;' '        authenticatedInnerShares = innerAfter;'
run_mutant deposit_mint_omitted 'deposit omits outer mint' 1 '        _mint(controller, shares);' '        // MUTANT: outer mint omitted.'
run_mutant deposit_mint_duplicated 'deposit mints twice' 1 '        _mint(controller, shares);' $'        _mint(controller, shares);\n        _mint(controller, shares);'
run_mutant deposit_mint_wrong_amount 'deposit mints terminal assets' 1 '        _mint(controller, shares);' '        _mint(controller, assets);'
run_mutant deposit_mint_wrong_recipient 'deposit mints to child' 1 '        _mint(controller, shares);' '        _mint(address(this), shares);'
run_mutant deposit_supply_before_mirror 'deposit writes supply before mirror' 1 $'        authenticatedInnerShares += shares;\n        _mint(controller, shares);' $'        _mint(controller, shares);\n        authenticatedInnerShares += shares;'
run_mutant deposit_announce_before_commits 'deposit announces before commits' 1 "$DEPOSIT_COMMIT" $'        emit Deposit(controller, controller, assets, shares);\n        authenticatedInnerShares += shares;\n        _mint(controller, shares);'

run_mutant request_mirror_omitted 'request omits mirror decrease' 1 '        authenticatedInnerShares -= shares;' '        // MUTANT: mirror decrease omitted.'
run_mutant request_mirror_duplicated 'request decreases mirror twice' 1 '        authenticatedInnerShares -= shares;' $'        authenticatedInnerShares -= shares;\n        authenticatedInnerShares -= shares;'
run_mutant request_mirror_wrong_amount 'request decreases mirror by one fewer share' 1 '        authenticatedInnerShares -= shares;' '        authenticatedInnerShares -= shares - 1;'
run_mutant request_mirror_uses_physical_total 'request assigns donated physical total' 1 '        authenticatedInnerShares -= shares;' '        authenticatedInnerShares = innerAfter;'
run_mutant request_burn_omitted 'request omits outer burn' 1 '        _burn(controller, shares);' '        // MUTANT: outer burn omitted.'
run_mutant request_burn_duplicated 'request burns twice' 1 '        _burn(controller, shares);' $'        _burn(controller, shares);\n        _burn(controller, shares);'
run_mutant request_burn_wrong_amount 'request burns one fewer share' 1 '        _burn(controller, shares);' '        _burn(controller, shares - 1);'
run_mutant request_burn_wrong_recipient 'request burns child balance' 1 '        _burn(controller, shares);' '        _burn(address(this), shares);'
run_mutant request_supply_before_mirror 'request writes supply before mirror' 1 $'        authenticatedInnerShares -= shares;\n        _burn(controller, shares);' $'        _burn(controller, shares);\n        authenticatedInnerShares -= shares;'
run_mutant request_announce_before_commits 'request announces before mirror and burn' 1 "$REQUEST_COMMIT" $'        emit ExitRequested(ticketId, externalKey, epoch, shares, reservedPrincipalBasis, unlockAt, pendingAssets);\n        authenticatedInnerShares -= shares;\n        _burn(controller, shares);\n        activeTicketId = ticketId;\n        activeExternalKey = externalKey;\n        _activeUnlockAt = unlockAt;\n        _activePendingAssets = pendingAssets;'
run_mutant request_delta_guard_removed 'request accepts short venue-share retirement' 1 '        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);' '        // MUTANT: exact retirement guard omitted.'
run_mutant request_child_asset_guard_removed 'request accepts child asset mutation' 1 '        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));' '        // MUTANT: child asset rollback guard omitted.'
run_mutant request_controller_asset_guard_removed 'request accepts controller asset mutation' 1 '        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));' '        // MUTANT: controller asset rollback guard omitted.'
run_mutant request_zero_unlock_guard_removed 'request accepts a zero native unlock' 1 '        if (unlockAt == 0) revert NativeRequestNotOpened();' '        // MUTANT: native-open guard omitted.'
run_mutant request_pending_match_guard_removed 'request accepts returned/pending mismatch' 1 '        if (returnedAssets != pendingAssets) revert NativeRequestMismatch(returnedAssets, pendingAssets);' '        // MUTANT: returned/pending guard omitted.'
run_mutant request_wrong_beneficiary 'ledger assigns pending right to venue' 1 '            beneficiary: controller,' '            beneficiary: venue,'
run_mutant request_wrong_retired_units 'ledger records pending assets as retired shares' 1 '            retiredReceiptUnits: shares,' '            retiredReceiptUnits: pendingAssets,'
run_mutant request_wrong_reserved_basis 'ledger records retired shares as reserved basis' 1 '            reservedPrincipalBasis: reservedPrincipalBasis,' '            reservedPrincipalBasis: shares,'
run_mutant request_nonunique_key 'request key omits epoch' 1 '        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, epoch));' '        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue));'

run_mutant finalize_request_change_guard_removed 'finalize ignores native request mutation' 1 $'        if (beforeUnlock != _activeUnlockAt || beforePending != _activePendingAssets) {\n            revert NativeRequestChanged(_activeUnlockAt, beforeUnlock, _activePendingAssets, beforePending);\n        }' '        // MUTANT: request identity guard omitted.'
run_mutant finalize_terminal_status_guard_removed 'finalize accepts partial native claim' 1 '        if (afterUnlock != 0 || afterPending != 0) revert NativeRequestNotTerminal(afterUnlock, afterPending);' '        // MUTANT: terminal-status guard omitted.'
run_mutant finalize_active_share_guard_removed 'finalize permits pending claim to burn active shares' 1 '        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);' '        // MUTANT: active-share preservation guard omitted.'
run_mutant finalize_inner_receiver_guard_removed 'finalize accepts taxed child-to-controller delivery offset by venue top-up' 1 '        _requireIncrease(receiverBefore, token.balanceOf(receiver), amount);' '        // MUTANT: inner receiver-increase guard omitted.'
run_mutant finalize_receipt_record_omitted 'finalize omits terminal receipt accounting' 1 '        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);' '        // MUTANT: receipt record omitted.'
run_mutant finalize_settlement_omitted 'finalize omits terminal ledger settlement' 1 '        IAsyncExitLedger(asyncExitLedger).settle(ticketId);' '        // MUTANT: settlement omitted.'
run_mutant finalize_active_ticket_not_cleared 'finalize leaves active ticket live' 1 '        activeTicketId = 0;' '        // MUTANT: active ticket not cleared.'
run_mutant deposit_backing_guard_removed 'deposit accepts existing active-share deficit' 1 $'        if (innerBefore < authenticatedInnerShares) {\n            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedInnerShares);\n        }\n        token.forceApprove(venue, assets);' $'        // MUTANT: deposit backing guard omitted.\n        token.forceApprove(venue, assets);'

cp "$ORIGINAL_TARGET" "$SANDBOX_TARGET"
assert_canonical
printf '== result: ATTEMPTED=%d KILLED=%d SURVIVED=%d ERRORS=%d ==\nevidence: %s\n' "$ATTEMPTED" "$KILLED" "$SURVIVED" "$ERRORS" "$RESULT_DIR"
{
    printf 'runner_sha256\t%s\n' "$RUNNER_HASH"
    printf 'target_sha256\t%s\n' "$EXPECTED_HASH"
    printf 'focused_test_sha256\t%s\n' "$EXPECTED_TEST_HASH"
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
