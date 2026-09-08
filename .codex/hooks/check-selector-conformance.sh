#!/bin/bash
# PostToolUse hook for membrane-solidity.
# Fires after Edit/Write/MultiEdit. If the edited file is a .sol under
# contracts/, runs the BUILD-FREE half of the selector-conformance gate and
# emits a reminder when a new interface is used as a call target without being
# classified in scripts/selector-conformance.json.
#
# WHY THIS EXISTS AT EDIT TIME AND NOT ONLY IN CI
# ----------------------------------------------
# Three shipped defects (RevenueDistributor -> Transmuter, Vesting -> Staking,
# LtvDisco -> PointsSystem) were calls to selectors the callee did not
# implement. Solidity type-checks `IFoo(addr).bar()` against the INTERFACE, not
# against what `addr` actually implements, so they compiled clean; every test
# passed because every test supplied its own mock implementing the phantom
# interface. `.claude/skills/membrane-validation-and-qa` already carried a
# negative-control rule that would have caught them, and it did not fire —
# because nothing made it fire. This hook is that "something".
#
# It deliberately does NOT run the ABI half of the gate: that needs `out/`,
# and a `forge build` here is ~9 minutes. The classification check is pure
# source + JSON and runs in <1s. CI (`.github/workflows/foundry.yml`,
# build-and-size job) runs the full check with ABIs.
#
# Reads tool-call JSON from stdin (per Claude Code hook protocol).
# Writes hookSpecificOutput JSON to stdout when relevant; otherwise silent.
# NEVER blocks: a hook that fails the edit on a false positive gets disabled,
# and a disabled hook catches nothing.

set -uo pipefail

PAYLOAD="$(cat)"

FILE_PATH="$(python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(d.get('tool_input', {}).get('file_path', ''))
except Exception:
    print('')
" <<<"$PAYLOAD" 2>/dev/null || echo "")"

[ -n "$FILE_PATH" ] || exit 0

# Only Solidity sources under contracts/ can introduce a cross-contract call.
case "$FILE_PATH" in
  */contracts/*.sol) ;;
  *) exit 0 ;;
esac

# Resolve the repo root from the edited file so this works from any worktree.
REPO_ROOT="${FILE_PATH%%/contracts/*}"
SCRIPT="$REPO_ROOT/scripts/check-selector-conformance.py"
[ -f "$SCRIPT" ] || exit 0

OUTPUT="$(cd "$REPO_ROOT" && python3 "$SCRIPT" --source-only 2>&1)"
STATUS=$?

[ "$STATUS" -eq 0 ] && exit 0

# Escape for JSON embedding.
REASON="$(python3 -c "
import json, sys
print(json.dumps(sys.stdin.read()))
" <<<"$OUTPUT" 2>/dev/null || echo '\"selector-conformance check reported an issue\"')"

cat <<JSON
{
  "hookSpecificOutput": {
    "hookEventName": "PostToolUse",
    "additionalContext": ${REASON}
  }
}
JSON
exit 0
