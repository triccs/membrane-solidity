#!/usr/bin/env python3
"""Fixture test for the deepen-prompt plugin hook (hooks/deepen-prompt.py).

Stdlib only, no network, no Foundry. Runs the hook as Claude Code does: the
payload goes in on stdin, the reminder (if any) comes out on stdout.
"""
from pathlib import Path
import json
import os
import subprocess
import tempfile
import time

PLUGIN = Path(__file__).resolve().parent.parent
HOOK = PLUGIN / "hooks/deepen-prompt.py"
HOOKS_JSON = PLUGIN / "hooks/hooks.json"
MANIFEST = PLUGIN / ".claude-plugin/plugin.json"


def run(stdin, env_extra=None, claims=None):
    env = {k: v for k, v in os.environ.items() if k != "DEEPEN_PROMPT"}
    env["DEEPEN_PROMPT_CLAIMS_DIR"] = claims or tempfile.mkdtemp()  # a fresh folder: no dedupe
    env.update(env_extra or {})
    data = stdin if isinstance(stdin, bytes) else stdin.encode("utf-8")
    p = subprocess.run(["python3", str(HOOK)], input=data, capture_output=True, env=env)
    assert p.returncode == 0, (stdin, p.returncode, p.stderr)
    assert p.stderr == b"", p.stderr  # no traceback and no internal-error line
    return p.stdout.decode("utf-8")


def payload(prompt, session="s"):
    return json.dumps({"session_id": session, "hook_event_name": "UserPromptSubmit", "prompt": prompt})


def fires(stdin, **kw):
    out = run(stdin, **kw)
    if not out.strip():
        return False
    ctx = json.loads(out)["hookSpecificOutput"]
    assert ctx["hookEventName"] == "UserPromptSubmit", ctx
    assert "`deepen-prompt` skill" in ctx["additionalContext"], ctx
    assert "`deepen-prompt:deepen-prompt`" in ctx["additionalContext"], ctx
    return True


def main():
    task = "Create a state machine for all of membrane-solidity and membrane-app"
    # fires on a real task prompt, including unicode and leading whitespace
    assert fires(payload(task))
    assert fires(payload("  \n" + task))
    assert fires(payload("Écris une machine à états pour le protocole — merci 🙏"))
    assert fires(payload("Explain the RAW: liquidation path please"))  # `raw:` only counts as a prefix
    # exactly MIN_WORDS words fires, one fewer does not
    assert fires(payload("fix the oracle test"))
    assert not fires(payload("push it now"))
    # exempt prompts: opt-out prefix (any case), slash command, short reply, empty
    assert not fires(payload("raw: " + task))
    assert not fires(payload("RAW: " + task))
    assert not fires(payload("/code-review high --comment on the oracle PR"))
    assert not fires(payload("  raw: " + task))
    assert not fires(payload("\n/code-review high --comment on the oracle PR"))
    assert not fires(payload("yes"))
    # harness envelopes are not user prompts
    assert not fires(payload("Another Claude session sent a message:\n<agent-message from=\"a1\">\n" + task))
    assert not fires(payload("<agent-message from=\"a1\"> " + task))
    assert not fires(payload("<task-notification> " + task))
    assert not fires(payload('<wake reason="external-event"> ' + task))
    assert fires(payload("Summarise <agent-message> handling for me please"))  # only as a prefix
    assert not fires(payload("   "))
    # session opt-out
    assert not fires(payload(task), env_extra={"DEEPEN_PROMPT": "off"})
    assert not fires(payload(task), env_extra={"DEEPEN_PROMPT": " OFF "})
    assert fires(payload(task), env_extra={"DEEPEN_PROMPT": "on"})
    # bad input never blocks the prompt and never prints a traceback
    for bad in ["", "not json", "[]", "null", '{"prompt": 5}', '{"other": "x"}', b"\xff\xfe\x00"]:
        assert not fires(bad), bad
    # one reminder per prompt: a second hook run (plugin + repo copy) on the same prompt is silent
    shared = tempfile.mkdtemp()
    assert fires(payload(task), claims=shared)
    assert not fires(payload(task), claims=shared)
    assert fires(payload(task, session="other"), claims=shared)  # another session
    assert fires(payload(task + " now"), claims=shared)  # another prompt
    for name in os.listdir(shared):  # an old claim: the same prompt sent again later
        old = time.time() - 60
        os.utime(os.path.join(shared, name), (old, old))
    assert fires(payload(task), claims=shared)
    # concurrent runs (as Claude Code starts them): exactly one prints
    shared = tempfile.mkdtemp()
    env = {**os.environ, "DEEPEN_PROMPT_CLAIMS_DIR": shared}
    procs = [subprocess.Popen(["python3", str(HOOK)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=env) for _ in range(4)]
    outs = [p.communicate(payload(task).encode()) for p in procs]
    assert all(p.returncode == 0 for p in procs) and all(e == b"" for _, e in outs), outs
    assert sum(1 for o, _ in outs if o.strip()) == 1, outs
    # an unwritable claim folder must not suppress the reminder
    blocked = os.path.join(tempfile.mkdtemp(), "file")
    open(blocked, "w").close()
    assert fires(payload(task), claims=os.path.join(blocked, "sub"))
    # SIGPIPE: stdout whose reader already closed must not raise or print
    r, w = os.pipe()
    os.close(r)
    p = subprocess.run(["python3", str(HOOK)], input=payload(task).encode(), stdout=w,
                       stderr=subprocess.PIPE)
    os.close(w)
    assert p.returncode == 0 and p.stderr == b"", (p.returncode, p.stderr)
    # the plugin registers the hook for UserPromptSubmit, and the skill the reminder names exists
    hooks = json.loads(HOOKS_JSON.read_text())["hooks"]["UserPromptSubmit"]
    cmds = [h["command"] for group in hooks for h in group["hooks"]]
    assert any("${CLAUDE_PLUGIN_ROOT}/hooks/deepen-prompt.py" in c for c in cmds), cmds
    name = json.loads(MANIFEST.read_text())["name"]
    skill = PLUGIN / "skills" / name / "SKILL.md"
    assert skill.exists() and f"name: {name}" in skill.read_text(), skill
    print("test-deepen-prompt: all cases pass")


if __name__ == "__main__":
    main()
