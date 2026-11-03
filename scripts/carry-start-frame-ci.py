#!/usr/bin/env python3
"""Focused hosted-only tests. --self-test runs pure acceptance controls only."""
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import selectors
import time
import signal
import subprocess
import sys

BASE = "d61d6b1863f524a56a633476f982b14b5b8fc467"
INHERITED_SOURCE = "12347b323915754e90a1ec11e3b39969739fd3c6"
INHERITED_PATHS = ["test/KeeperScheduledWorkBinding.t.sol", "test/KeeperScheduledWorkStartFrame.t.sol",
                   "test/helpers/KeeperScheduledWorkExecutionHarness.sol", ".github/workflows/carry-start-frame.yml"]
TERMINAL_SOURCE = "1c30b5a5b0ecdbb6a358da8b97fcf7e0c7c7686f"
TERMINAL_INHERITED_PATHS = ["test/KeeperScheduledWorkBinding.t.sol", "test/KeeperScheduledWorkStartFrame.t.sol",
                            "test/KeeperScheduledWorkFinalizeFrame.t.sol", "test/KeeperScheduledWorkBindingProperties.t.sol",
                            "test/helpers", ".github/workflows/carry-start-frame.yml",
                            ".github/workflows/carry-finalize-frame.yml"]
FOUNDRY = "b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2"
PROTECTED = ["contracts", "specs/lean", "lib", "foundry.toml", "foundry.lock",
             "remappings.txt", ".gitmodules"]
SUITES = {
    "KeeperScheduledWorkBinding": ("KeeperScheduledWorkBindingTest", 18),
    "KeeperScheduledWorkStartFrame": ("KeeperScheduledWorkStartFrameTest", 5),
}
START_NAMES = {
    "testFuzz_StartFrameObservedAndConsumedWithExactSuccessFrame",
    "test_MalformedNativeResponseRestoresCompleteStartFrame",
    "test_BlockedCallbackMutationRestoresNestedStartFrame",
    "test_OuterPostCheckFailureRestoresCompleteStartFrame",
    "test_StartFrameDiagnosticWitnessAtReportedCounterexample",
}
FINALIZE_NAMES = {
    "testFuzz_FinalizeFrameObservedAndConsumedWithExactSettlement",
    "test_BlockedClaimCallbackMutationRestoresNestedFinalizeFrame",
    "test_ZeroTerminalReceiptPreservesExactFinalizeFrame",
    "test_MalformedNativeClaimRestoresCompleteFinalizeFrame",
    "test_OuterFinalizePostCheckFailureRestoresCompleteFinalizeFrame",
}
TERMINAL_NAMES = {
    "test_Order123_FirstObservedViaReconcile", "test_Order123_FirstObservedViaFinalize",
    "test_Order231_FirstObservedViaReconcile", "test_Order231_FirstObservedViaFinalize",
    "test_Order312_FirstObservedViaReconcile", "test_Order312_FirstObservedViaFinalize",
    "test_Order132_FirstObservedViaReconcile", "test_Order132_FirstObservedViaFinalize",
    "test_Order213_FirstObservedViaReconcile", "test_Order213_FirstObservedViaFinalize",
    "test_Order321_FirstObservedViaReconcile", "test_Order321_FirstObservedViaFinalize",
    "testFuzz_QueuedDemandOrderPreservesEveryCommitment",
}


def suite_manifest(include_finalize, terminal_only=False):
    require(not (include_finalize and terminal_only), "mutually exclusive lane modes")
    if terminal_only:
        require(len(TERMINAL_NAMES) == 13, "terminal acceptance names not frozen")
        return {"KeeperScheduledWorkBindingMultiDemand": ("KeeperScheduledWorkBindingMultiDemandTest", 13)}
    manifest = dict(SUITES)
    if include_finalize:
        require(len(FINALIZE_NAMES) == 5, "finalize acceptance names not frozen")
        manifest["KeeperScheduledWorkFinalizeFrame"] = ("KeeperScheduledWorkFinalizeFrameTest", 5)
    return manifest


def lane_arguments(arguments):
    require(arguments in ([], ["--include-finalize"], ["--terminal-only"]), "unsupported or mixed arguments")
    return arguments == ["--include-finalize"], arguments == ["--terminal-only"]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def hosted(env, cwd, system):
    repo = env.get("GITHUB_REPOSITORY", "").split("/")
    require(len(repo) == 2 and all(re.fullmatch(r"[\w.-]+", x) for x in repo), "repository")
    exact = Path("/home/runner/work") / repo[1] / repo[1]
    require(system == "Linux" and env.get("RUNNER_OS") == "Linux"
            and env.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and env.get("GITHUB_ACTIONS") == "true" and env.get("CI") == "true"
            and env.get("GITHUB_EVENT_NAME") == "pull_request"
            and env.get("GITHUB_WORKSPACE") == str(exact)
            and cwd == exact, "requires exact GitHub-hosted Linux PR workspace")


def names(source):
    return set(re.findall(r"function\s+(test\w*)\s*\(", source))


def validated_tests(raw, path, contract, expected):
    suites = json.loads(raw)
    require(isinstance(suites, dict) and set(suites) == {f"{path}:{contract}"}, "suite identity")
    tests = suites[f"{path}:{contract}"]["test_results"]
    require(isinstance(tests, dict) and len(tests) == len(expected) > 0, "nonzero test count")
    actual = {name.split("(", 1)[0] for name in tests}
    require(actual == expected, "named test coverage")
    return tests


def results(raw, path, contract, expected):
    tests = validated_tests(raw, path, contract, expected)
    require(all(test["status"] == "Success" for test in tests.values()), "test failure or skip")
    return sorted(tests)


def collected_results(raw, path, contract, expected, exit_code):
    tests = validated_tests(raw, path, contract, expected)
    statuses = [test["status"] for test in tests.values()]
    require(all(status in ("Success", "Failure") for status in statuses), "failure collection rejects skips")
    failed = "Failure" in statuses
    require(exit_code == (1 if failed else 0), "test result/exit status mismatch")
    return sorted(tests), failed


STREAM_LIMIT = 16 * 1024 * 1024
EVIDENCE_LIMIT = 128 * 1024 * 1024


def bounded_read(path, limit=STREAM_LIMIT):
    with path.open("rb") as handle:
        raw = handle.read(limit + 1)
    require(len(raw) <= limit, "parsed file budget exceeded")
    return raw.decode()


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def budget(root, limit=EVIDENCE_LIMIT, file_limit=STREAM_LIMIT):
    total = 0
    for index, path in enumerate(root.rglob("*")):
        require(index < 30000 and not path.is_symlink(), "tree entry budget/symlink")
        if path.is_file():
            size = path.stat().st_size
            total += size
            require(size <= file_limit and total <= limit, "disk budget exceeded")


def action_tool():
    installation = (Path.home() / ".foundry").resolve()
    tool = (installation / "bin/forge").resolve(strict=True)
    require(tool.is_relative_to(installation) and os.access(tool, os.X_OK), "official installation path")
    with tool.open("rb") as handle:
        header = handle.read(20)
    require(len(header) == 20 and header[:6] == b"\x7fELF\x02\x01"
            and int.from_bytes(header[18:20], "little") == 62, "official x86-64 ELF required")
    return tool


def release_identity(raw):
    lines = raw.strip().splitlines()
    require(lines and lines[0] == "forge Version: 1.5.1-v1.5.1"
            and lines.count("Commit SHA: " + FOUNDRY) == 1
            and lines.count("Build Profile: maxperf") == 1, "exact Foundry identity")


class OwnedChild:
    """Never reap before ownership-checked group cleanup; cancellation is deferred."""
    def __init__(self, registry, args):
        self.proc = self.pid = self.anchor = None
        self.reaped = False
        registry.append(self)  # Before Popen: partial construction is registered.
        self.proc = subprocess.Popen(args, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     start_new_session=True)
        self.pid = self.proc.pid
        self.anchor = self.identity()
        self.owned()

    def identity(self):
        parts = Path(f"/proc/{self.pid}/stat").read_text().rsplit(")", 1)[1].split()
        return int(parts[1]), int(parts[2]), parts[19]

    def owned(self):
        require(not self.reaped and self.proc is not None and self.anchor is not None
                and self.identity() == self.anchor
                and self.anchor[:2] == (os.getpid(), self.pid), "child ownership lost")

    def observed(self):
        self.owned()
        return os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)

    def group_alive(self):
        for path in Path("/proc").glob("[0-9]*/stat"):
            try:
                parts = path.read_text().rsplit(")", 1)[1].split()
                if int(parts[2]) == self.pid and parts[0] != "Z":
                    return True
            except (OSError, ValueError, IndexError):
                continue
        return False

    def close(self):
        if self.proc is None:  # Popen itself failed: no child exists.
            return
        self.owned()
        os.killpg(self.pid, signal.SIGKILL)  # Anchor remains unreaped, including normal exit.
        deadline = time.monotonic() + 5
        while self.observed() is None or self.group_alive():
            require(time.monotonic() < deadline, "bounded group cleanup failed")
            time.sleep(.02)
        self.owned()
        pid, status = os.waitpid(self.pid, os.WNOHANG)
        require(pid == self.pid, "nonblocking reap failed")
        self.reaped = True
        self.proc.returncode = os.waitstatus_to_exitcode(status)
        self.proc.stdout.close()
        self.proc.stderr.close()

    def capture(self, out, label, timeout, checkpoint):
        deadline = time.monotonic() + timeout
        sizes = [0, 0]
        with selectors.DefaultSelector() as selector, \
                (out / (label + ".log")).open("xb") as stdout, \
                (out / (label + ".stderr.log")).open("xb") as stderr:
            for index, pipe in enumerate((self.proc.stdout, self.proc.stderr)):
                os.set_blocking(pipe.fileno(), False)
                selector.register(pipe, selectors.EVENT_READ, (index, (stdout, stderr)[index]))
            while True:
                checkpoint()
                require(time.monotonic() < deadline, "command timeout")
                state = self.observed()
                for key, _ in selector.select(.05):
                    block = os.read(key.fileobj.fileno(), 65536)
                    if not block:
                        selector.unregister(key.fileobj)
                        continue
                    index, handle = key.data
                    sizes[index] += len(block)
                    require(sizes[index] <= STREAM_LIMIT, "output stream budget exceeded")
                    handle.write(block)
                    handle.flush()
                budget(out)
                for directory in (Path("out"), Path("cache")):
                    budget(directory, 2 * 1024**3, 256 * 1024**2)
                if state is not None and not selector.get_map():
                    require(state.si_code == os.CLD_EXITED, "command killed")
                    return state.si_status


def main(include_finalize=False, terminal_only=False):
    root = Path.cwd().resolve()
    hosted(os.environ, root, platform.system())  # Before any subprocess or output creation.
    require(all(re.fullmatch(r"[0-9]+", os.environ.get(key, ""))
                for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")), "run identity")
    manifest = suite_manifest(include_finalize, terminal_only)
    lane = "carry-finalize-frame" if include_finalize else "carry-start-frame"
    if terminal_only:
        lane = "carry-terminal-frame"
    out = root / (lane + "-evidence-" + os.environ["GITHUB_RUN_ID"]
                  + "-" + os.environ["GITHUB_RUN_ATTEMPT"])
    out.mkdir(exist_ok=False)  # Never claim/upload a pre-existing directory.
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write("owned=true\n")
    records = []
    registry = []
    cancelled = []
    finalizing = False
    verdict = {"status": "FAIL", "native_tests": "NOT RUN"}

    def save(name, value):
        raw = json.dumps(value, indent=2, sort_keys=True) + "\n"
        require(len(raw.encode()) <= STREAM_LIMIT, "metadata budget exceeded")
        temporary = out / (name + ".tmp")
        temporary.write_text(raw)
        temporary.replace(out / name)
        budget(out)

    def cancellation(signum, frame):
        if not cancelled:
            cancelled.append(signum)  # No exception/mask across Popen or registration.
        if finalizing:
            verdict.update(status="FAIL", error=f"cancelled during finalization: {signum}")
            raise RuntimeError(verdict["error"])

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, cancellation)

    def checkpoint():
        require(not cancelled, f"cancelled: {cancelled}")

    def stop():
        for child in registry:
            if not child.reaped:
                child.close()

    def run(label, args, timeout=60, accepted_exit_codes=(0,)):
        record = {"command": args, "label": label, "timeout_seconds": timeout}
        records.append(record)
        save("commands.json", records)
        try:
            checkpoint()
            child = OwnedChild(registry, args)
            checkpoint()
            record["exit_code"] = child.capture(out, label, timeout, checkpoint)
            require(record["exit_code"] in accepted_exit_codes, f"{label} failed")
            return bounded_read(out / (label + ".log"))
        except BaseException as error:
            record["error"] = f"{type(error).__name__}: {error}"
            raise
        finally:
            try:
                stop()
            finally:
                save("commands.json", records)

    def snapshot(label):
        command = ["git", "ls-files", "--recurse-submodules",
                    "--", *PROTECTED, "test", "scripts/carry-start-frame-ci.py",
                    "scripts/test_carry_start_frame_ci.py",
                    ".github/workflows/carry-start-frame.yml"]
        if include_finalize or terminal_only:
            command.append(".github/workflows/carry-finalize-frame.yml")
        if terminal_only:
            command.append(".github/workflows/carry-terminal-frame.yml")
        paths = run(label + "-inventory", command).splitlines()
        require(paths and len(paths) <= 30000 and len(paths) == len(set(paths)), "source inventory")
        hashes = {p: digest(root / p) for p in paths}
        save(label + "-hashes.json", hashes)
        return hashes

    before = None
    try:
        save("context.json", {k: os.environ.get(k) for k in (
            "GITHUB_SHA", "GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT",
            "PR_HEAD_SHA", "PR_BASE_SHA", "RUNNER_OS", "RUNNER_ENVIRONMENT",
            "FOUNDRY_PROFILE")})
        if include_finalize:
            save("lane.json", {"lane": lane, "inherited_source": INHERITED_SOURCE,
                               "inherited_paths": INHERITED_PATHS, "suites": manifest})
        if terminal_only:
            save("lane.json", {"lane": lane, "inherited_source": TERMINAL_SOURCE,
                               "inherited_paths": TERMINAL_INHERITED_PATHS, "suites": manifest})
        head = run("head", ["git", "rev-parse", "HEAD"]).strip()
        require(head == os.environ["GITHUB_SHA"], "tested merge SHA")
        parents = run("parents", ["git", "show", "-s", "--format=%P", "HEAD"]).split()
        require(parents == [os.environ["PR_BASE_SHA"], os.environ["PR_HEAD_SHA"]], "PR merge parents")
        run("protected-baseline", ["git", "diff", "--exit-code", BASE, "HEAD", "--", *PROTECTED])
        if include_finalize:
            run("inherited-source", ["git", "diff", "--exit-code", INHERITED_SOURCE, "HEAD", "--", *INHERITED_PATHS])
        if terminal_only:
            run("terminal-inherited-source", ["git", "diff", "--exit-code", TERMINAL_SOURCE, "HEAD", "--", *TERMINAL_INHERITED_PATHS])
        require(not run("clean-source", ["git", "status", "--porcelain", "--untracked-files=no"]).strip(), "dirty source")
        run("dependencies", ["git", "submodule", "status", "--recursive"])
        dependency_lines = bounded_read(out / "dependencies.log").splitlines()
        require(dependency_lines and all(line.startswith(" ") for line in dependency_lines), "dependency pins")
        before = snapshot("before")
        forge = action_tool()
        tool_hash = digest(forge)
        save("tool.json", {"path": str(forge), "sha256": tool_hash})
        version = run("forge-version", [str(forge), "--version"])
        release_identity(version)
        config = json.loads(run("forge-config", [str(forge), "config", "--json"]))
        require(os.environ.get("FOUNDRY_PROFILE") == "default"
                and config.get("solc") == "0.8.28" and config.get("optimizer") is True
                and config.get("optimizer_runs") == 200 and config.get("via_ir") is True,
                "normal compiler profile")
        suite_failures = []
        for stem, (contract, minimum) in manifest.items():
            path = f"test/{stem}.t.sol"
            expected = names(bounded_read(root / path))
            require(len(expected) >= minimum, "source test inventory")
            if stem.endswith("StartFrame"):
                require(expected == START_NAMES, "start-frame acceptance names")
            if stem.endswith("FinalizeFrame"):
                require(expected == FINALIZE_NAMES, "finalize-frame acceptance names")
            if terminal_only:
                require(expected == TERMINAL_NAMES, "terminal-frame acceptance names")
            save(stem + "-expected.json", sorted(expected))
            verdict["native_tests"] = "INCOMPLETE"
            command = [str(forge), "test", "--match-path", path, "--json"]
            if stem.endswith("StartFrame") or stem.endswith("FinalizeFrame") or terminal_only:
                command.append("-vvv")
            raw = run(stem, command, 850, (0, 1) if include_finalize else (0,))
            if include_finalize:
                named, failed = collected_results(raw, path, contract, expected, records[-1]["exit_code"])
                if failed:
                    suite_failures.append(stem)
                save(stem + "-results.json", {"tests": named, "status": "FAIL" if failed else "PASS"})
                require(action_tool() == forge and digest(forge) == tool_hash, "tool changed between suites")
                require(snapshot(stem + "-source") == before, "source changed between suites")
            else:
                save(stem + "-results.json", results(raw, path, contract, expected))
        if include_finalize:
            verdict.update(native_tests="FAIL" if suite_failures else "PASS", suite_failures=suite_failures)
        else:
            verdict.update(native_tests="PASS")
        require(action_tool() == forge and digest(forge) == tool_hash, "tool changed")
        require(not suite_failures, "complete ordinary test failures collected")
    except BaseException as error:
        verdict.update(status="FAIL", error=f"{type(error).__name__}: {error}")
        raise
    finally:
        try:
            stop()
            if before is not None:
                require(snapshot("after") == before, "source changed during execution")
            # All children are closed. From here signals fail immediately,
            # including during/after verdict publication; no native work follows.
            finalizing = True
            checkpoint()
            if verdict["native_tests"] == "PASS" and "error" not in verdict:
                verdict["status"] = "PASS"
        except BaseException as error:
            verdict.update(status="FAIL", integrity_error=str(error))
            raise
        finally:
            try:
                save("verdict.json", verdict)
            except BaseException as error:
                # An interrupted buffered writer has fully unwound before FAIL
                # reuses the temporary path. Signal handlers never perform I/O.
                verdict.update(status="FAIL", publication_error=str(error))
                save("verdict.json", verdict)
                raise




if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        import runpy
        runpy.run_path(str(Path(__file__).with_name("test_carry_start_frame_ci.py")), run_name="__main__")
    else:
        include_finalize, terminal_only = lane_arguments(sys.argv[1:])
        main(include_finalize=include_finalize, terminal_only=terminal_only)
