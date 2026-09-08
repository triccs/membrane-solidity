#!/usr/bin/env python3
"""Guard against silent drift between PocketGP.sol and the demo's JS mirror.

demo/net-local.js hand-mirrors the game constants so the no-chain demo behaves
identically to the on-chain build. Nothing enforces that by construction, so
this compares the two and fails loudly when they diverge.

    python3 scripts/check-demo-parity.py            # check
    python3 scripts/check-demo-parity.py --self-test # prove the check can fail
"""
import re
import sys
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOL = ROOT / "src" / "PocketGP.sol"
JS = ROOT / "demo" / "net-local.js"


def nums(text):
    """All integer literals in a snippet, underscores stripped."""
    return [int(n.replace("_", "")) for n in re.findall(r"\d[\d_]*", text)]


def sol_array(src, name):
    m = re.search(rf"{name}\s*=\s*\[([^\]]*)\]", src)
    if not m:
        return None
    body = m.group(1)
    # `60 minutes` / `25 minutes` -> seconds
    body = re.sub(r"(\d+)\s*minutes", lambda x: str(int(x.group(1)) * 60), body)
    body = re.sub(r"uint\d*\(", "", body)
    return nums(body)


def js_array(src, name):
    m = re.search(rf"{name}\s*=\s*\[([^\]]*)\]", src)
    if not m:
        return None
    body = m.group(1)
    body = re.sub(r"(\d+)\s*\*\s*60", lambda x: str(int(x.group(1)) * 60), body)
    return nums(body)


# (solidity name, js name) pairs that must agree elementwise
PAIRS = [
    ("SATIATION", "SATIATION"),
    ("SNACK_PRICE", "SNACK_PRICE"),
    ("SNACK_UPG_COST", "SNACK_UPG_COST"),
    ("FOCUS_MULT_PCT", "FOCUS_MULT_PCT"),
    ("FOCUS_COST", "FOCUS_COST"),
    ("ALPHA_PPM", "ALPHA_PPM"),
    ("TUTOR_COST", "TUTOR_COST"),
]
SCALARS = [
    # START_BYTES was removed from PocketGP (owner ruling: hatch grant = arb
    # vector); no scalar to compare anymore.
    ("PAINT_PRICE", "PAINT_PRICE"),
    ("NUM_PAINTS", "NUM_PAINTS"),
]


def scalar(src, name):
    m = re.search(rf"{name}\s*=\s*(\d[\d_]*)", src)
    return int(m.group(1).replace("_", "")) if m else None


def check(sol_src, js_src):
    bad = []
    for s_name, j_name in PAIRS:
        a, b = sol_array(sol_src, s_name), js_array(js_src, j_name)
        if a is None:
            bad.append(f"{s_name}: not found in PocketGP.sol")
        elif b is None:
            bad.append(f"{j_name}: not found in net-local.js")
        elif a != b:
            bad.append(f"{s_name}: sol {a} != js {b}")
    for s_name, j_name in SCALARS:
        a, b = scalar(sol_src, s_name), scalar(js_src, j_name)
        if a != b:
            bad.append(f"{s_name}: sol {a} != js {b}")
    return bad


def main():
    sol_src, js_src = SOL.read_text(), JS.read_text()

    if "--self-test" in sys.argv:
        # the gate must be able to go red, or it is decoration
        broken = js_src.replace("SNACK_PRICE = [10, 15, 25]", "SNACK_PRICE = [10, 15, 99]")
        assert broken != js_src, "self-test fixture did not apply"
        if not check(sol_src, broken):
            print("SELF-TEST FAILED: mutated constant was not detected")
            return 1
        print("self-test ok: an injected mismatch is detected")

    bad = check(sol_src, js_src)
    if bad:
        print("DEMO PARITY DRIFT — demo/net-local.js disagrees with PocketGP.sol:")
        for b in bad:
            print("  -", b)
        return 1
    print(f"demo parity ok ({len(PAIRS) + len(SCALARS)} constants match)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
