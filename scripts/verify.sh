#!/usr/bin/env bash
# verify.sh — ONE verification entrypoint. Runs the repo's gates and writes an
# evidence packet an agent (or a reviewer) can read instead of trusting a summary.
#
# Usage:
#   scripts/verify.sh            # same as --quick
#   scripts/verify.sh --quick    # static gates only: NOTHING compiles
#   scripts/verify.sh --full     # + forge build, EIP-170 size gate, selector
#                                #   conformance on fresh artifacts, all test chunks
#   scripts/verify.sh --list     # print the gate table and exit
#
# Output: verification/packet.json + verification/packet.md (+ verification/logs/<gate>.log)
#   git sha, branch, dirty flag, timestamp, mode, verdict, and per gate:
#   name, command, status, exit code, duration, advisory flag, reason, last 20 output lines.
#
# STATUS CONTRACT — do not weaken it:
#   PASS     the gate ran and exited 0.
#   FAIL     the gate ran and exited 1 (every wrapped gate uses 1 = "found a problem").
#   ERROR    the gate ran and exited anything else (2 = tooling error, 127, signals).
#   NOT_RUN  the gate did not execute its check: a required tool is missing, it is
#            full-only and this is --quick, a dependency gate did not PASS, or the
#            gate exited with its documented "precondition unmet" code (e.g.
#            selector conformance exits 2 when out/ build artifacts are missing).
#            Every NOT_RUN carries a reason. A gate that did not run is NEVER PASS.
#   Overall exit: 0 only if no NON-ADVISORY gate is FAIL or ERROR; else 1.
#   Advisory gates (forge fmt --check, coverage completeness) run and report
#   PASS/FAIL like any other, are labelled advisory, and do not set the verdict.
#   NOT_RUN gates do not fail the run, but the packet lists them first: a green
#   --quick says nothing about anything --full would have checked.
#
# Gate table (one per line, `|`-separated; the command is the last field):
#   name | modes | advisory | tools | notrun_exit | depends | command
#     modes:       both | quick | full
#     tools:       space-separated binaries that must be on PATH
#     notrun_exit: exit code that means "precondition unmet" -> NOT_RUN ("-" = none)
#     depends:     gate that must PASS first, else NOT_RUN ("-" = none)
#
# Env (tests use these): VERIFY_GATES_FILE (replace the gate table),
#   VERIFY_ROOT (repo root), VERIFY_OUT_DIR (default <root>/verification).
#
# Compatibility: macOS bash 3.2 (no associative arrays, no mapfile).
set -uo pipefail

ROOT="${VERIFY_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || { echo "verify: cannot cd to $ROOT" >&2; exit 2; }
OUT="${VERIFY_OUT_DIR:-$ROOT/verification}"
MODE=quick
LIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --quick) MODE=quick; shift;;
    --full) MODE=full; shift;;
    --list) LIST=1; shift;;
    -h|--help) sed -n '2,/^# Compatibility/p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "verify: unknown option $1" >&2; exit 2;;
  esac
done

default_gates() {
cat <<'GATES'
guards|both|0|python3|-|-|python3 scripts/check-guards.py
state-machines|both|0|python3|-|-|python3 scripts/check-state-machines.py
factory-checks-tests|both|0|python3 bash|-|-|python3 scripts/tests/test_factory_checks.py
state-machine-registry-tests|both|0|python3|-|-|python3 scripts/test-state-machine.py
state-machine-registry|both|0|python3|-|-|python3 scripts/state-machine.py check
share-mint-sites-selftest|both|0|python3|-|-|python3 scripts/check-share-mint-sites.py --self-test
share-mint-sites|both|0|python3|-|-|python3 scripts/check-share-mint-sites.py
denom-key-selftest|both|0|python3|-|-|python3 scripts/check-denom-key-conformance.py --self-test
denom-key|both|0|python3|-|-|python3 scripts/check-denom-key-conformance.py
unguarded-mutators-selftest|both|0|python3|-|-|python3 scripts/check-unguarded-mutators.py --self-test
unguarded-mutators|both|0|python3|-|-|python3 scripts/check-unguarded-mutators.py --verbose
trycatch-selftest|both|0|python3|-|-|python3 scripts/check-trycatch-codesize.py --self-test
trycatch-codesize|both|0|python3|-|-|python3 scripts/check-trycatch-codesize.py --advisory
swallowed-catch-selftest|both|0|python3|-|-|python3 scripts/test-swallowed-catch.py
swallowed-catch|both|0|bash|-|-|bash scripts/check-swallowed-catch.sh
selector-conformance|quick|0|python3|2|-|python3 scripts/check-selector-conformance.py --advisory
skill-qa|both|0|python3|-|-|python3 scripts/check-skill-qa.py && python3 scripts/test-skill-qa.py
controlled-english|both|0|python3|-|-|python3 .claude/skills/asd-ste100/scripts/ste-lint.py --selftest && python3 scripts/test-ste.py && python3 scripts/check-ste.py
deepen-prompt-hook-test|both|0|python3|-|-|python3 plugins/deepen-prompt/tests/test_hook.py
forge-fmt|both|1|forge|-|-|forge fmt --check
forge-build|full|0|forge|-|-|forge build
contract-sizes|full|0|forge|-|-|bash scripts/check-sizes.sh
selector-conformance-built|full|0|python3|-|forge-build|python3 scripts/check-selector-conformance.py --advisory
test-chunked|full|0|forge|-|forge-build|bash scripts/test-chunked.sh
coverage-completeness|full|1|python3|2|-|bash scripts/check-coverage-completeness.sh lcov.info
GATES
}

if [ -n "${VERIFY_GATES_FILE:-}" ]; then
  GATES="$(cat "$VERIFY_GATES_FILE")" || { echo "verify: cannot read $VERIFY_GATES_FILE" >&2; exit 2; }
else
  GATES="$(default_gates)"
fi
if [ "$LIST" = 1 ]; then printf '%s\n' "$GATES"; exit 0; fi

command -v python3 >/dev/null 2>&1 || { echo "verify: python3 is required to write the packet" >&2; exit 2; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }

rm -rf "$OUT/logs"
mkdir -p "$OUT/logs" || { echo "verify: cannot create $OUT" >&2; exit 2; }
REC="$OUT/.records"
: > "$REC"
SEP=$'\x1f'
PASSED=" "   # space-delimited names of gates that PASSed (for `depends`)

record() {  # name command status rc duration_ms advisory reason log
  printf '%s\n' "$1$SEP$2$SEP$3$SEP$4$SEP$5$SEP$6$SEP$7$SEP$8" >> "$REC"
  printf '  %-30s %-8s %6sms%s\n' "$1" "$3" "$5" "$( [ -n "$7" ] && printf '  (%s)' "$7")"
}

echo "verify: mode=$MODE root=$ROOT"
while IFS='|' read -r name modes advisory tools notrun deps cmd; do
  case "$name" in ''|'#'*) continue;; esac
  log="$OUT/logs/$name.log"
  : > "$log"
  if [ "$modes" = full ] && [ "$MODE" = quick ]; then
    record "$name" "$cmd" NOT_RUN "" 0 "$advisory" "full-only gate (compiles or needs build output); run scripts/verify.sh --full" "$log"; continue
  fi
  if [ "$modes" = quick ] && [ "$MODE" = full ]; then
    record "$name" "$cmd" NOT_RUN "" 0 "$advisory" "quick-mode variant; --full reruns it on fresh build artifacts" "$log"; continue
  fi
  missing=""
  for t in $tools; do command -v "$t" >/dev/null 2>&1 || missing="$missing $t"; done
  if [ -n "$missing" ]; then
    record "$name" "$cmd" NOT_RUN "" 0 "$advisory" "tool not on PATH:$missing" "$log"; continue
  fi
  if [ "$deps" != "-" ] && [ -n "$deps" ]; then
    case "$PASSED" in *" $deps "*) ;; *)
      record "$name" "$cmd" NOT_RUN "" 0 "$advisory" "dependency gate '$deps' did not PASS" "$log"; continue;;
    esac
  fi
  t0="$(now_ms)"
  bash -c "$cmd" > "$log" 2>&1 < /dev/null
  rc=$?
  dur=$(( $(now_ms) - t0 ))
  reason=""
  if [ "$rc" = 0 ]; then st=PASS; PASSED="$PASSED$name "
  elif [ "$notrun" != "-" ] && [ "$rc" = "$notrun" ]; then
    st=NOT_RUN; reason="precondition unmet (documented exit $rc): $(grep -v '^[[:space:]]*$' "$log" | tail -1 | cut -c1-160)"
  elif [ "$rc" = 1 ]; then st=FAIL
  else st=ERROR; reason="unexpected exit $rc"
  fi
  record "$name" "$cmd" "$st" "$rc" "$dur" "$advisory" "$reason" "$log"
done <<EOF
$GATES
EOF

GIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
if git rev-parse --git-dir >/dev/null 2>&1; then
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then GIT_DIRTY=true; else GIT_DIRTY=false; fi
else GIT_DIRTY=unknown; fi

python3 - "$REC" "$OUT" "$MODE" "$GIT_SHA" "$GIT_BRANCH" "$GIT_DIRTY" <<'PY'
import json, sys, datetime
rec, out, mode, sha, branch, dirty = sys.argv[1:7]
gates = []
for line in open(rec, encoding="utf-8", errors="replace"):
    f = line.rstrip("\n").split("\x1f")
    if len(f) != 8:
        continue
    name, cmd, st, rc, dur, adv, reason, log = f
    try:
        tail = [l.rstrip("\n") for l in open(log, encoding="utf-8", errors="replace")][-20:]
    except OSError:
        tail = []
    gates.append({"name": name, "command": cmd, "status": st,
                  "exit_code": int(rc) if rc not in ("",) else None,
                  "duration_ms": int(dur), "advisory": adv == "1", "reason": reason or None,
                  "log": log, "output_tail": tail})
blocking_bad = [g["name"] for g in gates if not g["advisory"] and g["status"] in ("FAIL", "ERROR")]
counts = {s: sum(g["status"] == s for g in gates) for s in ("PASS", "FAIL", "ERROR", "NOT_RUN")}
packet = {
    "schema": "membrane-verify-packet/1",
    "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    "mode": mode, "git": {"sha": sha, "branch": branch,
                          "dirty": {"true": True, "false": False}.get(dirty)},
    "verdict": "FAIL" if blocking_bad else "PASS",
    "verdict_rule": "PASS iff no non-advisory gate is FAIL or ERROR; NOT_RUN gates are listed, never counted as PASS",
    "counts": counts, "blocking_failures": blocking_bad,
    "not_run": [{"name": g["name"], "reason": g["reason"]} for g in gates if g["status"] == "NOT_RUN"],
    "gates": gates,
}
json.dump(packet, open(f"{out}/packet.json", "w"), indent=2)
md = [f"# Verification packet - {packet['verdict']}", "",
      f"- mode: `{mode}`  timestamp: {packet['timestamp']}",
      f"- git: `{sha}` on `{branch}`, dirty: {dirty}",
      f"- counts: " + ", ".join(f"{k} {v}" for k, v in counts.items()),
      f"- blocking failures: {', '.join(blocking_bad) or 'none'}", "",
      "| gate | status | exit | ms | advisory | reason |", "|---|---|---|---|---|---|"]
for g in gates:
    md.append(f"| {g['name']} | {g['status']} | {'' if g['exit_code'] is None else g['exit_code']} | "
              f"{g['duration_ms']} | {'yes' if g['advisory'] else ''} | {(g['reason'] or '').replace('|', '/')} |")
md += ["", "## Output tails (last 20 lines)", ""]
for g in gates:
    if g["output_tail"]:
        md += [f"### {g['name']} - {g['status']}", "", "```", *g["output_tail"], "```", ""]
open(f"{out}/packet.md", "w").write("\n".join(md) + "\n")
print(f"verify: verdict {packet['verdict']}  " + "  ".join(f"{k}={v}" for k, v in counts.items()))
if blocking_bad:
    print("verify: blocking failures: " + ", ".join(blocking_bad))
print(f"verify: packet -> {out}/packet.json, {out}/packet.md")
sys.exit(1 if blocking_bad else 0)
PY
rc=$?
rm -f "$REC"
exit "$rc"
