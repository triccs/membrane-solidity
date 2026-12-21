#!/usr/bin/env python3
"""Fixture test of scripts/check-known-red.py. Stdlib only, no network, no Foundry."""
import importlib.util, json, os, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "check-known-red.py")
spec = importlib.util.spec_from_file_location("ckr", TOOL)
ckr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ckr)

LOG = """2026-01-01T00:00:00.0000000Z     FAIL        3 suites, 10 passed, 2 failed, 0 skipped in 9s  -- .chunk-logs/chunk-8-root-a.log
2026-01-01T00:00:00.0000000Z                 [FAIL: EvmError: Revert] test_alpha() (gas: 1)
2026-01-01T00:00:00.0000000Z                 [FAIL: bad sum: 1 != 2] test_beta() (gas: 2)
2026-01-01T00:00:00.0000000Z   FINAL VERDICT: FAIL -- 2 failing test(s) in 1 chunk(s): 8:root-a(2 failed)
"""
KNOWN = {"run_id": 1, "jobs": {"deploy conformance (sim)": "success", "coverage": "failure", "test chunk 8": "failure"},
         "chunks": {"8-root-a": {"failed_count": 2, "tests": {"test_alpha": ["EvmError: Revert"], "test_beta": ["bad sum: 1 != 2"]}}}}
fails = []
total = [0]


def check(name, cond):
    total[0] += 1
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)


def run(args, logs=None, known=KNOWN):
    with tempfile.TemporaryDirectory() as d:
        kp = os.path.join(d, "known.json")
        json.dump(known, open(kp, "w"))
        argv = [sys.executable, TOOL, "--known", kp] + args
        if logs is not None:
            ld = os.path.join(d, "it's logs")  # a path with an apostrophe and a space
            os.mkdir(ld)
            for n, t in logs.items():
                open(os.path.join(ld, n), "w").write(t)
            argv += ["--logs", ld]
        r = subprocess.run(argv, capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr


# parser
p = ckr.parse_log(LOG)
check("parser reads the chunk, both tests and the verdict count", p == {"8-root-a": {"failed_count": 2, "tests": {"test_alpha": ["EvmError: Revert"], "test_beta": ["bad sum: 1 != 2"]}}})
check("parser strips colour codes", "test_alpha" in ckr.parse_log(LOG.replace("[FAIL", "\x1b[31m[FAIL"))["8-root-a"]["tests"])

# same red as the baseline
rc, out = run([], {"a.log": LOG})
check("same red set exits 0", rc == 0 and "NO WORSE" in out)

# a new failing test
rc, out = run([], {"a.log": LOG.replace("test_beta", "test_gamma")})
check("a new failing test exits 1 and is named", rc == 1 and "test_gamma" in out and "WORSE" in out)

# more failures than the baseline, names missing from the log
rc, out = run([], {"a.log": LOG.replace("(2 failed)", "(5 failed)")})
check("a higher failure count exits 1", rc == 1 and "5 failing tests, the baseline has 2" in out)

# fewer failures is not worse and is reported
one = "\n".join(l for l in LOG.splitlines() if "test_beta" not in l).replace("(2 failed)", "(1 failed)") + "\n"
rc, out = run([], {"a.log": one})
check("a fixed test exits 0 and is reported", rc == 0 and "FIXED" in out and "test_beta" in out)

# the same test failing in a second suite
rc, out = run([], {"a.log": LOG.replace("] test_alpha() (gas: 1)", "] test_alpha() (gas: 1)\nx   [FAIL: EvmError: Revert] test_alpha() (gas: 1)")})
check("one more failing suite of a known name exits 1", rc == 1)
K3 = json.loads(json.dumps(KNOWN))
K3["chunks"]["8-root-a"]["failed_count"] = 3  # one failure of the baseline is not named in its log
rc, out = run([], {"a.log": LOG.replace("] test_alpha() (gas: 1)", "] test_alpha() (gas: 1)\nx   [FAIL: EvmError: Revert] test_alpha() (gas: 1)").replace("(2 failed)", "(3 failed)")}, known=K3)
check("one more failing suite is caught when the count does not rise", rc == 1 and "more suites" in out)

# jobs
w, f = ckr.compare(KNOWN, {"deploy conformance (sim)": "failure"}, {})
check("a job green on the baseline and red now is worse", len(w) == 1 and "deploy conformance" in w[0])
w, f = ckr.compare(KNOWN, {"coverage": "failure", "test (aggregate)": "failure"}, {})
check("a job red on the baseline, and the aggregate job, are not worse", w == [])
w, f = ckr.compare(KNOWN, {"brand new job": "failure"}, {})
check("a red job that the baseline does not know is worse", len(w) == 1)
w, f = ckr.compare(KNOWN, {"coverage": "success"}, {})
check("a job that turned green is reported as fixed", w == [] and len(f) == 1)

# bad input: a clear message, exit 2, no traceback
for name, args, logs in (("no argument", [], None), ("both arguments", ["--run", "1"], {"a.log": LOG}), ("a run id that is not a number", ["--run", "abc; rm"], None),
                         ("an unknown flag", ["--nope"], None)):
    rc, out = run(args, logs)
    check("%s exits 2 with no traceback" % name, rc == 2 and "Traceback" not in out)
rc, out = run(["--run", "abc; rm"])
check("a bad run id is refused before any call to gh", rc == 2 and "must be a number" in out)
with tempfile.TemporaryDirectory() as d:
    r = subprocess.run([sys.executable, TOOL, "--logs", os.path.join(d, "missing")], capture_output=True, text=True)
    check("a missing directory exits 2 with no traceback", r.returncode == 2 and "Traceback" not in r.stderr)
    r = subprocess.run([sys.executable, TOOL, "--logs", d], capture_output=True, text=True)
    check("an empty directory exits 2 with no traceback", r.returncode == 2 and "Traceback" not in r.stderr)
    open(os.path.join(d, "a.log"), "w").write(LOG)
    r = subprocess.run([sys.executable, TOOL, "--logs", d, "--known", os.path.join(d, "nope.json")], capture_output=True, text=True)
    check("a missing baseline exits 2 with no traceback", r.returncode == 2 and "Traceback" not in r.stderr)
    open(os.path.join(d, "bad.json"), "w").write("{not json")
    r = subprocess.run([sys.executable, TOOL, "--logs", d, "--known", os.path.join(d, "bad.json")], capture_output=True, text=True)
    check("a broken baseline exits 2 with no traceback", r.returncode == 2 and "Traceback" not in r.stderr)

# the committed baseline is well formed
k = json.load(open(os.path.join(HERE, "..", "audit", "integration", "known-red.json")))
check("the committed baseline names a run, a commit, jobs and chunks", isinstance(k.get("run_id"), int) and len(k.get("head_sha", "")) == 40 and k.get("jobs") and k.get("chunks"))
check("each chunk of the baseline has a count at least as large as its named tests", all(c["failed_count"] >= sum(len(v) for v in c["tests"].values()) for c in k["chunks"].values()))

print("%d checks, %d failed" % (total[0], len(fails)))
sys.exit(1 if fails else 0)
