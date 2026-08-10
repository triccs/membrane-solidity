#!/usr/bin/env python3
"""Interface/implementation selector-conformance gate.

WHY THIS EXISTS
---------------
Three separate production defects in this repo shared one root cause: a
contract called another in-repo contract through a locally-declared interface
whose selector the callee did not implement. Solidity does not check this —
`IFoo(addr).bar()` compiles against ANY address — so the mismatch is invisible
until runtime, where it either reverts hard or (worse) is swallowed by a
`try/catch` and silently drops value.

Every one of those defects passed a 95%-line / 90%-branch coverage gate, the
invariant suites, Certora, Lean, Quint and differential replay. They passed
because every test supplied its OWN mock implementing the phantom interface.
Coverage cannot catch this: the lines DO execute — against a fiction.

Known instances this gate reproduces mechanically:
  * RevenueDistributor -> Transmuter  `creditJuniorRevenue` / `creditSeniorRevenue`
  * Vesting            -> Staking     `claimRewards(address)`
  * Vesting            -> Governance  `submitProposalOnBehalf` / `castVoteOnBehalf`

WHAT IT CHECKS
--------------
1. CONFORMANCE. For every interface classified as backed by in-repo contracts,
   every function selector the interface declares must be present in each
   backing contract's compiled ABI. A missing selector fails the build.

2. COMPLETENESS. Every interface declared under contracts/ and used as a CALL
   TARGET TYPE (an `IFoo(x).m()` cast or an `IFoo x` variable/param/return
   declaration) must be classified in the map as either `targets` (backed by
   named in-repo contracts) or `external` (backed by a third-party contract,
   with a stated reason). A NEW unclassified interface fails the build. This is
   what stops the gate from silently rotting as the codebase grows -- the
   failure mode that made the original bugs possible.

3. DIVERGENT DUPLICATES (advisory). Several interface names are declared more
   than once (e.g. `ITransmuterRefill` in both RevenueDistributor.sol and
   IPhaseD.sol). If two declarations of the same name carry different selector
   sets, that is a latent drift hazard and is reported.

4. LOOSE SETTERS (advisory). A setter that takes a bare `address` and casts it
   into an interface-typed state variable bypasses even the weak compile-time
   type check. Reported so the inventory is visible; not fatal, since it is the
   prevailing style here.

USAGE
-----
    forge build                                   # artifacts must be current
    python3 scripts/check-selector-conformance.py

    --json      machine-readable report
    --advisory  also print the advisory sections (3) and (4)
    --update-map-skeleton
                print a candidate map for interfaces that are missing from it,
                resolved by ABI-superset matching. REVIEW BEFORE COMMITTING --
                a wrong mapping makes this gate lie, which is exactly the
                failure it exists to prevent.

Exit codes: 0 = clean, 1 = conformance/classification failure, 2 = tooling
error (stale or missing build artifacts).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONTRACTS = REPO / "contracts"
OUT = REPO / "out"
MAP_PATH = REPO / "scripts" / "selector-conformance.json"

# ---------------------------------------------------------------------------
# Solidity source handling
# ---------------------------------------------------------------------------


def strip_comments_and_strings(src: str) -> str:
    """Blank out comments and string literals, preserving byte offsets and lines.

    Offsets are preserved so that a match index can still be converted to the
    correct 1-based line number in the ORIGINAL file.
    """
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in src[i:j]))
            i = j
        elif c in "\"'":
            quote, j = c, i + 1
            while j < n and src[j] != quote:
                if src[j] == "\\":
                    j += 1
                j += 1
            j = min(j + 1, n)
            out.append("".join(ch if ch == "\n" else " " for ch in src[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def sol_sources():
    for path in sorted(CONTRACTS.rglob("*.sol")):
        yield path, strip_comments_and_strings(path.read_text(encoding="utf-8"))


def line_of(src: str, idx: int) -> int:
    return src.count("\n", 0, idx) + 1


IFACE_DECL = re.compile(r"\binterface\s+(I[A-Za-z0-9_]*)\b")
IFACE_NAME = re.compile(r"\bI[A-Z][A-Za-z0-9_]*")
CONTRACT_DECL = re.compile(r"\b(?:abstract\s+)?contract\s+([A-Za-z0-9_]+)\b")


def find_interface_declarations():
    """name -> list of (relpath, line). One name may be declared several times."""
    decls: dict[str, list[tuple[str, int]]] = {}
    for path, src in sol_sources():
        rel = str(path.relative_to(REPO))
        for m in IFACE_DECL.finditer(src):
            decls.setdefault(m.group(1), []).append((rel, line_of(src, m.start())))
    return decls


def find_inheritance_lists():
    """Interface names that appear in a contract's `is ...` clause."""
    inherited: dict[str, set[str]] = {}
    for _, src in sol_sources():
        for m in CONTRACT_DECL.finditer(src):
            tail = src[m.end() : src.find("{", m.end())] if "{" in src[m.end() :] else ""
            if not tail.lstrip().startswith("is"):
                continue
            for name in IFACE_NAME.findall(tail):
                inherited.setdefault(name, set()).add(m.group(1))
    return inherited


def find_call_target_usages(decls):
    """Interfaces used as a CALL TARGET TYPE.

    Two forms matter, and BOTH are unchecked by the compiler with respect to
    whether the callee actually implements the selector:

      form 1  `IFoo(addr).method(...)`  -- a bare cast, zero checking
      form 2  `IFoo public foo;` + `foo.method(...)` -- the variable's type is
              checked, but the ASSIGNMENT is usually from a bare `address`,
              so the target's identity is still unchecked

    Returns name -> list of (relpath, line, form).
    """
    usages: dict[str, list[tuple[str, int, str]]] = {}
    for path, src in sol_sources():
        rel = str(path.relative_to(REPO))
        # Offsets of this file's own `interface IFoo {` headers, so a
        # declaration is never mistaken for a usage.
        own_decls = {m.start(1) for m in IFACE_DECL.finditer(src)}
        for m in IFACE_NAME.finditer(src):
            name, end = m.group(0), m.end()
            if name not in decls or m.start() in own_decls:
                continue
            if end < len(src) and src[end] == "(":
                # Balanced-paren scan, then require `) . ident (` to confirm a
                # call rather than a plain cast used as an argument.
                depth, j = 0, end
                while j < len(src):
                    if src[j] == "(":
                        depth += 1
                    elif src[j] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    j += 1
                k = j + 1
                while k < len(src) and src[k] in " \t\r\n":
                    k += 1
                if k < len(src) and src[k] == ".":
                    usages.setdefault(name, []).append((rel, line_of(src, m.start()), "cast-call"))
                    continue
            # form 2: `IFoo [public|internal|...] ident`
            rest = src[end : end + 80]
            if re.match(r"\s+(?:public\s+|private\s+|internal\s+|immutable\s+|memory\s+|calldata\s+|storage\s+)*[a-z_][A-Za-z0-9_]*", rest):
                usages.setdefault(name, []).append((rel, line_of(src, m.start()), "typed-var"))
    return usages


LOOSE_SETTER = re.compile(
    r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(I[A-Za-z0-9_]*)\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)\s*;"
)


def find_loose_setters():
    """`someVar = IFoo(someAddressParam);` — an interface-typed slot filled from
    a bare `address`, so nothing is checked at compile time."""
    hits = []
    for path, src in sol_sources():
        rel = str(path.relative_to(REPO))
        for m in LOOSE_SETTER.finditer(src):
            var, iface, arg = m.group(1), m.group(2), m.group(3)
            # `x = IFoo(address(y))` also lands here via the outer form; only
            # report when the argument is a plain identifier (a param or local),
            # which is the loose-`address`-setter shape.
            hits.append((rel, line_of(src, m.start()), var, iface, arg))
    return hits


# ---------------------------------------------------------------------------
# ABI / selector handling
# ---------------------------------------------------------------------------


def canonical_type(component: dict) -> str:
    """ABI type string, expanding tuples — required for a correct selector."""
    t = component["type"]
    if t.startswith("tuple"):
        inner = ",".join(canonical_type(c) for c in component.get("components", []))
        return "(" + inner + ")" + t[len("tuple") :]
    return t


def signature(entry: dict) -> str:
    return entry["name"] + "(" + ",".join(canonical_type(i) for i in entry.get("inputs", [])) + ")"


try:
    from Crypto.Hash import keccak as _keccak  # type: ignore

    def keccak256(data: bytes) -> bytes:
        h = _keccak.new(digest_bits=256)
        h.update(data)
        return h.digest()

except ImportError:  # pragma: no cover - fall back to a local implementation
    _RC = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    _ROT = [
        [0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61],
        [28, 55, 25, 21, 56], [27, 20, 39, 8, 14],
    ]

    def _rotl(x: int, n: int) -> int:
        n %= 64
        return ((x << n) | (x >> (64 - n))) & 0xFFFFFFFFFFFFFFFF

    def _keccak_f(a):
        for rnd in range(24):
            c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
            d = [c[(x - 1) % 5] ^ _rotl(c[(x + 1) % 5], 1) for x in range(5)]
            for x in range(5):
                for y in range(5):
                    a[x][y] ^= d[x]
            b = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    b[y][(2 * x + 3 * y) % 5] = _rotl(a[x][y], _ROT[x][y])
            for x in range(5):
                for y in range(5):
                    a[x][y] = b[x][y] ^ ((~b[(x + 1) % 5][y] & 0xFFFFFFFFFFFFFFFF) & b[(x + 2) % 5][y])
            a[0][0] ^= _RC[rnd]
        return a

    def keccak256(data: bytes) -> bytes:
        rate = 136
        padded = bytearray(data)
        padded.append(0x01)
        while len(padded) % rate != 0:
            padded.append(0x00)
        padded[-1] ^= 0x80
        a = [[0] * 5 for _ in range(5)]
        for off in range(0, len(padded), rate):
            block = padded[off : off + rate]
            for i in range(rate // 8):
                lane = int.from_bytes(block[i * 8 : i * 8 + 8], "little")
                a[i % 5][i // 5] ^= lane
            a = _keccak_f(a)
        out = bytearray()
        for i in range(4):
            out += a[i % 5][i // 5].to_bytes(8, "little")
        return bytes(out[:32])


def selector(sig: str) -> str:
    return "0x" + keccak256(sig.encode()).hex()[:8]


def load_abi(artifact: Path):
    try:
        return json.loads(artifact.read_text(encoding="utf-8")).get("abi", [])
    except (OSError, json.JSONDecodeError) as exc:  # pragma: no cover
        raise SystemExit(f"[selector-conformance] cannot read {artifact}: {exc}")


def abi_selectors(abi):
    """selector -> signature, for every function entry."""
    result = {}
    for entry in abi:
        if entry.get("type") != "function":
            continue
        sig = signature(entry)
        result[selector(sig)] = sig
    return result


def artifact_for(name: str, source_rel: str) -> Path:
    """Foundry writes out/<source basename>/<ContractName>.json."""
    return OUT / Path(source_rel).name / f"{name}.json"


def find_contract_artifact(name: str) -> Path | None:
    """Locate a concrete contract's artifact by name, tolerating the case where
    the contract does not live in a file of the same name."""
    direct = OUT / f"{name}.sol" / f"{name}.json"
    if direct.exists():
        return direct
    for candidate in OUT.glob(f"*/{name}.json"):
        return candidate
    return None


# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", action="store_true", help="machine-readable output")
    ap.add_argument("--advisory", action="store_true", help="also print advisory sections")
    ap.add_argument("--update-map-skeleton", action="store_true", help="print a candidate map for unclassified interfaces")
    ap.add_argument(
        "--source-only",
        action="store_true",
        help="classification check only — no compiled ABIs, no build needed. Runs in ~1s, "
        "so it is safe to call from an edit-time hook. Catches an interface used as a call "
        "target but absent from the map; cannot catch a selector mismatch (that needs the ABI).",
    )
    args = ap.parse_args()

    if not OUT.is_dir() and not args.source_only:
        print("[selector-conformance] out/ not found — run `forge build` first.", file=sys.stderr)
        return 2

    conf_map = json.loads(MAP_PATH.read_text(encoding="utf-8"))
    targets = conf_map.get("targets", {})
    external = conf_map.get("external", {})
    unimplemented = conf_map.get("unimplemented", {})
    # `_README` keys are documentation, not data.
    waivers = {k: v for k, v in conf_map.get("waivers", {}).items() if not k.startswith("_")}

    decls = find_interface_declarations()
    usages = find_call_target_usages(decls)
    inherited = find_inheritance_lists()

    failures = []       # hard: selector declared but not implemented
    unclassified = []   # hard: used interface missing from the map
    divergent = []      # advisory
    waived = []         # accepted-red baseline, reported but not fatal
    resolved = 0

    # --- (1) conformance -----------------------------------------------------
    # Skipped under --source-only: it is the one part that needs compiled ABIs.
    for iface, backing in sorted(targets.items() if not args.source_only else {}.items()):
        if iface not in decls:
            failures.append({
                "kind": "stale-map-entry",
                "interface": iface,
                "detail": f"'{iface}' is in the conformance map but is no longer declared under contracts/",
            })
            continue
        for source_rel, decl_line in decls[iface]:
            art = artifact_for(iface, source_rel)
            if not art.exists():
                print(
                    f"[selector-conformance] missing artifact {art} for {iface} "
                    f"({source_rel}:{decl_line}) — is the build current?",
                    file=sys.stderr,
                )
                return 2
            iface_sels = abi_selectors(load_abi(art))
            for target in backing:
                tart = find_contract_artifact(target)
                if tart is None:
                    print(
                        f"[selector-conformance] no artifact for target contract '{target}' "
                        f"(mapped from {iface}) — is the build current?",
                        file=sys.stderr,
                    )
                    return 2
                target_sels = abi_selectors(load_abi(tart))
                for sel, sig in sorted(iface_sels.items(), key=lambda kv: kv[1]):
                    resolved += 1
                    if sel in target_sels:
                        continue
                    near = sorted(s for s in target_sels.values() if s.split("(")[0] == sig.split("(")[0])
                    key = f"{iface}.{sig}"
                    if key in waivers:
                        waived.append({
                            "interface": iface,
                            "signature": sig,
                            "target": target,
                            "target_has_same_name": near,
                            "reason": waivers[key],
                            "call_sites": [f"{f}:{l} ({form})" for f, l, form in usages.get(iface, [])],
                        })
                        continue
                    failures.append({
                        "kind": "missing-selector",
                        "interface": iface,
                        "declared_at": f"{source_rel}:{decl_line}",
                        "signature": sig,
                        "selector": sel,
                        "target": target,
                        "target_has_same_name": near,
                        "call_sites": [f"{f}:{l} ({form})" for f, l, form in usages.get(iface, [])],
                    })

    # --- (2) completeness ----------------------------------------------------
    for iface, sites in sorted(usages.items()):
        if iface in targets or iface in external or iface in unimplemented:
            continue
        # NOTE: an interface that some contract explicitly inherits is NOT
        # exempt. `contract Transmuter is ITransmuterRefill` proves Transmuter
        # implements it; it says nothing about whether the address actually
        # WIRED at the call site is a Transmuter. That wiring question is the
        # whole point of the map, so inheritance buys no exemption here.
        unclassified.append({
            "kind": "unclassified-interface",
            "interface": iface,
            "declared_at": [f"{f}:{l}" for f, l in decls[iface]],
            "implemented_via_inheritance_by": sorted(inherited.get(iface, [])),
            "used_at": [f"{f}:{l} ({form})" for f, l, form in sites[:6]],
        })

    # --- (3) divergent duplicate declarations (advisory) ---------------------
    for iface, places in sorted(decls.items() if not args.source_only else {}.items()):
        if len(places) < 2:
            continue
        shapes = {}
        for source_rel, line in places:
            art = artifact_for(iface, source_rel)
            if art.exists():
                shapes[f"{source_rel}:{line}"] = frozenset(abi_selectors(load_abi(art)))
        if len(set(shapes.values())) > 1:
            divergent.append({"interface": iface, "declarations": {k: sorted(v) for k, v in shapes.items()}})

    if args.update_map_skeleton:
        return emit_skeleton(unclassified, decls)

    report = {
        "checked_selectors": resolved,
        "mapped_interfaces": len(targets),
        "external_interfaces": len(external),
        "failures": failures,
        "waived": waived,
        "unclassified": unclassified,
        "divergent_duplicates": divergent,
    }

    if args.json:
        print(json.dumps(report, indent=2))
        return 1 if (failures or unclassified) else 0

    if args.source_only:
        # Terse output: this runs from an edit-time hook, where a wall of text
        # is worse than no text. Silence on success.
        if not unclassified:
            return 0
        print("[selector-conformance] unclassified interface(s) used as a call target:")
        for u in unclassified:
            print(f"  {u['interface']}  (declared {', '.join(u['declared_at'])})")
            for site in u["used_at"][:2]:
                print(f"      used at {site}")
        print("  -> classify each in scripts/selector-conformance.json under `targets`")
        print("     (naming the in-repo contract that must implement it) or `external`.")
        print("     An unclassified interface is how the RevenueDistributor/Vesting/")
        print("     PointsSystem phantom-selector defects hid from every test.")
        return 1

    print("=" * 78)
    print("INTERFACE SELECTOR-CONFORMANCE GATE")
    print("=" * 78)
    print(f"  interfaces mapped to in-repo contracts : {len(targets)}")
    print(f"  interfaces classified external         : {len(external)}")
    print(f"  interfaces with no implementer yet     : {len(unimplemented)}")
    print(f"  selector checks performed              : {resolved}")
    print(f"  accepted-red baseline (waived)         : {len(waived)}")
    print()

    if waived:
        print("-" * 78)
        print(f"BASELINE — {len(waived)} known selector mismatch(es), waived")
        print("-" * 78)
        print("  Recorded in scripts/selector-conformance.json under `waivers`.")
        print("  These do NOT fail the build; anything NEW does. Delete a waiver to")
        print("  close its defect.")
        for w in waived:
            print(f"\n  - {w['interface']}.{w['signature']}  ->  {w['target']}")
            if w["target_has_same_name"]:
                print(f"      target actually has : {', '.join(w['target_has_same_name'])}")
            else:
                print("      target actually has : NOTHING BY THAT NAME")
            for site in w["call_sites"][:3]:
                print(f"      called at           : {site}")
            print(f"      {w['reason']}")
        print()

    if unimplemented:
        print("-" * 78)
        print(f"LATENT — {len(unimplemented)} interface(s) with no implementer anywhere")
        print("-" * 78)
        for iface, reason in sorted(unimplemented.items()):
            print(f"\n  - {iface}")
            print(f"      {reason}")
        print()

    if failures:
        print("-" * 78)
        print(f"FAIL — {len(failures)} declared-but-unimplemented selector(s)")
        print("-" * 78)
        for f in failures:
            if f["kind"] == "stale-map-entry":
                print(f"\n  ! {f['interface']}: {f['detail']}")
                continue
            print(f"\n  ! {f['interface']}.{f['signature']}  [{f['selector']}]")
            print(f"      declared at : {f['declared_at']}")
            print(f"      target      : {f['target']}  — DOES NOT IMPLEMENT THIS SELECTOR")
            if f["target_has_same_name"]:
                print(f"      but target has : {', '.join(f['target_has_same_name'])}   <-- signature drift")
            for site in f["call_sites"][:5]:
                print(f"      called at   : {site}")
        print()

    if unclassified:
        print("-" * 78)
        print(f"FAIL — {len(unclassified)} interface(s) used as a call target but not classified")
        print("-" * 78)
        print("  Add each to scripts/selector-conformance.json under `targets`")
        print("  (naming the in-repo contract(s) that must implement it) or under")
        print("  `external` (with a reason). This is deliberate friction: an")
        print("  unclassified interface is exactly how the original defects hid.")
        for u in unclassified:
            print(f"\n  ? {u['interface']}   declared {', '.join(u['declared_at'])}")
            for site in u["used_at"]:
                print(f"      used at : {site}")
        print()

    if args.advisory:
        print("-" * 78)
        print(f"ADVISORY — {len(divergent)} interface name(s) declared twice with different shapes")
        print("-" * 78)
        for d in divergent:
            print(f"\n  ~ {d['interface']}")
            for where, sels in d["declarations"].items():
                print(f"      {where}: {len(sels)} selector(s)")
        loose = find_loose_setters()
        print()
        print("-" * 78)
        print(f"ADVISORY — {len(loose)} loose `address`-typed assignment(s) into interface-typed slots")
        print("-" * 78)
        print("  These bypass compile-time checking entirely: the setter accepts any")
        print("  address and the cast asserts nothing. Covered by the conformance")
        print("  check above only where the interface is mapped.")
        for rel, line, var, iface, arg in loose:
            print(f"    {rel}:{line}  {var} = {iface}({arg})")
        print()

    if failures or unclassified:
        print("=" * 78)
        print("RESULT: FAIL")
        print("=" * 78)
        return 1

    print("=" * 78)
    print("RESULT: PASS — every mapped interface selector exists on its target(s).")
    print("=" * 78)
    return 0


def emit_skeleton(unclassified, decls) -> int:
    """Resolve unclassified interfaces to candidate targets by ABI-superset match."""
    concrete = {}
    for artifact in OUT.glob("*/*.json"):
        try:
            data = json.loads(artifact.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        if len((data.get("bytecode") or {}).get("object", "")) <= 2:
            continue
        target = ((data.get("metadata") or {}).get("settings") or {}).get("compilationTarget") or {}
        src = next(iter(target), None)
        if not src or not src.startswith("contracts/") or "/invariants/" in src:
            continue
        concrete[artifact.stem] = abi_selectors(data.get("abi", []))

    print("  // candidate mappings — REVIEW EACH, a wrong entry makes the gate lie")
    for u in unclassified:
        iface = u["interface"]
        source_rel = decls[iface][0][0]
        art = artifact_for(iface, source_rel)
        if not art.exists():
            print(f'  "{iface}": [],  // no artifact')
            continue
        sels = set(abi_selectors(load_abi(art)))
        scored = sorted(
            ((len(sels & set(v)) / max(len(sels), 1), k) for k, v in concrete.items()),
            reverse=True,
        )[:3]
        best = ", ".join(f"{k} {int(s * 100)}%" for s, k in scored)
        exact = [k for s, k in scored if s == 1.0]
        print(f'  "{iface}": {json.dumps(exact)},  // best: {best}')
    return 0


if __name__ == "__main__":
    sys.exit(main())
