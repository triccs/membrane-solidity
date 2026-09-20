#!/bin/bash
# PostToolUse hook for membrane-solidity.
# Fires after Edit/Write/MultiEdit. If the edited file is a .sol under
# contracts/, runs the BUILD-FREE half of the unguarded-mutator classification
# gate and emits a reminder when a state-mutating external function has no
# recognized caller gate and no entry in scripts/unguarded-mutators.json.
#
# WHY THIS EXISTS AT EDIT TIME AND NOT ONLY IN CI
# ----------------------------------------------
# When a contract is SPLIT, every function that moves onto the split-off piece
# keeps the caller set it had while it was INTERNAL to the original. Solidity
# carries nothing over: `internal` becomes `external` and the caller set
# silently widens from one organ to the whole world. `LiquidationEngine
# .liquidate` shipped `external nonReentrant` with no sender check while the
# solvency gate stayed behind on `Cdp.liquidate`, so anyone could recall a
# HEALTHY borrower's venue funds and arm their delay timer (owner ruling
# 2026-09-17, change-control N12).
#
# The moment that matters is the edit that widens the surface — while the author
# still remembers who used to be allowed to call it. A CI failure an hour later
# arrives after the reasoning is gone. Change-control N9: a recurring class gets
# a GATE, not a reminder; this is the fast half of that gate.
#
# It deliberately does NOT run the ABI cross-check: that needs `out/`, and a
# `forge build` here is ~9 minutes. Source + JSON only, about a second. CI
# (`.github/workflows/foundry.yml`, build-and-size job) runs the full check with
# ABIs, where a parser miss fails closed.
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

# Only Solidity sources under contracts/ can widen an authorization surface.
case "$FILE_PATH" in
  */contracts/*.sol) ;;
  *) exit 0 ;;
esac

# Resolve the repo root from the edited file so this works from any worktree.
REPO_ROOT="${FILE_PATH%%/contracts/*}"
SCRIPT="$REPO_ROOT/scripts/check-unguarded-mutators.py"
[ -f "$SCRIPT" ] || exit 0

OUTPUT="$(cd "$REPO_ROOT" && python3 "$SCRIPT" --source-only 2>&1)"
STATUS=$?

[ "$STATUS" -eq 0 ] && exit 0

# Escape for JSON embedding.
REASON="$(python3 -c "
import json, sys
print(json.dumps(sys.stdin.read()))
" <<<"$OUTPUT" 2>/dev/null || echo '"unguarded-mutator check reported an issue"')"

cat <<JSON
{
  "hookSpecificOutput": {
    "hookEventName": "PostToolUse",
    "additionalContext": ${REASON}
  }
}
JSON
exit 0
