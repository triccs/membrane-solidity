#!/usr/bin/env python3
"""Pure controls only: no subprocess, compiler, EVM or network execution."""
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location("carry_start_frame_ci", Path(__file__).with_name("carry-start-frame-ci.py"))
runner = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = runner
spec.loader.exec_module(runner)
from carry_start_frame_ci import *

def self_test():
    """No subprocesses, compiler, networking or hosted-environment spoofing."""
    import unittest
    from unittest.mock import Mock, patch
    from tempfile import TemporaryDirectory
    from types import SimpleNamespace

    class Controls(unittest.TestCase):
        def test_real_main_cancellation_during_final_hash_and_publication(self):
            for phase in ("hash", "publication", "buffered-write", "post-publication"):
                with TemporaryDirectory() as temporary, self.subTest(phase=phase):
                    root = Path(temporary).resolve()
                    (root / "input.txt").write_text("unchanged")
                    (root / "forge").write_text("never executed")
                    (root / "output").touch()
                    (root / "test").mkdir()
                    expected = {"test_Binding" + str(i) for i in range(18)}
                    for stem in SUITES:
                        inventory = START_NAMES if stem.endswith("StartFrame") else expected
                        (root / f"test/{stem}.t.sol").write_text("\n".join(
                            f"function {name}() public {{}}" for name in inventory))
                    handlers, labels, commands = {}, [], []
                    original_digest, original_replace = runner.digest, Path.replace
                    original_write = Path.write_text
                    fired = []

                    class PureChild:
                        def __init__(self, registry, args):
                            self.reaped = False
                            registry.append(self)
                            commands.append(args)

                        def capture(self, out, label, timeout, checkpoint):
                            labels.append(label)
                            raw = {"head": "merge", "parents": "base head",
                                   "dependencies": " abc lib/dependency\n",
                                   "before-inventory": "input.txt", "after-inventory": "input.txt",
                                   "forge-version": f"forge Version: 1.5.1-v1.5.1\nCommit SHA: {FOUNDRY}\nBuild Profile: maxperf",
                                   "forge-config": json.dumps(dict(solc="0.8.28", optimizer=True,
                                                                  optimizer_runs=200, via_ir=True))}.get(label, "")
                            if label in SUITES:
                                contract = SUITES[label][0]
                                inventory = START_NAMES if label.endswith("StartFrame") else expected
                                raw = json.dumps({f"test/{label}.t.sol:{contract}": {
                                    "test_results": {name + "()": {"status": "Success"} for name in inventory}}})
                            (out / (label + ".log")).write_text(raw)
                            return 0

                        def close(self):
                            self.reaped = True

                    def hashing(path):
                        if phase == "hash" and labels[-1:] == ["after-inventory"] and not fired:
                            fired.append(True)
                            handlers[signal.SIGTERM](signal.SIGTERM, None)
                        return original_digest(path)

                    def publication(path, target):
                        is_pass = path.name == "verdict.json.tmp" and json.loads(path.read_text())["status"] == "PASS"
                        if phase in ("publication", "post-publication") and is_pass and not fired:
                            if phase == "post-publication":
                                original_replace(path, target)
                            fired.append(True)
                            handlers[signal.SIGTERM](signal.SIGTERM, None)
                        return original_replace(path, target)

                    def buffered_write(path, text, *args, **kwargs):
                        if phase == "buffered-write" and path.name == "verdict.json.tmp" \
                                and json.loads(text)["status"] == "PASS" and not fired:
                            with path.open("w") as handle:
                                handle.write(text)
                                fired.append(True)
                                handlers[signal.SIGTERM](signal.SIGTERM, None)
                        return original_write(path, text, *args, **kwargs)

                    env = dict(GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", GITHUB_OUTPUT=str(root / "output"),
                               GITHUB_SHA="merge", PR_BASE_SHA="base", PR_HEAD_SHA="head", FOUNDRY_PROFILE="default")
                    with patch.object(Path, "cwd", return_value=root), patch.object(runner, "hosted"), \
                            patch.dict(os.environ, env), patch.object(runner, "OwnedChild", PureChild), \
                            patch.object(runner, "action_tool", return_value=root / "forge"), \
                            patch.object(signal, "signal", side_effect=lambda key, handler: handlers.update({key: handler})), \
                            patch.object(runner, "digest", side_effect=hashing), \
                            patch.object(Path, "write_text", buffered_write), \
                            patch.object(Path, "replace", publication), self.assertRaises(RuntimeError):
                        runner.main()
                    self.assertEqual(fired, [True])
                    self.assertEqual(labels[-1], "after-inventory")
                    self.assertIn([str(root / "forge"), "test", "--match-path",
                                   "test/KeeperScheduledWorkBinding.t.sol", "--json"], commands)
                    self.assertIn([str(root / "forge"), "test", "--match-path",
                                   "test/KeeperScheduledWorkStartFrame.t.sol", "--json", "-vvv"], commands)
                    verdict = json.loads((root / "carry-start-frame-evidence-1-1/verdict.json").read_text())
                    self.assertEqual(verdict["status"], "FAIL")

        def test_diagnostic_requires_all_original_tests(self):
            original = {"testFuzz_StartFrameObservedAndConsumedWithExactSuccessFrame",
                        "test_MalformedNativeResponseRestoresCompleteStartFrame",
                        "test_BlockedCallbackMutationRestoresNestedStartFrame",
                        "test_OuterPostCheckFailureRestoresCompleteStartFrame"}
            diagnostic = {"test_StartFrameDiagnosticWitnessAtReportedCounterexample"}
            self.assertEqual(START_NAMES, original | diagnostic)
            self.assertEqual(SUITES["KeeperScheduledWorkStartFrame"][1], 5)
            for inventory in (original, diagnostic):
                payload = {"p:C": {"test_results": {name + "()": {"status": "Success"}
                                                    for name in inventory}}}
                with self.subTest(inventory=inventory), self.assertRaises(RuntimeError):
                    results(json.dumps(payload), "p", "C", START_NAMES)

        def child(self):
            child = object.__new__(OwnedChild)
            child.proc = Mock()
            child.pid, child.reaped = 424242, False
            child.anchor = (os.getpid(), child.pid, "123")
            child.identity = Mock(return_value=child.anchor)
            return child

        def test_cleanup_signals_while_anchored_before_reap(self):
            child = self.child()
            events = []
            child.observed = Mock(return_value=object())
            child.group_alive = Mock(return_value=False)
            with patch.object(os, "killpg", side_effect=lambda *x: events.append("signal")), \
                    patch.object(os, "waitpid", side_effect=lambda *x: (events.append("reap") or (child.pid, 0))):
                child.close()
                self.assertEqual(events, ["signal", "reap"])
                self.assertTrue(child.reaped)
                with self.assertRaises(RuntimeError):
                    child.close()
                self.assertEqual(events, ["signal", "reap"])

        def test_ownership_loss_never_signals(self):
            child = self.child()
            child.identity.return_value = (1, child.pid, "changed")
            with patch.object(os, "killpg") as send, self.assertRaises(RuntimeError):
                child.close()
            send.assert_not_called()

        def test_cleanup_deadline_never_reaps_live_leader(self):
            child = self.child()
            child.observed = Mock(return_value=None)
            with patch.object(os, "killpg"), patch.object(time, "monotonic", side_effect=[0, 6]), \
                    patch.object(os, "waitpid") as reap, self.assertRaises(RuntimeError):
                child.close()
            reap.assert_not_called()

        def test_observe_is_nonreaping(self):
            child = self.child()
            with patch.object(os, "waitid", return_value=None) as observe:
                self.assertIsNone(child.observed())
            self.assertTrue(observe.call_args.args[2] & os.WNOWAIT)

        def test_registration_precedes_spawn_and_cancellation(self):
            registry, cancellation = [], []
            proc = Mock(pid=424242)

            def spawn(*args, **kwargs):
                self.assertEqual(len(registry), 1)
                self.assertIsNone(registry[0].proc)
                self.assertNotIn("preexec_fn", kwargs)
                cancellation.append(signal.SIGTERM)  # Deferred handler cannot interrupt construction.
                return proc

            with patch.object(subprocess, "Popen", side_effect=spawn), \
                    patch.object(OwnedChild, "identity", return_value=(os.getpid(), proc.pid, "123")):
                child = OwnedChild(registry, ["not-executed"])
            self.assertIs(registry[0], child)
            self.assertIs(child.proc, proc)
            self.assertEqual(cancellation, [signal.SIGTERM])

        def test_spawn_failure_remains_registered_without_signal(self):
            registry = []
            with patch.object(subprocess, "Popen", side_effect=OSError("controlled")), self.assertRaises(OSError):
                OwnedChild(registry, ["not-executed"])
            with patch.object(os, "killpg") as send:
                registry[0].close()
            send.assert_not_called()

        def test_capture_timeout_cancellation_and_stream_overflow(self):
            for mode in ("timeout", "cancel", "overflow", "success"):
                child = self.child()
                state = SimpleNamespace(si_code=os.CLD_EXITED, si_status=0)
                child.observed = Mock(return_value=state)
                selector = Mock()
                selector.__enter__ = Mock(return_value=selector)
                selector.__exit__ = Mock(return_value=False)
                selector.get_map.return_value = {}
                selector.select.return_value = []
                if mode == "overflow":
                    key = SimpleNamespace(fileobj=child.proc.stdout, data=(0, Mock()))
                    selector.select.return_value = [(key, None)]
                clock = [0, 2] if mode == "timeout" else [0, 0]
                checkpoint = Mock(side_effect=RuntimeError("cancelled")) if mode == "cancel" else Mock()
                with TemporaryDirectory() as temporary, \
                        patch.object(selectors, "DefaultSelector", return_value=selector), \
                        patch.object(os, "set_blocking"), patch.object(time, "monotonic", side_effect=clock), \
                        patch.object(os, "read", return_value=b"12345"), \
                        patch.object(runner, "STREAM_LIMIT", 4), self.subTest(mode=mode):
                    if mode == "success":
                        self.assertEqual(child.capture(Path(temporary), "control", 1, checkpoint), 0)
                    else:
                        with self.assertRaises(RuntimeError):
                            child.capture(Path(temporary), "control", 1, checkpoint)

        def test_file_tree_and_parse_budgets(self):
            with TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "a").write_bytes(b"12345")
                with self.assertRaises(RuntimeError):
                    bounded_read(root / "a", 4)
                with self.assertRaises(RuntimeError):
                    budget(root, 4)
                with self.assertRaises(RuntimeError):
                    budget(root, 100, 4)
                budget(root, 5, 5)
                (root / "link").symlink_to(root / "a")
                with self.assertRaises(RuntimeError):
                    budget(root)

        def test_exact_release_identity(self):
            good = f"forge Version: 1.5.1-v1.5.1\nCommit SHA: {FOUNDRY}\nBuild Profile: maxperf\n"
            release_identity(good)
            for bad in (good.replace("v1.5.1", "stable"), good.replace(FOUNDRY, "0" * 40),
                        good.replace("maxperf", "release"), "prefix" + good,
                        good + "Build Profile: maxperf\n"):
                with self.subTest(bad=bad), self.assertRaises(RuntimeError):
                    release_identity(bad)

        def test_official_tool_path_and_elf(self):
            with TemporaryDirectory() as temporary:
                home = Path(temporary)
                tool = home / ".foundry/bin/forge"
                tool.parent.mkdir(parents=True)
                header = b"\x7fELF\x02\x01" + bytes(12) + bytes([62, 0])
                tool.write_bytes(header)
                tool.chmod(0o700)
                with patch.object(Path, "home", return_value=home):
                    self.assertEqual(action_tool(), tool.resolve())
                    tool.write_bytes(b"script")
                    with self.assertRaises(RuntimeError):
                        action_tool()
                    tool.unlink()
                    outside = home / "foreign"
                    outside.write_bytes(header)
                    outside.chmod(0o700)
                    tool.symlink_to(outside)
                    with self.assertRaises(RuntimeError):
                        action_tool()

        def test_local_rejected(self):
            with self.assertRaises(RuntimeError):
                hosted({}, Path.cwd(), platform.system())

        def test_host_guards(self):
            env = dict(GITHUB_REPOSITORY="owner/repo", RUNNER_OS="Linux",
                       RUNNER_ENVIRONMENT="github-hosted", GITHUB_ACTIONS="true", CI="true",
                       GITHUB_EVENT_NAME="pull_request", GITHUB_WORKSPACE="/home/runner/work/repo/repo")
            cwd = Path(env["GITHUB_WORKSPACE"])
            for key in env:
                bad = dict(env, **{key: "incorrect"})
                with self.subTest(key=key), self.assertRaises(RuntimeError):
                    hosted(bad, cwd, "Linux")
            with self.assertRaises(RuntimeError):
                hosted(env, Path("/tmp/repo"), "Linux")
            with self.assertRaises(RuntimeError):
                hosted(env, cwd, "Darwin")

        def test_named_success(self):
            self.assertEqual(results('{"p:C":{"test_results":{"test_A()":{"status":"Success"}}}}',
                                     "p", "C", {"test_A"}), ["test_A()"])

        def test_empty_failure_skip_missing_extra_and_wrong_suite(self):
            invalid = [{}, {"p:C": {"test_results": {}}}]
            for status in ("Failure", "Skipped"):
                invalid.append({"p:C": {"test_results": {"test_A()": {"status": status}}}})
            invalid += [{"p:C": {"test_results": {"test_B()": {"status": "Success"}}}},
                        {"wrong:C": {"test_results": {"test_A()": {"status": "Success"}}}}]
            for payload in invalid:
                with self.subTest(payload=payload), self.assertRaises(RuntimeError):
                    results(json.dumps(payload), "p", "C", {"test_A"})

    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
    require(unittest.TextTestRunner().run(suite).wasSuccessful(), "pure controls failed")


if __name__ == "__main__":
    self_test()
