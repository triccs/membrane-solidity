#!/usr/bin/env python3
"""Hermetic R44 exit-status detector; uses real temporary Git repositories."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


PARSER = argparse.ArgumentParser(description=__doc__)
PARSER.add_argument("--checker", type=Path, default=Path(__file__).with_name("check_drift.sh"))
ARGS, UNITTEST_ARGS = PARSER.parse_known_args()
CHECKER = ARGS.checker.resolve()
# Prevent caller Git overrides/global hooks from moving fixture commits outside
# their temporary repository or depending on the developer's configuration.
FIXTURE_ENV = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
FIXTURE_ENV.update({"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull})


class DriftExitStatusTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="check-drift-r44-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "specs").mkdir()
        (self.root / "contracts").mkdir()
        self.git("init", "-q")
        self.git("config", "user.name", "Drift fixture")
        self.git("config", "user.email", "drift-fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.write("source.rs", "old source\n")
        self.write("untouched.rs", "unchanged source\n")
        self.write("contracts/Fixture.sol", "// one\n// two\n// three\n")
        self.git("add", ".")
        self.git("commit", "-qm", "fixture base")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write("source.rs", "changed source\n")
        self.git("add", "source.rs")
        self.git("commit", "-qm", "fixture source change")
        self.tip = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        result = subprocess.run(
            ["git", "-C", str(self.root), *args],
            capture_output=True,
            text=True,
            check=True,
            env=FIXTURE_ENV,
        )
        return result.stdout

    def write(self, path, content):
        (self.root / path).write_text(content)

    def row(self, source, sha=None, identifier="TR.inv_fixture"):
        return f"| {identifier} | organs/fixture.qnt:inv_fixture | {source} | {sha or self.base} | every organ's safety |\n"

    def run_checker(self, rows=None):
        if rows is not None:
            self.write("specs/SPEC_MAP.md", rows)
        result = subprocess.run(
            ["bash", str(CHECKER)],
            cwd=self.root,
            capture_output=True,
            text=True,
            env={
                **FIXTURE_ENV,
                "DRIFT_BASE": self.base,
            },
        )
        return result.returncode, result.stdout + result.stderr

    def test_changed_stale_source_fails_with_count(self):
        code, output = self.run_checker(self.row("source.rs:1"))
        self.assertIn("DRIFT:", output)
        self.assertEqual(code, 1, output)
        self.assertIn("Found 1 drift row(s)", output)
        self.assertNotIn("check_drift: clean", output)

    def test_multiple_rows_and_semicolon_refs_accumulate(self):
        rows = self.row("source.rs:1; source.rs:1")
        rows += self.row("source.rs:1", identifier="TR.inv_second")
        code, output = self.run_checker(rows)
        self.assertEqual(output.count("DRIFT:"), 3, output)
        self.assertEqual(code, 1, output)
        self.assertIn("Found 3 drift row(s)", output)

    def test_matching_plain_and_wrapped_hex_sha_are_clean(self):
        for sha in (self.tip, f"`{self.tip}`"):
            with self.subTest(sha=sha):
                code, output = self.run_checker(self.row("source.rs:1", sha))
                self.assertEqual(code, 0, output)
                self.assertIn("check_drift: clean", output)
                self.assertNotIn("DRIFT:", output)

    def test_stale_wrapped_hex_sha_still_fails(self):
        code, output = self.run_checker(self.row("source.rs:1", f"`{self.base}`"))
        self.assertEqual(code, 1, output)
        self.assertIn(f"SPEC_MAP records {self.base}", output)
        self.assertIn("Found 1 drift row(s)", output)
        self.assertNotIn("check_drift: clean", output)

    def test_malformed_sha_wrappers_are_not_normalized(self):
        for sha in (f"`{self.tip}", f"{self.tip}`", f"``{self.tip}``", f"` {self.tip} `", "``", "`HEAD`"):
            with self.subTest(sha=sha):
                code, output = self.run_checker(self.row("source.rs:1", sha))
                self.assertEqual(code, 1, output)
                self.assertIn(f"SPEC_MAP records {sha}", output)
                self.assertIn("Found 1 drift row(s)", output)

    def test_stale_but_untouched_source_is_clean(self):
        # The row differs from untouched.rs's last commit, but this PR did not
        # touch that source. Preserve the original intersection policy.
        code, output = self.run_checker(self.row("untouched.rs:1", self.tip))
        self.assertEqual(code, 0, output)
        self.assertNotIn("DRIFT:", output)

    def test_pending_and_unspecified_rows_keep_existing_skip_policy(self):
        rows = self.row("source.rs:1", "<pending-init-sync>")
        rows += self.row("source.rs:1", "—", identifier="TR.inv_unspecified")
        code, output = self.run_checker(rows)
        self.assertEqual(code, 0, output)
        self.assertNotIn("DRIFT:", output)

    def test_missing_rust_reference_fails_existing_counter_policy(self):
        # The original missing-file branch explicitly increments drift_count.
        # Its intended failure must survive after the loop returns.
        code, output = self.run_checker(self.row("contracts/missing/src/contract.rs:1"))
        self.assertIn("references missing file:", output)
        self.assertEqual(code, 1, output)
        self.assertIn("Found 1 drift row(s)", output)
        self.assertNotIn("check_drift: clean", output)

    def test_missing_and_changed_source_counts_both(self):
        rows = self.row("missing.rs:1; source.rs:1")
        code, output = self.run_checker(rows)
        self.assertEqual(code, 1, output)
        self.assertIn("references missing file:", output)
        self.assertIn("DRIFT:", output)
        self.assertIn("Found 2 drift row(s)", output)

    def test_missing_solidity_remains_fatal_even_with_pending_sha(self):
        code, output = self.run_checker(self.row("contracts/Missing.sol:1", "<pending-init-sync>"))
        self.assertEqual(code, 1, output)
        self.assertIn("SOLIDITY MISSING:", output)

    def test_out_of_range_solidity_remains_fatal(self):
        code, output = self.run_checker(self.row("contracts/Fixture.sol:1-4", self.base))
        self.assertEqual(code, 1, output)
        self.assertIn("SOLIDITY OUT-OF-RANGE:", output)

    def test_valid_solidity_reference_remains_clean(self):
        code, output = self.run_checker(self.row("contracts/Fixture.sol:1,2-3", self.base))
        self.assertEqual(code, 0, output)
        self.assertIn("check_drift: clean", output)

    def test_missing_spec_map_retains_status_two(self):
        code, output = self.run_checker()
        self.assertEqual(code, 2, output)
        self.assertIn("SPEC_MAP.md not found", output)

    def test_empty_spec_map_retains_extraction_failure(self):
        code, output = self.run_checker("")
        self.assertEqual(code, 1, output)
        self.assertNotIn("check_drift: clean", output)

    def test_nonmatching_spec_map_retains_extraction_failure(self):
        code, output = self.run_checker("# SPEC_MAP\nNo invariant rows are present.\n")
        self.assertEqual(code, 1, output)
        self.assertNotIn("check_drift: clean", output)

    def test_unreadable_spec_map_retains_grep_io_failure(self):
        spec_map = self.root / "specs/SPEC_MAP.md"
        self.write("specs/SPEC_MAP.md", self.row("source.rs:1", self.tip))
        spec_map.chmod(0)
        try:
            if os.access(spec_map, os.R_OK):
                self.skipTest("current user can read mode-000 files")
            code, output = self.run_checker()
            self.assertEqual(code, 2, output)
            self.assertNotIn("check_drift: clean", output)
        finally:
            spec_map.chmod(0o600)


if __name__ == "__main__":
    unittest.main(argv=[__file__, *UNITTEST_ARGS])
