#!/usr/bin/env python3
"""Negative controls for the factory checks: check-guards.py, check-state-machines.py, verify.sh.

Synthetic repos in temp dirs only - never reads contracts/ or test/ of this repo,
so a contract edit cannot turn this red. Run: python3 scripts/tests/test_factory_checks.py
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent
GUARDS = SCRIPTS / "check-guards.py"
STATES = SCRIPTS / "check-state-machines.py"
VERIFY = SCRIPTS / "verify.sh"


def write(root: Path, rel: str, body: str) -> Path:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(textwrap.dedent(body))
    return p


def run(*args: str, env: dict | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(list(args), capture_output=True, text=True, env={**os.environ, **(env or {})})


class GuardRegistry(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        write(self.root, "audit/X-findings.md", "# X\n### X-1 bug (Critical)\n### X-2 other (Minor)\n")
        write(self.root, "test/X.t.sol", "contract XTest {\n    function test_pinsX1() public {}\n}\n")

    def tearDown(self):
        self.tmp.cleanup()

    def registry(self, *rows: dict) -> None:
        (self.root / "audit/guards.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))

    def baseline(self, total: int, unguarded: int) -> None:
        (self.root / "audit/guards-baseline.json").write_text(json.dumps({"total": total, "unguarded": unguarded}))

    def check(self, *extra: str) -> subprocess.CompletedProcess:
        return run(sys.executable, str(GUARDS), "--root", str(self.root), *extra)

    @staticmethod
    def row(i: str, status: str, guards: list, line: int = 2) -> dict:
        return {"id": i, "source": f"audit/X-findings.md:{line}", "class": "c", "severity": "critical",
                "status": status, "guards": guards, "note": "n"}

    def test_valid_registry_passes(self):
        self.registry(self.row("X-1", "guarded", [{"kind": "test", "path": "test/X.t.sol", "symbol": "test_pinsX1"}]),
                      self.row("X-2", "unguarded", [], 3))
        self.baseline(2, 1)
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("X-2", r.stdout)  # unguarded critical is listed

    def test_missing_guard_file_fails(self):
        self.registry(self.row("X-1", "guarded", [{"kind": "test", "path": "test/Gone.t.sol", "symbol": "test_pinsX1"}]))
        self.baseline(1, 0)
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("does not exist", r.stdout)

    def test_missing_guard_symbol_fails(self):
        self.registry(self.row("X-1", "guarded", [{"kind": "test", "path": "test/X.t.sol", "symbol": "test_renamed"}]))
        self.baseline(1, 0)
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("symbol `test_renamed` not declared", r.stdout)

    def test_symbol_mentioned_but_not_declared_fails(self):
        write(self.root, "test/X.t.sol", "contract XTest {\n    // see test_pinsX1\n}\n")
        self.registry(self.row("X-1", "guarded", [{"kind": "test", "path": "test/X.t.sol", "symbol": "test_pinsX1"}]))
        self.baseline(1, 0)
        self.assertEqual(self.check().returncode, 1)

    def test_ratchet_trips_when_unguarded_rises(self):
        self.registry(self.row("X-1", "unguarded", []), self.row("X-2", "unguarded", [], 3))
        self.baseline(2, 1)
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("RATCHET: unguarded rose 1 -> 2", r.stdout)

    def test_ratchet_trips_when_total_falls(self):
        self.registry(self.row("X-1", "unguarded", []))
        self.baseline(2, 1)
        r = self.check("--json")
        self.assertEqual(r.returncode, 1)
        self.assertFalse(json.loads(r.stdout)["ok"])

    def test_bad_status_and_contradiction_fail(self):
        self.registry(self.row("X-1", "fixed", []),
                      self.row("X-2", "unguarded", [{"kind": "test", "path": "test/X.t.sol", "symbol": "test_pinsX1"}], 3))
        self.baseline(2, 1)
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not in", r.stdout)
        self.assertIn("unguarded but lists guards", r.stdout)

    def test_missing_baseline_is_tooling_error(self):
        self.registry(self.row("X-1", "unguarded", []))
        self.assertEqual(self.check().returncode, 2)


class StateMachines(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        write(self.root, "contracts/A.sol", """\
            contract A {
                enum Phase { Open, Closed }
                enum Mode { Fast, Slow }
                Phase public phase;
                bool public paused;
                function close() external { phase = Phase.Closed; }
                function isOpen() external view returns (bool) { return phase == Phase.Open; }
            }
            """)
        # Phase is referenced by an invariant; Mode only by a unit test.
        write(self.root, "test/invariants/AInv.t.sol", "contract AInv { function invariant_p() public { A.Phase p; } }\n")
        write(self.root, "test/A.t.sol", "contract AT { function test_m() public { A.Mode m = A.Mode.Fast; } }\n")
        (self.root / "audit").mkdir()
        self.base = self.root / "audit/state-machines-baseline.json"

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, *extra: str) -> subprocess.CompletedProcess:
        return run(sys.executable, str(STATES), "--root", str(self.root), *extra)

    def test_zero_ref_enum_is_uncovered_and_trips_ratchet(self):
        self.base.write_text(json.dumps({"uncovered": []}))
        r = self.check("--json")
        self.assertEqual(r.returncode, 1, r.stderr)
        res = json.loads(r.stdout)
        by = {e["name"]: e for e in res["enums"]}
        self.assertTrue(by["Mode"]["uncovered"])
        self.assertEqual(by["Mode"]["inv_refs"] + by["Mode"]["formal_refs"], 0)
        self.assertFalse(by["Phase"]["uncovered"])
        self.assertEqual(by["Phase"]["transitions"], 1)  # the `==` comparison is not a transition
        self.assertEqual(res["new_uncovered"], ["Mode@contracts/A.sol"])
        self.assertIn("phase", {f["name"] for f in res["flags"]})
        self.assertIn("paused", {f["name"] for f in res["flags"]})

    def test_baselined_uncovered_passes_and_formal_ref_covers(self):
        self.base.write_text(json.dumps({"uncovered": ["Mode@contracts/A.sol"]}))
        self.assertEqual(self.check().returncode, 0)
        write(self.root, "specs/quint/a.qnt", "module a { type Mode = Fast | Slow }\n")
        r = self.check("--json")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(json.loads(r.stdout)["uncovered"], [])


class VerifyEntrypoint(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out = self.root / "out"

    def tearDown(self):
        self.tmp.cleanup()

    def verify(self, gates: str, *args: str) -> tuple[subprocess.CompletedProcess, dict]:
        gf = write(self.root, "gates.txt", gates)
        r = run("bash", str(VERIFY), *args, env={"VERIFY_GATES_FILE": str(gf), "VERIFY_ROOT": str(self.root),
                                               "VERIFY_OUT_DIR": str(self.out)})
        packet = json.loads((self.out / "packet.json").read_text())
        return r, {g["name"]: g for g in packet["gates"]} | {"_packet": packet}

    def test_missing_tool_is_not_run_and_failure_is_nonzero(self):
        r, g = self.verify(
            "ok|both|0|bash|-|-|echo fine\n"
            "notool|both|0|definitely-not-a-real-tool-xyz|-|-|definitely-not-a-real-tool-xyz --check\n"
            "broken|both|0|bash|-|-|echo boom; exit 1\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(g["ok"]["status"], "PASS")
        self.assertEqual(g["notool"]["status"], "NOT_RUN")
        self.assertIn("tool not on PATH", g["notool"]["reason"])
        self.assertEqual(g["broken"]["status"], "FAIL")
        self.assertEqual(g["broken"]["output_tail"], ["boom"])
        self.assertEqual(g["_packet"]["verdict"], "FAIL")
        self.assertTrue((self.out / "packet.md").is_file())

    def test_not_run_never_passes_and_does_not_fail(self):
        r, g = self.verify(
            "ok|both|0|bash|-|-|true\n"
            "fullonly|full|0|bash|-|-|true\n"
            "precond|both|0|bash|2|-|echo 'missing artifact'; exit 2\n"
            "dep|both|0|bash|-|fullonly|true\n"
            "crash|both|1|bash|-|-|exit 3\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)  # crash is advisory
        self.assertEqual(g["fullonly"]["status"], "NOT_RUN")
        self.assertEqual(g["precond"]["status"], "NOT_RUN")
        self.assertIn("missing artifact", g["precond"]["reason"])
        self.assertEqual(g["dep"]["status"], "NOT_RUN")
        self.assertEqual(g["crash"]["status"], "ERROR")
        self.assertTrue(g["crash"]["advisory"])

    def test_blocking_error_fails(self):
        r, g = self.verify("crash|both|0|bash|-|-|exit 3\n")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(g["crash"]["status"], "ERROR")
        self.assertEqual(g["crash"]["exit_code"], 3)


if __name__ == "__main__":
    unittest.main(verbosity=1)
