#!/usr/bin/env python3
"""Render the per-contract slot tables (markdown) from a rollup TSV."""
import os
import sys
from collections import OrderedDict

RES = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "results")

ORDER = [
    "cdp",
    "engine",
    "liqQueue",
    "escrow",
    "debt",
    "weth",
    "cdt",
    "collateral",
    "lqRegistry",
    "systemDiscounts",
    "disco",
    "transmuter",
    "oracle",
]


def render(scen, out):
    rows = []
    with open(os.path.join(RES, "slots-%s.rollup.tsv" % scen)) as fh:
        hdr = fh.readline()
        for line in fh:
            f = line.rstrip("\n").split("\t")
            rows.append(
                dict(
                    label=f[0],
                    var=f[1],
                    slot=f[2],
                    coldR=int(f[3]),
                    warmR=int(f[4]),
                    w0x=int(f[5]),
                    wxy=int(f[6]),
                    wx0=int(f[7]),
                    noop=int(f[8]),
                    gas=int(f[9]),
                    ref=int(f[10]),
                )
            )
    by = OrderedDict()
    for r in rows:
        by.setdefault(r["label"], []).append(r)

    lines = []
    for label in ORDER + [k for k in by if k not in ORDER]:
        rs = by.get(label)
        if not rs:
            continue
        g = sum(r["gas"] for r in rs)
        rf = sum(r["ref"] for r in rs)
        lines.append(
            "\n#### `%s` — %d slots, %s gross / **%s net** storage gas (refund %s)\n"
            % (label, len(rs), f"{g:,}", f"{g-rf:,}", f"{rf:,}")
        )
        lines.append("| variable / field | slot | coldR | warmR | writes | gas | net |")
        lines.append("|---|---|--:|--:|---|--:|--:|")
        for r in sorted(rs, key=lambda x: -x["gas"]):
            wc = []
            if r["w0x"]:
                wc.append("%d×0→x" % r["w0x"])
            if r["wxy"]:
                wc.append("%d×x→y" % r["wxy"])
            if r["wx0"]:
                wc.append("%d×x→0" % r["wx0"])
            if r["noop"]:
                wc.append("**%d×no-op**" % r["noop"])
            lines.append(
                "| `%s` | `%s…%s` | %d | %d | %s | %s | %s |"
                % (
                    r["var"],
                    r["slot"][:8],
                    r["slot"][-4:],
                    r["coldR"],
                    r["warmR"],
                    ", ".join(wc) or "—",
                    f"{r['gas']:,}",
                    f"{r['gas']-r['ref']:,}",
                )
            )
    open(out, "w").write("\n".join(lines) + "\n")
    print("wrote", out, len(rows), "rows")


if __name__ == "__main__":
    for s in sys.argv[1:]:
        render(s, os.path.join(RES, "_tables-%s.md" % s))
