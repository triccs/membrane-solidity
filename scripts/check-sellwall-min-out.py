#!/usr/bin/env python3
"""Sell-wall min-out gate — no non-liquidation caller sells with minCdtOut = 0.

WHY THIS EXISTS (board Q26-V1, 2026-10-28)
------------------------------------------
`UniswapV3SellWallRouter` floors every sale at `1 - maxSlippage` of oracle
value, and `maxSlippage` defaults to 90% ON PURPOSE: the liquidation sell wall
must never be blocked (owner ruling 2026-10-28). That floor is therefore only
10% of oracle value. `DeploymentVaultBase.compoundRewards` — a permissionless
crank — sold rewards with `minCdtOut = 0`, so any caller could sandwich the
sale (financed with a 0-fee flash loan) down to ~10% of oracle value. The
router's NatSpec claimed "no sandwich vector"; the suite was green because no
test reached the sale branch.

THE CLASS: a caller of `sellToCdt` / `sellToCdtFrom` that is NOT the
liquidation sell wall passes a literal `0` as `minCdtOut`, leaning on the
router's wide floor. Every such caller must compute its own floor (e.g. the
router's `expectedCdtFor` less a small bps tolerance).

WHAT IT CHECKS (source only, no build)
--------------------------------------
Every call `X.sellToCdt(a, b, c)` / `X.sellToCdtFrom(a, b, c)` under
contracts/ whose third argument is the literal `0` FAILS, unless the file is
in ALLOWED (the liquidation sell wall). Comments are stripped first.

USAGE
-----
    python3 scripts/check-sellwall-min-out.py             # gate
    python3 scripts/check-sellwall-min-out.py --self-test # proves it trips
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# Liquidation sell wall: wide slippage is the design (owner ruling 2026-10-28).
ALLOWED = {"contracts/Cdp.sol"}

CALL = re.compile(r"\.\s*(sellToCdt|sellToCdtFrom)\s*\(")


def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


def split_args(src, start):
    """Args of the call whose '(' is at src[start-1]; returns (args, end)."""
    depth, cur, args, i = 1, [], [], start
    while i < len(src) and depth:
        c = src[i]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                break
        if c == "," and depth == 1:
            args.append("".join(cur).strip())
            cur = []
        else:
            cur.append(c)
        i += 1
    args.append("".join(cur).strip())
    return args, i


def violations(rel, src):
    if rel in ALLOWED:
        return []
    src = strip_comments(src)
    out = []
    for m in CALL.finditer(src):
        args, _ = split_args(src, m.end())
        if len(args) == 3 and args[2] == "0":
            line = src.count("\n", 0, m.start()) + 1
            out.append(f"{rel}:{line}: {m.group(1)}(..., minCdtOut = 0)")
    return out


def run():
    bad = []
    for p in sorted((ROOT / "contracts").rglob("*.sol")):
        rel = p.relative_to(ROOT).as_posix()
        bad += violations(rel, p.read_text())
    if bad:
        print("SELL-WALL MIN-OUT GATE: FAIL")
        print("A non-liquidation caller sells with minCdtOut = 0, leaning on the")
        print("router's 90%-loose sell-wall floor (board Q26-V1). Compute a floor")
        print("from `expectedCdtFor` less a small bps tolerance instead.")
        for b in bad:
            print("  " + b)
        return 1
    print("SELL-WALL MIN-OUT GATE: PASS (only the liquidation sell wall passes minCdtOut = 0)")
    return 0


def self_test():
    # The pre-fix Q26-V1 shape must trip.
    q26 = "try sellWallRouter.sellToCdt(tokens[i], amounts[i], 0) returns (uint256 o) {}"
    assert violations("contracts/vaults/DeploymentVaultBase.sol", q26), "Q26-V1 shape not caught"
    assert violations("contracts/X.sol", "r.sellToCdtFrom(t, f(a, b), 0);"), "nested args"
    assert violations("contracts/X.sol", "r.sellToCdtFrom(\n t,\n a,\n 0\n);"), "multi-line"
    # A computed floor, a comment, and the allowlisted sell wall must pass.
    assert not violations("contracts/X.sol", "r.sellToCdtFrom(t, a, minOut);")
    assert not violations("contracts/X.sol", "// r.sellToCdt(t, a, 0);")
    assert not violations("contracts/X.sol", "r.sellToCdt(t, a, 10);")
    assert not violations("contracts/Cdp.sol", "ISellWallRouter(router).sellToCdt(address(token), amt, 0);")
    print("SELL-WALL MIN-OUT GATE self-test: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if "--self-test" in sys.argv else run())
