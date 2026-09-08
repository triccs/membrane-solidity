#!/bin/bash
# PostToolUse hook for membrane-solidity.
# Fires after Edit/Write/MultiEdit. If the edited file is a .sol under
# contracts/, emits a reminder telling the agent to update the matching
# verbose-spec doc at specs/verbose/.
#
# Reads tool-call JSON from stdin (per Claude Code hook protocol).
# Writes a hookSpecificOutput JSON to stdout when relevant; otherwise
# stays silent.

set -euo pipefail

# Read the entire stdin payload.
PAYLOAD="$(cat)"

# Extract the file_path field via python (avoids jq dep). Empty string if missing.
FILE_PATH="$(python3 -c "
import json, sys
try:
    d = json.loads('''$PAYLOAD''')
    print(d.get('tool_input', {}).get('file_path', ''))
except Exception:
    print('')
" 2>/dev/null || echo "")"

# Bail if no file. Otherwise route based on path: contracts → verbose specs;
# canonical spec docs → verbose specs (cross-ref sync).
if [ -z "$FILE_PATH" ]; then exit 0; fi

KIND=""  # "contract" or "spec_doc"
case "$FILE_PATH" in
  */membrane-solidity/contracts/*.sol) KIND="contract" ;;
  */membrane-solidity/specs/AUTONOMOUS_COLLATERAL.md|\
  */membrane-solidity/specs/BAD_DEBT_WATERFALL.md|\
  */membrane-solidity/specs/CAPITAL_LOSS_SURFACE.md|\
  */membrane-solidity/specs/SOLIDITY_PORT_GUIDE.md|\
  */membrane-solidity/specs/SPEC_MAP.md)
    KIND="spec_doc" ;;
  *) exit 0 ;;
esac

# Map source file → verbose spec target.
SPEC=""
if [ "$KIND" = "contract" ]; then
  case "$FILE_PATH" in
    */contracts/Cdp.sol|*/contracts/Debt.sol|*/contracts/LiquidationEngine.sol|*/contracts/LiqQueue.sol|*/contracts/lib/CdpInternal.sol)
      SPEC="specs/verbose/01-credit-core.md" ;;
    */contracts/Transmuter.sol|*/contracts/LtvDisco.sol|*/contracts/RevenueDistributor.sol|*/contracts/Auction.sol)
      SPEC="specs/verbose/02-tranche-disco-revenue.md" ;;
    */contracts/Governance.sol|*/contracts/Staking.sol|*/contracts/Vesting.sol|*/contracts/Acquisition.sol|*/contracts/SystemDiscounts.sol|*/contracts/PointsSystem.sol)
      SPEC="specs/verbose/03-auxiliary-economic.md" ;;
    */contracts/Oracle.sol|*/contracts/TwalOracle.sol|*/contracts/Collateral.sol|*/contracts/lib/*.sol|*/contracts/interfaces/*.sol)
      SPEC="specs/verbose/04-infrastructure.md" ;;
    *)
      # Invariant libraries or anything else under contracts/.
      SPEC="specs/verbose/00-protocol-architecture.md" ;;
  esac
else
  # Canonical spec doc edits → primarily affect 00-protocol-architecture,
  # but the reminder asks the agent to cross-check ALL verbose specs for
  # stale section references (e.g. citing §8 of AUTONOMOUS_COLLATERAL when
  # the content moved to §9).
  SPEC="specs/verbose/00-protocol-architecture.md (+ cross-check 01/02/03/04 for stale §N references)"
fi

# Emit JSON to stdout per Claude Code hook protocol.
# additionalContext is appended to the next agent turn as system context.
BASENAME="$(basename "$FILE_PATH")"
export BASENAME SPEC KIND
python3 - <<'PY'
import json, os
basename = os.environ["BASENAME"]
spec = os.environ["SPEC"]
kind = os.environ["KIND"]
if kind == "contract":
    msg = (
        f"Spec-sync reminder: you just modified contract {basename}. "
        f"The corresponding verbose spec lives at {spec}. "
        "If the change is material — new state variable, new "
        "external function, changed precondition, new invariant, "
        "new REMEDIATION marker, or new cross-organ call — "
        "invoke the `sync-verbose-specs` skill to update the spec. "
        "Purely cosmetic edits (comments, whitespace, formatting) "
        "do not require a spec update."
    )
else:  # spec_doc
    msg = (
        f"Spec-sync reminder: you just modified canonical spec doc "
        f"{basename}. The verbose specs at {spec} likely contain "
        "cross-references (§N citations) to the section you changed. "
        "Invoke the `sync-verbose-specs` skill: (1) grep the verbose "
        f"specs for references to {basename}, (2) verify section "
        "numbers and titles still match the new structure, (3) update "
        "stale citations. Renumber-only edits also require this pass."
    )
payload = {
    "hookSpecificOutput": {
        "hookEventName": "PostToolUse",
        "additionalContext": msg,
    }
}
print(json.dumps(payload))
PY
