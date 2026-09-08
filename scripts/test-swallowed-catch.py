#!/usr/bin/env python3
"""Negative controls for the swallowed-catch source gate (no Foundry needed)."""
from pathlib import Path
import shutil
import subprocess
import tempfile

SOURCE = Path(__file__).resolve().with_name("check-swallowed-catch.sh")


def check(source, allowlist=""):
    with tempfile.TemporaryDirectory(prefix="swallowed-catch-") as directory:
        root = Path(directory)
        (root / "scripts").mkdir()
        (root / "contracts").mkdir()
        shutil.copy2(SOURCE, root / "scripts/check-swallowed-catch.sh")
        (root / "scripts/swallowed-catch-allowlist.txt").write_text(allowlist)
        (root / "contracts/Fixture.sol").write_text(source)
        return subprocess.run(
            ["bash", str(root / "scripts/check-swallowed-catch.sh")],
            capture_output=True, text=True, check=False,
        )


fixture = """pragma solidity ^0.8.24;
contract Fixture {
    function probe() external {
        // function misleading must never replace the actual enclosing function.
        try this.probe() {} catch {}
    }
}
"""
# Instance regression: prose formerly changed the allowlist key to misleading.
allowed = check(fixture, "contracts/Fixture.sol:probe\n")
assert allowed.returncode == 0, allowed.stderr
# Negative control: new swallow-all sites fail and identify the true function.
rejected = check(fixture)
assert rejected.returncode == 1, rejected.stdout + rejected.stderr
assert "in function probe()" in rejected.stderr, rejected.stderr
# Handled failure must not trip the detector.
handled = check(fixture.replace("catch {}", "catch { revert(); }"))
assert handled.returncode == 0, handled.stderr
print("SWALLOWED-CATCH SELF-TEST: OK (comment regression + negative/handled controls)")
