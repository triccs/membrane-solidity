#!/usr/bin/env python3
"""Integration gate, part 1: is a CI run no worse than the integration baseline?

The integration branch starts red (audit/integration/known-red.json). A change may
merge only if its CI run adds no red: no new failing test, no chunk with more
failures than the baseline, and no job that is green on the baseline and red now.

  check-known-red.py --run <run id>     read the job logs of a GitHub Actions run (needs gh)
  check-known-red.py --logs <dir>       read job logs already on disk (one file for each job, name.log)
  check-known-red.py --write --run <id> rewrite the baseline from a run (a checkpoint only, see docs/INTEGRATION-BRANCH.md)

Exit 0: no worse. Exit 1: worse, the new red is listed. Exit 2: the input could not be read.
Stdlib only. No Foundry.
"""
import argparse, json, os, re, subprocess, sys

REPO = "triccs/membrane-solidity"
HERE = os.path.dirname(os.path.abspath(__file__))
KNOWN = os.path.join(HERE, "..", "audit", "integration", "known-red.json")
FAIL_RE = re.compile(r"\[FAIL[:\]]\s*(.*)\]\s+((?:test|invariant|statefulFuzz|setUp)\w*)\(")
CHUNK_RE = re.compile(r"\.chunk-logs/chunk-(\S+)\.log")
VERDICT_RE = re.compile(r"FINAL VERDICT: FAIL -- (\d+) failing test\(s\) in \d+ chunk\(s\): (.+)$")
PAIR_RE = re.compile(r"(\d+):([\w.-]+)\((\d+) failed\)")


def die(msg):
    print("check-known-red: " + msg, file=sys.stderr)
    sys.exit(2)


def clean(line):
    line = re.sub(r"^\S+Z ", "", line.rstrip("\n"))
    return re.sub(r"\x1b\[[0-9;]*m", "", line)


def parse_log(text):
    """One job log -> {chunk: {"failed_count": n, "tests": {name: [messages]}}}."""
    out = {}
    chunk = None
    for raw in text.splitlines():
        line = clean(raw)
        m = CHUNK_RE.search(line)
        if m:
            chunk = m.group(1)
        m = FAIL_RE.search(line)
        if m:
            c = out.setdefault(chunk or "?", {"failed_count": 0, "tests": {}})
            msg = re.sub(r"counterexample:.*", "counterexample", m.group(1))[:110]
            c["tests"].setdefault(m.group(2), []).append(msg)
        m = VERDICT_RE.search(line)
        if m:
            for num, name, cnt in PAIR_RE.findall(m.group(2)):
                c = out.setdefault(num + "-" + name, {"failed_count": 0, "tests": {}})
                c["failed_count"] = int(cnt)
    for c in out.values():
        seen = sum(len(v) for v in c["tests"].values())
        if c["failed_count"] < seen:
            c["failed_count"] = seen
    return out


def gh(path, raw=False):
    try:
        r = subprocess.run(["gh", "api", path], capture_output=True, text=True, errors="replace")
    except FileNotFoundError:
        die("gh is not installed. Use --logs <dir> with logs you already have.")
    if r.returncode != 0:
        die("gh api %s failed: %s" % (path, (r.stderr or r.stdout).strip()[:200]))
    return r.stdout if raw else json.loads(r.stdout)


def unfinished(joblist):
    """Names of test chunks with no conclusion yet. A run read too early looks better than it is."""
    chunks = [j for j in joblist if re.search(r"test chunk \d+", j.get("name", ""))]
    if not chunks:  # the matrix is created after the plan job. No chunk job yet means no result yet.
        return ["no test chunk has started"]
    return sorted(j.get("name", "?") for j in chunks if not j.get("conclusion"))


def from_run(run_id):
    if not re.fullmatch(r"\d+", run_id or ""):
        die("the run id must be a number, got %r" % run_id)
    data = gh("repos/%s/actions/runs/%s/jobs?per_page=100" % (REPO, run_id))
    jobs, chunks = {}, {}
    late = unfinished(data.get("jobs", []))
    if late:
        die("run %s is not finished: %s. Wait for the test chunks, then run again." % (run_id, ", ".join(late)))
    for j in data.get("jobs", []):
        jobs[j["name"]] = j.get("conclusion") or j.get("status") or "unknown"
        if re.search(r"test chunk \d+", j["name"]) and j.get("conclusion") == "failure":
            for k, v in parse_log(gh("repos/%s/actions/jobs/%s/logs" % (REPO, j["id"]), raw=True)).items():
                chunks[k] = v
    if not jobs:
        die("run %s has no jobs" % run_id)
    return jobs, chunks, data


def from_dir(d):
    if not os.path.isdir(d):
        die("no such directory: %s" % d)
    names = sorted(n for n in os.listdir(d) if n.endswith(".log"))
    if not names:
        die("no .log file in %s" % d)
    chunks = {}
    for n in names:
        with open(os.path.join(d, n), errors="replace") as fh:
            for k, v in parse_log(fh.read()).items():
                chunks[k] = v
    return {}, chunks, None


def compare(known, jobs, chunks):
    """Returns (worse, fixed): lists of lines."""
    worse, fixed = [], []
    for name, now in sorted(jobs.items()):
        base = known.get("jobs", {}).get(name)
        if now == "failure" and base == "success":
            worse.append("job '%s' is green on the baseline and red now" % name)
        if now == "failure" and base is None and not re.search(r"\(aggregate\)", name):
            worse.append("job '%s' is red and is not in the baseline" % name)
        if now == "success" and base == "failure":
            fixed.append("job '%s' is now green" % name)
    kc = known.get("chunks", {})
    for chunk, c in sorted(chunks.items()):
        base = kc.get(chunk, {"failed_count": 0, "tests": {}})
        # A fuzz test that failed on the base commit when its counterexample was replayed there.
        # It is red only when the fuzzer finds the case, so it is known but not counted.
        ff = [t for t in known.get("fuzz_found", {}).get(chunk, {}) if t in c["tests"] and t not in base["tests"]]
        base = {"failed_count": base["failed_count"] + len(ff), "tests": dict(base["tests"], **{t: c["tests"][t][:1] for t in ff})}
        for t in sorted(c["tests"]):
            if t not in base["tests"]:
                worse.append("chunk %s: new failing test %s  [%s]" % (chunk, t, c["tests"][t][0]))
            elif len(c["tests"][t]) > len(base["tests"][t]):
                worse.append("chunk %s: %s fails in more suites than on the baseline (%d > %d)" % (chunk, t, len(c["tests"][t]), len(base["tests"][t])))
        if c["failed_count"] > base["failed_count"]:
            worse.append("chunk %s: %d failing tests, the baseline has %d" % (chunk, c["failed_count"], base["failed_count"]))
        for t in sorted(base["tests"]):
            if t not in c["tests"] and c["failed_count"] < base["failed_count"]:
                fixed.append("chunk %s: %s no longer fails" % (chunk, t))
    return worse, fixed


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--run")
    ap.add_argument("--logs")
    ap.add_argument("--known", default=KNOWN)
    ap.add_argument("--write", action="store_true")
    try:
        a = ap.parse_args(argv)
    except SystemExit:
        sys.exit(2)
    if bool(a.run) == bool(a.logs):
        die("give exactly one of --run <id> or --logs <dir>")
    jobs, chunks, data = from_run(a.run) if a.run else from_dir(a.logs)
    if a.write:
        if not a.run:
            die("--write needs --run")
        sha = (data.get("jobs") or [{}])[0].get("head_sha", "")
        out = {"repo": REPO, "run_id": int(a.run), "head_sha": sha, "jobs": jobs, "chunks": chunks}
        try:  # the fuzz register is written by hand and is kept
            with open(a.known) as fh:
                out["fuzz_found"] = json.load(fh).get("fuzz_found", {})
        except (OSError, ValueError):
            out["fuzz_found"] = {}
        with open(a.known, "w") as fh:
            json.dump(out, fh, indent=1, sort_keys=True, ensure_ascii=False)
            fh.write("\n")
        print("wrote %s: %d red tests in %d chunks" % (a.known, sum(c["failed_count"] for c in chunks.values()), len(chunks)))
        return 0
    try:
        with open(a.known) as fh:
            known = json.load(fh)
    except (OSError, ValueError) as e:
        die("cannot read the baseline %s: %s" % (a.known, e))
    worse, fixed = compare(known, jobs, chunks)
    try:
        for line in fixed:
            print("FIXED  " + line)
        for line in worse:
            print("WORSE  " + line)
        n = sum(c["failed_count"] for c in chunks.values())
        print("%s: %d red tests in this run, %d on the baseline (run %s)" % ("WORSE" if worse else "NO WORSE", n, sum(c["failed_count"] for c in known.get("chunks", {}).values()), known.get("run_id")))
    except BrokenPipeError:
        pass
    return 1 if worse else 0


if __name__ == "__main__":
    sys.exit(main())
