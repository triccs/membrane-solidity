#!/usr/bin/env python3
"""Share-mint-site gate — no tranche share is credited outside the priced mint.

WHY THIS EXISTS (board R40, "zombie senior shares", fixed 2026-10-13)
--------------------------------------------------------------------
`Transmuter.requestTrancheUpdate` used to credit tranche shares BY COUNT:

    userTranches[user][a][j] += addAmounts[i];
    ts.vault_token_supply    += addAmounts[i];      // no total_staked moved

Into an empty or wiped senior tranche the rate check returned early, and the
next `enterVault` minted 1:1 into the planted supply: 1 CDT of cheap junior
shares took 998 CDT of a 1,000 CDT deposit. A second mint site, `_creditTranche`,
had the sibling defect: at `total_staked == 0` it minted 1:1 and ignored the
existing supply, so wiped shares claimed the next deposit.

THE CLASS: a share is created somewhere other than the ONE function that prices
it against `total_staked` (+ tithe D) and refuses an undefined price. Every
test can stay green — the lines execute, and the rate check returns early on
exactly the states that leak.

WHAT IT CHECKS (source only, no build)
--------------------------------------
1. Every INCREASE of `vault_token_supply` (`+=`, or `= x + ...`) in
   contracts/Transmuter.sol lies inside `_creditTranche`.
2. Every `userTranches[...] +=` lies inside `_creditTranche` or
   `transferDepositOwnership` (a transfer: the paired `-=` is on the sender).
3. `_creditTranche` still carries the R40 guards: the `TrancheWiped` revert
   (no mint at a wiped / dust price), the `ZeroSharesMinted` revert, and the
   orphan-stake sweep `_poolOrphanStake` (no mint takes stake that no share
   owns — R40 review F1).
4. `_creditYield` still pools yield into a share-less tranche
   (`vault_token_supply == 0` -> `_poolOrphanStake`, R40 review F1/F1b):
   orphan stake is the mirror image of a zombie share — booked, the next mint
   or tranche move captures it whole; refused, the RevenueDistributor holds it
   until a 1-wei holder flushes it to themselves.
5. `_poolOrphanStake` still sends that stake to `undistributedFees`.

USAGE
-----
    python3 scripts/check-share-mint-sites.py              # gate
    python3 scripts/check-share-mint-sites.py --self-test  # the detector trips
                                                           # on the R40 shape

Exit codes: 0 = clean, 1 = violation, 2 = tooling error.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGET = ROOT / "contracts" / "Transmuter.sol"

MINT_FN = "_creditTranche"
USER_CREDIT_OK = {MINT_FN, "transferDepositOwnership"}
POOL_FN = "_poolOrphanStake"
REQUIRED_GUARDS = {
    MINT_FN: ("TrancheWiped", "ZeroSharesMinted", POOL_FN),
    "_creditYield": ("vault_token_supply == 0", POOL_FN),
    POOL_FN: ("undistributedFees",),
}

FN_RE = re.compile(r"^\s*function\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", re.M)
SUPPLY_UP_RE = re.compile(
    r"vault_token_supply\s*\+=|vault_token_supply\s*=\s*[^;]*\+", re.M
)
USER_UP_RE = re.compile(r"userTranches\s*\[[^;]*\]\s*\+=", re.M)

# The R40 shape, verbatim from the legacy add leg. --self-test must flag it.
LEGACY_R40 = """
contract T {
    function _creditTranche(address u, bytes32 a, bool j, uint256 amount) internal {
        uint256 newShares;
        if (ts.vault_token_supply == 0 || ts.total_staked == 0) newShares = amount;
        ts.vault_token_supply += newShares;
        userTranches[u][a][j] += newShares;
    }
    function _creditYield(bytes32 a, bool j, uint256 amount) internal {
        ts.total_staked += amount;
    }
    function requestTrancheUpdate(address user, bytes32[] calldata addAssets) external {
        for (uint256 i = 0; i < addAssets.length; i++) {
            userTranches[user][addAssets[i]][addJunior[i]] += addAmounts[i];
            ts.vault_token_supply += addAmounts[i];
        }
    }
}
"""


def _strip_comments(src: str) -> str:
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


def _functions(src: str) -> list[tuple[str, int, int]]:
    """(name, body_start, body_end) for every function with a body."""
    out = []
    for m in FN_RE.finditer(src):
        brace = src.find("{", m.end())
        semi = src.find(";", m.end())
        if brace == -1 or (semi != -1 and semi < brace):
            continue  # declaration only (interface)
        depth = 0
        i = brace
        while i < len(src):
            c = src[i]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), brace, i))
                    break
            i += 1
    return out


def _owner(funcs, pos: int) -> str:
    best = "<contract scope>"
    best_start = -1
    for name, a, b in funcs:
        if a <= pos <= b and a > best_start:
            best, best_start = name, a
    return best


def check(src: str) -> list[str]:
    clean = _strip_comments(src)
    funcs = _functions(clean)
    errs = []
    line = lambda p: clean.count("\n", 0, p) + 1  # noqa: E731
    for m in SUPPLY_UP_RE.finditer(clean):
        fn = _owner(funcs, m.start())
        if fn != MINT_FN:
            errs.append(f"line {line(m.start())}: share supply increased in `{fn}` — mint only via `{MINT_FN}`")
    for m in USER_UP_RE.finditer(clean):
        fn = _owner(funcs, m.start())
        if fn not in USER_CREDIT_OK:
            errs.append(f"line {line(m.start())}: user shares credited in `{fn}` — mint only via `{MINT_FN}`")
    for fn, guards in REQUIRED_GUARDS.items():
        bodies = [clean[a:b] for name, a, b in funcs if name == fn]
        if not bodies:
            errs.append(f"`{fn}` not found — the guarded R40 path is gone")
            continue
        for g in guards:
            if not any(g in body for body in bodies):
                errs.append(f"`{fn}` lost its `{g}` guard (R40)")
    return errs


def main(argv: list[str]) -> int:
    if "--self-test" in argv:
        errs = check(LEGACY_R40)
        want = (
            "requestTrancheUpdate",
            "`_creditTranche` lost its `TrancheWiped`",
            "`_creditTranche` lost its `ZeroSharesMinted`",
            "`_creditTranche` lost its `_poolOrphanStake`",
            "`_creditYield` lost its `_poolOrphanStake`",
            "`_poolOrphanStake` not found",
        )
        missing = [w for w in want if not any(w in e for e in errs)]
        if missing:
            print(f"SELF-TEST FAIL: detector missed {missing} on the R40 shape; got {errs}")
            return 1
        if check(TARGET.read_text()):
            print("SELF-TEST NOTE: the live tree is red; run without --self-test for details")
        print(f"SELF-TEST PASS: the R40 shape trips {len(errs)} finding(s)")
        return 0
    try:
        src = TARGET.read_text()
    except OSError as e:
        print(f"check-share-mint-sites: cannot read {TARGET}: {e}")
        return 2
    errs = check(src)
    if errs:
        print("SHARE-MINT-SITE GATE: FAIL")
        for e in errs:
            print("  " + e)
        return 1
    print("SHARE-MINT-SITE GATE: PASS (single priced mint `_creditTranche`, R40 + F1/F1b guards present)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
