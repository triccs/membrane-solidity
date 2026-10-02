#!/bin/bash
# PostToolUse hook: QA runs DURING skill creation, not after.
# Fires after Edit/Write/MultiEdit on a skill file (.claude/skills/*, .agents/skills/*)
# or on any file listed under `covers:` in some skill's QA.md (its tools/tests).
# Emits a reminder to run the `skill-qa` skill before reporting the skill done.
set -euo pipefail
PAYLOAD="$(cat)"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$PAYLOAD" "$REPO" <<'PY'
import json, re, sys
from pathlib import Path
try:
    fp = json.loads(sys.argv[1]).get("tool_input", {}).get("file_path", "")
except Exception:
    sys.exit(0)
if not fp:
    sys.exit(0)
m = re.search(r"/\.(?:claude|agents)/skills/([^/]+)/(.+)$", fp)
skill = None
if m:
    if m.group(2) == "QA.md":
        sys.exit(0)  # writing the record itself is the end of the QA pass
    skill = m.group(1)
else:
    repo = Path(sys.argv[2])
    try:
        rel = Path(fp).resolve().relative_to(repo).as_posix()
    except ValueError:
        sys.exit(0)
    for qa in (repo / ".claude" / "skills").glob("*/QA.md"):
        if re.search(rf"^\s*-\s*{re.escape(rel)}\s*:", qa.read_text(), re.M):
            skill = qa.parent.name
            break
if not skill:
    sys.exit(0)
msg = (f"Skill-QA gate: you just changed skill `{skill}` (or a file its QA covers). "
       "QA is part of creation: before you report this skill done, invoke the `skill-qa` "
       "skill, run its full pass, write/refresh "
       f".claude/skills/{skill}/QA.md, then `python3 scripts/check-skill-qa.py --stamp {skill}` "
       "and `python3 scripts/check-skill-qa.py` (CI fails on a missing or stale record).")
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": msg}}))
PY
