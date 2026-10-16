#!/usr/bin/env python3
"""Negative controls for scripts/state-machine.py on a synthetic repo (stdlib only)."""
from pathlib import Path
import json
import os
import subprocess
import tempfile

TOOL = Path(__file__).resolve().with_name("state-machine.py")

SOL = """// SPDX
contract Vault {
    uint256 public total; // function ghost(
    /* function commented(uint x) external {} */
    function deposit(uint256 a) external { total += a; }
    function withdraw(
        uint256 a
    ) public returns (uint256) { total -= a; return a; }
    function peek() external view returns (uint256) { return total; }
    function _hidden() internal {}
    function setCap(uint256 c) external {}
}

interface IVault {
    function migrate(uint256 a) external;
}

contract Helper {
    function poke() external {}
}
"""


def registry(**over):
    t_dep = {"from": "Empty", "to": "Funded", "trigger": "Vault.deposit", "status": "CURRENT",
             "ref": "contracts/Vault.sol#deposit"}
    t_wd = {"from": "Funded", "to": "Empty", "trigger": "Vault.withdraw", "status": "CURRENT"}
    t_fut = {"from": "Funded", "to": "Frozen", "trigger": "Vault.freeze", "status": "ASSUMED",
             "basis": "board:T1"}
    reg = {"scope": ["Vault"], "exclusions": [{"pattern": "Vault.set*", "reason": "config"}],
           "machines": [{"id": "vault", "name": "Vault", "states": [
               {"id": "Empty", "status": "CURRENT"}, {"id": "Funded", "status": "CURRENT"},
               {"id": "Frozen", "status": "ASSUMED", "basis": "doc:specs/x.md"}],
               "transitions": [t_dep, t_wd, t_fut]}]}
    for k, v in over.items():
        v(reg)
    return reg


def run(root, *args):
    p = subprocess.run(["python3", str(TOOL), *args], capture_output=True, text=True,
                       env={**os.environ, "STATE_MACHINE_ROOT": str(root)})
    assert "Traceback" not in p.stderr, p.stderr
    return p.returncode, p.stdout + p.stderr


def world(d, reg):
    root = Path(d)
    (root / "contracts").mkdir()
    (root / "contracts/Vault.sol").write_text(SOL)
    sm = root / "specs/state-machine"
    sm.mkdir(parents=True)
    (sm / "machines.json").write_text(json.dumps(reg))
    (sm / "STATE_MACHINE.md").write_text(
        "# x\n<!-- BEGIN GENERATED: scripts/state-machine.py render -->\n<!-- END GENERATED -->\n")
    assert run(root, "render")[0] == 0
    return root


def case(name, mutate, ok, needle="", strict=False):
    with tempfile.TemporaryDirectory() as d:
        reg = registry()
        if mutate:
            mutate(reg)
        root = world(d, reg)
        rc, out = run(root, "check", *(["--strict"] if strict else []))
        assert (rc == 0) == ok and needle in out, (name, ok, needle, rc, out)


def T(reg, i):
    return reg["machines"][0]["transitions"][i]


def main():
    case("baseline passes", None, True, "1 machines")
    case("baseline passes --strict", None, True, strict=True)
    case("missing CURRENT trigger", lambda r: T(r, 0).update(trigger="Vault.depositAll"), False,
         "function not found")
    case("view fn as CURRENT trigger", lambda r: T(r, 0).update(trigger="Vault.peek"), False,
         "internal or view/pure")
    case("internal fn as CURRENT trigger", lambda r: T(r, 0).update(trigger="Vault._hidden"), False,
         "internal or view/pure")
    case("commented-out fn is not real", lambda r: T(r, 0).update(trigger="Vault.commented"), False,
         "function not found")
    case("unknown contract", lambda r: T(r, 0).update(trigger="Nope.deposit"), False, "contract not found")
    case("bad ref symbol", lambda r: T(r, 0).update(ref="contracts/Vault.sol#nothere"), False, "not in")
    case("bad ref file", lambda r: T(r, 0).update(ref="contracts/Gone.sol#x"), False, "file not found")
    case("undeclared state", lambda r: T(r, 1).update(to="Closed"), False, "undeclared state")
    case("bad status", lambda r: T(r, 1).update(status="MAYBE"), False, "status")
    case("ASSUMED without basis", lambda r: T(r, 2).pop("basis"), False, "needs a `basis`")
    case("landed assumption warns", lambda r: T(r, 2).update(trigger="Vault.setCap"), True, "promote")
    case("landed assumption fails --strict", lambda r: T(r, 2).update(trigger="Vault.setCap"), False,
         "promote", strict=True)
    case("unmodeled fn warns", lambda r: r["machines"][0]["transitions"].pop(1), True, "unmodeled: Vault.withdraw")
    case("unmodeled fn fails --strict", lambda r: r.update(exclusions=[]), False, "unmodeled: Vault.setCap",
         strict=True)
    case("coupling to unknown machine", lambda r: r["machines"][0].update(couplings=[{"state": "Funded", "target": "nope"}]),
         False, "not a machine id")
    case("coupling from undeclared state", lambda r: r["machines"][0].update(couplings=[{"state": "Gone", "target": "vault"}]),
         False, "undeclared state")
    case("seam to missing fn", lambda r: r.update(seam=[{"app": "x", "contract": "Vault.nope", "status": "WIRED-EVM"}]),
         False, "seam: Vault.nope")
    case("seam MISSING that exists warns", lambda r: r.update(seam=[{"app": "x", "contract": "Vault.deposit",
                                                                       "status": "MISSING-IN-CONTRACT"}]), True, "now exists")
    case("interface fn in same file is not the contract's", lambda r: T(r, 0).update(trigger="Vault.migrate"),
         False, "function not found")
    case("other contract's fn in same file is not the contract's", lambda r: T(r, 0).update(trigger="Vault.poke"),
         False, "function not found")
    case("second contract in a file resolves", lambda r: T(r, 0).update(trigger="Helper.poke"), True)
    case("stale exclusion warns", lambda r: r["exclusions"].append({"pattern": "Vault.gone*", "reason": "x"}),
         True, "matches no in-scope")
    case("stale exclusion fails --strict", lambda r: r["exclusions"].append({"pattern": "Vault.gone*", "reason": "x"}),
         False, "matches no in-scope", strict=True)
    case("ASSUMED modifies existing fn: no promote", lambda r: T(r, 2).update(trigger="Vault.deposit", modifies=True),
         True, strict=True)
    case("ASSUMED modifies missing fn fails", lambda r: T(r, 2).update(trigger="Vault.freeze", modifies=True),
         False, "does not exist")
    case("duplicate machine id", lambda r: r["machines"].append(dict(r["machines"][0])), False, "declared twice")
    # domains: one generated page per domain; a hand edit or a missing page is stale
    def with_domain(r):
        r["domains"] = [{"id": "core", "title": "Core"}]
        r["machines"][0]["domain"] = "core"
    with tempfile.TemporaryDirectory() as d:
        reg = registry()
        with_domain(reg)
        root = world(d, reg)
        page = root / "specs/state-machine/core.md"
        assert page.exists() and "### Vault" in page.read_text(), "domain page not rendered"
        assert "### Vault" not in (root / "specs/state-machine/STATE_MACHINE.md").read_text()
        assert run(root, "check")[0] == 0
        page.write_text(page.read_text() + "hand edit\n")
        rc, out = run(root, "check")
        assert rc == 1 and "core.md: generated page is stale" in out, out
        page.unlink()
        rc, out = run(root, "check")
        assert rc == 1 and "core.md: generated page is stale" in out, out
    case("undeclared domain", lambda r: (with_domain(r), r["machines"][0].update(domain="nope")), False,
         "not declared in `domains`")
    # stale doc: edit the registry after render
    with tempfile.TemporaryDirectory() as d:
        root = world(d, registry())
        reg = registry()
        T(reg, 0)["effect"] = "changed"
        (root / "specs/state-machine/machines.json").write_text(json.dumps(reg))
        rc, out = run(root, "check")
        assert rc == 1 and "stale" in out, out
    # bad inputs: no traceback, clear message, non-zero
    with tempfile.TemporaryDirectory() as d:
        root = world(d, registry())
        (root / "specs/state-machine/machines.json").write_text("{not json")
        rc, out = run(root, "check")
        assert rc == 2 and "not valid JSON" in out, out
        rc, out = run(root, "bogus")
        assert rc == 2, out
        rc, out = run(root, "check", "--app")
        assert rc == 2 and "--app needs" in out, out
        rc, out = run(root, "check", "--app", str(Path(d) / "it's missing"))
        assert rc == 2 and "not a membrane-app clone" in out, out
    print("test-state-machine: all cases pass")


if __name__ == "__main__":
    main()
