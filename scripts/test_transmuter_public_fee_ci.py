#!/usr/bin/env python3
"""Pure controls: instrument checks, never native protocol acceptance."""
import ast
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import time
import unittest
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("transmuter_public_fee_ci", Path(__file__).with_name("transmuter-public-fee-ci.py"))
runner = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = runner
spec.loader.exec_module(runner)
from transmuter_public_fee_ci import *

CONTROL_PROVENANCE = {'commit': '16b8c6a730182e7c34dc9d61eaf4d037492135fb', 'path': 'scripts/test_carry_start_frame_ci.py', 'file_sha256': '22a66df789f44b8674847b317772764364a0926b172b3b722fa4e364ee2cf2e1', 'method_ast_sha256': {'child': '43a065d6e3f458abad3288332a528ee0432132f083b9a0befc6e7e378adcacb8', 'test_cleanup_signals_while_anchored_before_reap': 'c35ca234affde4713d24de1e59bbb4fcf861a46d1dce830be6f157940bed550d', 'test_ownership_loss_never_signals': 'ce5d1c962f893438deaf40f48c6419394c979316b8990f8c4fae60d1776104b3', 'test_cleanup_deadline_never_reaps_live_leader': '21a4f2d1b8c52d7a4fce8220176e1dc41e217b90ca871534dc316fd08a0b1707', 'test_observe_is_nonreaping': 'a564cacd83916c3829a942372053495918a902d82b28e9dc2b124428ac37ac42', 'test_registration_precedes_spawn_and_cancellation': 'f76db691b632632f5c8f540d1f41f99d180ce4dda8d93a7a3d04936b315705eb', 'test_spawn_failure_remains_registered_without_signal': 'abe65b015f2dffadae38ce179870fc73a5e2100ef4e0e71746ae5bf2ce1d48b8', 'test_capture_timeout_cancellation_and_stream_overflow': 'be3eda2950a338f7195fe14104f52a434c6f4f7ee0c8085e18ccd958c36dbd03', 'test_file_tree_and_parse_budgets': 'e2278971eba5b035c5cd0efbfc342e4afd845d95df35f4b79ee6983ef72f6edd', 'test_exact_release_identity': 'b5570219f55f42bbea1c0399523c9624bcda617ea5fa687fda63c3d1893834cf', 'test_official_tool_path_and_elf': '7d6696b109a70c38066ba9e0b898c233327bf50ddbf1f8d7ab68a9d71554c8df', 'test_local_rejected': 'dce25e609bc3e1e76f3ae2737bf88ae07aefa5c9d8ac83ef099c2a01696f0688', 'test_host_guards': '0b80bb9a1355d166c33889b76ba6ca6ebaed9eb17a5256d091976d8d8f619941', 'test_named_success': 'd7bad16853431842425e09e103c03bc025ba6e6b937acbaf0b55ed819c5ea827', 'test_empty_failure_skip_missing_extra_and_wrong_suite': 'af71f02a52e73bd0e40c2364072b19e3dc00356bb3e1e323acab05969040688c'}}


class Controls(unittest.TestCase):
    def exercise(self, case="success", failure_indices=(), target=3):
        """Real main; all Git/Forge child execution is replaced by fixed data."""
        with TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            (root / "input.txt").write_text("source snapshot")
            (root / "forge").write_text("never executed")
            (root / "output").touch()
            fixtures = {}
            for path in {**TEST_SOURCE_HASHES, **PRODUCTION_SOURCE_HASHES}:
                item = root / path
                item.parent.mkdir(parents=True, exist_ok=True)
                item.write_text("frozen input " + path)
                fixtures[path] = runner.digest(item)
            if case == "frozen-input":
                (root / next(iter(TEST_SOURCE_HASHES))).write_text("unapproved")
            evidence = root / "carry-fee-preview-integration-evidence-1-1"
            if case == "collision":
                evidence.mkdir()
                (evidence / "sentinel").write_text("do not touch")
            commands, labels, children, handlers, fired = [], [], [], {}, []
            original_digest, original_replace, original_write = runner.digest, Path.replace, Path.write_text
            fixture_diff = "approved fixture production patch\n"
            paths = list(MANIFEST)

            class PureChild:
                def __init__(self, registry, args):
                    registry.append(self)
                    children.append(self)
                    commands.append(args)
                    self.reaped = False
                    self.closes = 0

                def capture(self, out, label, timeout, checkpoint):
                    labels.append(label)
                    raw, code = "", 0
                    if label == "head": raw = "other" if case == "head" else "merge"
                    elif label == "parents": raw = "wrong head" if case == "parents" else "base head"
                    elif label == "clean-source": raw = " M dirty" if case == "dirty" else ""
                    elif label == "protected-baseline" and case == "protected": code = 1
                    elif label == "production-paths":
                        raw = "\n".join(PRODUCTION_PATHS + (["contracts/Unapproved.sol"] if case == "paths" else []))
                    elif label == "production-diff": raw = "unapproved" if case == "diff" else fixture_diff
                    elif label == "dependencies": raw = "+changed dependency" if case == "dependencies" else " abc lib/dependency\n"
                    elif label.endswith("-inventory"): raw = "input.txt"
                    elif label == "forge-version":
                        raw = f"forge Version: 1.5.1-v1.5.1\nCommit SHA: {FOUNDRY}\nBuild Profile: maxperf"
                    elif label == "forge-config":
                        raw = json.dumps(dict(solc="0.8.28", optimizer=case != "config", optimizer_runs=200,
                                              via_ir=True, dynamic_test_linking=True))
                    elif re.fullmatch(r"suite-[1-9]", label):
                        index = int(label.split("-")[1])
                        path = paths[index - 1]
                        payload = {f"{path}:{contract}": {"test_results": {
                            name + "()": {"status": "Success"} for name in expected}}
                            for contract, expected in MANIFEST[path].items()}
                        first = next(iter(payload.values()))["test_results"]
                        if index in failure_indices:
                            first[next(iter(first))]["status"] = "Failure"
                            code = 1
                        if index == target:
                            if case == "failure-zero": first[next(iter(first))]["status"] = "Failure"
                            elif case == "skip": first[next(iter(first))]["status"] = "Skipped"
                            elif case == "empty": first.clear()
                            elif case == "missing": first.pop(next(iter(first)))
                            elif case == "extra": first["test_Unexpected()"] = {"status": "Success"}
                            elif case == "contract-missing": payload.pop(next(iter(payload)))
                            elif case == "contract-extra": payload["wrong:Contract"] = {"test_results": first}
                            elif case == "exit-two": code = 2
                            elif case == "success-one": code = 1
                            elif case in ("ownership", "resource", "timeout"):
                                raise RuntimeError("controlled fatal " + case)
                            elif case == "live-cancel":
                                handlers[signal.SIGTERM](signal.SIGTERM, None)
                                checkpoint()
                            elif case == "source-change": (root / "input.txt").write_text("changed")
                            elif case == "tool-change": (root / "forge").write_text("changed")
                        raw = json.dumps(payload)
                        if index == target and case in ("invalid-json", "compilation"):
                            raw, code = "compiler failure", 1
                    (out / (label + ".log")).write_text(raw)
                    return code

                def close(self):
                    self.closes += 1
                    self.reaped = True

            def hashing(path):
                if case == "final-hash-cancel" and labels[-1:] == ["after-inventory"] and not fired:
                    fired.append(True)
                    handlers[signal.SIGTERM](signal.SIGTERM, None)
                return original_digest(path)

            def publication(path, target_path):
                if case in ("publication-cancel", "post-publication-cancel") and path.name == "verdict.json.tmp" \
                        and json.loads(path.read_text())["status"] == "PASS" and not fired:
                    if case == "post-publication-cancel": original_replace(path, target_path)
                    fired.append(True)
                    handlers[signal.SIGTERM](signal.SIGTERM, None)
                return original_replace(path, target_path)

            def buffered_write(path, text, *args, **kwargs):
                if case == "buffered-write-cancel" and path.name == "verdict.json.tmp" \
                        and json.loads(text)["status"] == "PASS" and not fired:
                    with path.open("w") as handle:
                        handle.write(text)
                        fired.append(True)
                        handlers[signal.SIGTERM](signal.SIGTERM, None)
                return original_write(path, text, *args, **kwargs)

            env = dict(GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", GITHUB_OUTPUT=str(root / "output"),
                       GITHUB_SHA="merge", PR_BASE_SHA="base", PR_HEAD_SHA="head", FOUNDRY_PROFILE="default")
            error = None
            with patch.object(Path, "cwd", return_value=root), patch.object(runner, "hosted"), \
                    patch.dict(os.environ, env), patch.object(runner, "OwnedChild", PureChild), \
                    patch.object(runner, "action_tool", return_value=root / "forge"), \
                    patch.object(runner, "TEST_SOURCE_HASHES", {p: fixtures[p] for p in TEST_SOURCE_HASHES}), \
                    patch.object(runner, "PRODUCTION_SOURCE_HASHES", {p: fixtures[p] for p in PRODUCTION_SOURCE_HASHES}), \
                    patch.object(runner, "PRODUCTION_DIFF_SHA256", hashlib.sha256(fixture_diff.encode()).hexdigest()), \
                    patch.object(runner, "digest", side_effect=hashing), \
                    patch.object(signal, "signal", side_effect=lambda sig, handler: handlers.update({sig: handler})), \
                    patch.object(Path, "replace", publication), patch.object(Path, "write_text", buffered_write):
                try:
                    runner.main()
                except (RuntimeError, ValueError, OSError) as exc:
                    error = exc
            native = [label for label in labels if re.fullmatch(r"suite-[1-9]", label)]
            verdict_path = evidence / "verdict.json"
            verdict = json.loads(verdict_path.read_text()) if verdict_path.exists() else None
            self.assertTrue(all(child.reaped and child.closes == 1 for child in children))
            native_commands = [args for args in commands if args[:2] == [str(root / "forge"), "test"]]
            self.assertEqual(native_commands, [[str(root / "forge"), "test", "--match-path", path, "--json", "-vvv"]
                                               for path in paths[:len(native)]])
            if case.endswith("-cancel") and case != "live-cancel":
                self.assertEqual(fired, [True])
                self.assertEqual(labels[-1], "after-inventory")
            if case == "collision":
                self.assertEqual((evidence / "sentinel").read_text(), "do not touch")
                self.assertEqual((root / "output").read_text(), "")
            return verdict, native, commands, error

    def test_nine_file_success_and_exact_commands(self):
        verdict, native, commands, error = self.exercise()
        self.assertEqual(verdict["status"], "PASS")
        self.assertEqual(native, [f"suite-{i}" for i in range(1, 10)])
        self.assertIsNone(error)
        self.assertIn(["git", *PRODUCTION_DIFF_ARGUMENTS], commands)
        self.assertIn(["git", "diff", "--exit-code", BASE, "HEAD", "--", *PROTECTED, *PROTECTED_EXCLUSIONS], commands)

    def test_complete_failures_at_every_position_collect_all_and_fail(self):
        for indices in (*({i} for i in range(1, 10)), set(range(1, 10))):
            with self.subTest(indices=indices):
                verdict, native, _, error = self.exercise(failure_indices=indices)
                self.assertEqual(native, [f"suite-{i}" for i in range(1, 10)])
                self.assertEqual(verdict["status"], "FAIL")
                self.assertEqual(verdict["native_tests"], "FAIL")
                self.assertIsNotNone(error)

    def test_diff_pins_and_identity_fail_before_tests(self):
        for case in ("head", "parents", "dirty", "protected", "paths", "diff", "frozen-input", "dependencies", "config"):
            with self.subTest(case=case):
                verdict, native, _, error = self.exercise(case)
                self.assertEqual(native, [])
                self.assertEqual(verdict["status"], "FAIL")
                self.assertIsNotNone(error)

    def test_fatal_results_integrity_and_process_faults_abort(self):
        for case in ("failure-zero", "skip", "empty", "missing", "extra", "contract-missing", "contract-extra",
                     "exit-two", "success-one", "invalid-json", "compilation", "ownership", "resource", "timeout",
                     "source-change", "tool-change", "live-cancel"):
            with self.subTest(case=case):
                verdict, native, _, error = self.exercise(case)
                self.assertEqual(native, ["suite-1", "suite-2", "suite-3"])
                self.assertEqual(verdict["status"], "FAIL")
                self.assertIsNotNone(error)

    def test_real_cancellation_during_finalization_and_buffered_publication(self):
        for case in ("final-hash-cancel", "publication-cancel", "buffered-write-cancel", "post-publication-cancel"):
            with self.subTest(case=case):
                verdict, native, _, error = self.exercise(case)
                self.assertEqual(len(native), 9)
                self.assertEqual(verdict["status"], "FAIL")
                self.assertIsNotNone(error)

    def test_existing_evidence_directory_is_not_claimed_or_modified(self):
        verdict, native, commands, error = self.exercise("collision")
        self.assertIsNone(verdict)
        self.assertEqual(native, [])
        self.assertEqual(commands, [])
        self.assertIsInstance(error, FileExistsError)

    def test_multiclass_inherited_manifest_is_exact(self):
        transmuter = MANIFEST["test/Transmuter.t.sol"]
        self.assertEqual(len(transmuter["TransmuterTest"]), 127)
        self.assertEqual(len(transmuter["TransmuterPhase234Tests"]), 180)
        self.assertLessEqual(transmuter["TransmuterTest"], transmuter["TransmuterPhase234Tests"])
        self.assertEqual(sum(len(names) for contracts in MANIFEST.values() for names in contracts.values()), 439)
        self.assertEqual(sum(map(len, MANIFEST["test/TransmuterFlatPublicFee.t.sol"].values())), 42)
        self.assertIn("test_Seam4_PegDebt_RealCdpToRealTransmuter_SwapsCdtForPairedAsset",
                      MANIFEST["test/RealRevenuePathWiring.t.sol"]["RealRevenuePathWiringTest"])
        self.assertEqual(len(MANIFEST["test/RealCuratorRevenueWiring.t.sol"]["RealCuratorRevenueWiringTest"]), 9)
        self.assertIn("test_AprAllowance_NonCdtPositiveGainPaysNetFlatFeeToRealRevenueDistributor",
                      MANIFEST["test/RealCuratorRevenueWiring.t.sol"]["RealCuratorRevenueWiringTest"])
        self.assertEqual(len(MANIFEST["test/DeploymentVault/Recall.t.sol"]["DeploymentVaultRecallTest"]), 15)
        self.assertIn("test_repay_usdcVault_convertsThroughTransmuter",
                      MANIFEST["test/DeploymentVault/Recall.t.sol"]["DeploymentVaultRecallTest"])
        payload = {"p:" + name: {"test_results": {test + "()": {"status": "Success"} for test in tests}}
                   for name, tests in transmuter.items()}
        file_results(json.dumps(payload), "p", transmuter, 0)
        inherited = sorted(transmuter["TransmuterTest"])[0] + "()"
        del payload["p:TransmuterPhase234Tests"]["test_results"][inherited]
        with self.assertRaises(RuntimeError):
            file_results(json.dumps(payload), "p", transmuter, 0)
        with self.assertRaises(RuntimeError):
            file_results("{}", "p", {}, 0)

    def test_added_preview_manifests_and_fatal_results(self):
        for path, contract, count in (("test/CuratorNativeDecimals.t.sol", "CuratorNativeDecimalsTest", 9),
                                      ("test/VaultLensNativeApr.t.sol", "VaultLensNativeAprTest", 11)):
            self.assertEqual(set(MANIFEST[path]), {contract})
            self.assertEqual(len(MANIFEST[path][contract]), count)
        for target in (8, 9):
            for case in ("skip", "empty", "missing", "extra", "contract-missing", "contract-extra",
                         "invalid-json", "compilation", "source-change", "tool-change", "live-cancel"):
                with self.subTest(target=target, case=case):
                    verdict, native, _, error = self.exercise(case, target=target)
                    self.assertEqual(native, [f"suite-{i}" for i in range(1, target + 1)])
                    self.assertEqual(verdict["status"], "FAIL")
                    self.assertIsNotNone(error)

    def test_malformed_result_shapes_never_pass(self):
        malformed = [None, [], {}, {"p:C": []}, {"p:C": {"test_results": []}},
                     {"p:C": {"test_results": {"test_A()": {}}}},
                     {"p:C": {"test_results": {"test_A()": {"status": "Skipped"}}}}]
        for value in malformed:
            with self.subTest(value=value), self.assertRaises((RuntimeError, TypeError, KeyError, ValueError)):
                file_results(json.dumps(value), "p", {"C": {"test_A"}}, 0)

    def test_canonical_approved_production_identity(self):
        self.assertEqual(BASE, "ef15d946774860e74f378b1a501abcd4c57a2dfb")
        self.assertEqual(PRODUCTION_PATHS, ['contracts/Transmuter.sol', 'contracts/interfaces/ITransmuterDrawTracker.sol', 'contracts/lens/VaultLens.sol', 'contracts/vaults/CuratorVault.sol'])
        self.assertEqual(PRODUCTION_DIFF_SHA256, "b7cd0b86b340534a4d276dee0fc9973c3ff1f2c892b5dc5287d2980244652c84")
        self.assertEqual(PRODUCTION_DIFF_ARGUMENTS, ["-c", "core.quotePath=true", "-c", "core.autocrlf=false",
            "diff", "--no-ext-diff", "--no-textconv", "--binary", "--full-index", "--no-renames",
            "--diff-algorithm=myers", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--unified=3",
            "-O/dev/null", BASE, "HEAD", "--", "contracts", "script"])
        self.assertEqual(set(PROTECTED_EXCLUSIONS), {":(exclude)" + path for path in (
            "scripts/transmuter-public-fee-ci.py", "scripts/test_transmuter_public_fee_ci.py",
            ".github/workflows/transmuter-public-fee.yml", "test/TransmuterFlatPublicFee.t.sol",
            "test/Transmuter.t.sol", "test/TransmuterDrawTracker.t.sol", "test/CuratorRecallRetirement.t.sol",
            "test/RealCuratorRevenueWiring.t.sol", "test/DeploymentVault/Recall.t.sol",
            "test/CuratorNativeDecimals.t.sol", "test/VaultLensNativeApr.t.sol")})

    def test_ported_core_and_control_ast_provenance(self):
        verify_provenance()
        tree = ast.parse(Path(__file__).read_text())
        cls = next(node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == "Controls")
        methods = {node.name: node for node in cls.body if isinstance(node, ast.FunctionDef)}
        for name, expected in CONTROL_PROVENANCE["method_ast_sha256"].items():
            self.assertEqual(hashlib.sha256(ast.dump(methods[name]).encode()).hexdigest(), expected, name)

    def test_workflow_triggers_cover_every_protected_root(self):
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/transmuter-public-fee.yml"
        block = workflow.read_text().split("    paths:\n", 1)[1].split("\npermissions:", 1)[0]
        paths = re.findall(r"^      - '([^']+)'$", block, re.M)
        file_roots = {"foundry.toml", "foundry.lock", "remappings.txt", ".gitmodules", ".gitignore"}
        expected = {root if root in file_roots else root + "/**" for root in ["contracts", "script", *PROTECTED]}
        self.assertEqual(set(paths), expected)
        self.assertEqual(len(paths), len(set(paths)))

    def test_no_cli_selectors_or_overrides(self):
        for args in (["--match-path", "anything"], ["--include-finalize"], ["--terminal-only"], ["--gas-limit", "1"]):
            with patch.object(sys, "argv", [runner.__file__, *args]), patch.object(subprocess, "Popen") as child, \
                    self.subTest(args=args), self.assertRaises(RuntimeError):
                runpy.run_path(runner.__file__, run_name="__main__")
            child.assert_not_called()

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


if __name__ == "__main__":
    unittest.main()
