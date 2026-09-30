#!/usr/bin/env python3
"""Analyze test/DailyDifficultySim.t.sol stage-2 logs (research/dailies-difficulty.md).

usage: dailies-analyze.py <race.log> [...]
Per world and arm class: solo rate S (finish / >=1 event), base-in-h2h B,
ghost-beat G, mean solo steps (racing) or events; W5/W6 mirror pairs.
"""
import math
import re
import sys
from collections import defaultdict

ghost = {}
S, G, P, raise_, F, T = {}, {}, [], {}, {}, {}
EV = {"W5", "W6"}


def hx(s):
    return bytes.fromhex(s[2:] if s.startswith("0x") else s)


for path in sys.argv[1:]:
    for line in open(path):
        line = line.strip()
        parts = line.split("|")
        if line.startswith("GHOST|"):
            ghost[parts[1]] = parts[2]
        elif line.startswith("S|"):
            S[(parts[1], parts[2])] = hx(parts[3])
        elif line.startswith("G|"):
            G[(parts[1], parts[2])] = hx(parts[3])
        elif line.startswith("F|"):
            F[(parts[1], parts[2])] = hx(parts[3])
        elif line.startswith("T|"):
            b = hx(parts[3])
            T[(parts[1], parts[2])] = [b[i] << 8 | b[i + 1] for i in range(0, len(b), 2)]
        elif line.startswith("P|"):
            P.append((parts[1], parts[2], parts[3], hx(parts[4])))


def klass(w, tag):
    w = w[:2]
    if tag.startswith("BLANK"):
        return "BLANK"
    if tag.startswith("TAB."):
        return "TAB." + tag.split(".")[1]
    tw, k = tag.split(".")[0], tag.split(".")[1]
    if tw != w:
        return "OFF(" + tw + " " + k + ")"
    return k


def ok(w, v):
    return v >= 1 if w[:2] in EV else v != 255


def z2(a, n1, b, n2):
    if n1 == 0 or n2 == 0:
        return float("nan")
    p = (a + b) / (n1 + n2)
    se = math.sqrt(p * (1 - p) * (1 / n1 + 1 / n2)) if 0 < p < 1 else 0
    return (a / n1 - b / n2) / se if se else float("nan")


spec = {}
for path in sys.argv[1:]:
    for line in open(path):
        if line.strip().startswith("SPEC|"):
            _, lbl, sv = line.strip().split("|")
            spec[lbl] = sv

for w in sorted({k[0] for k in S}):
    print(f"== {w}  ghost = {ghost.get(w)}  spec = {spec.get(w, 'registered')}")
    evw = w.split("#")[0].split("@")[0] in EV
    agg = defaultdict(lambda: [0, 0, 0, 0, 0, 0, 0])  # n, S, B, G, stepsum, fins, buds
    byline = defaultdict(lambda: [0, 0, 0, 0])
    for (ww, tag), s in S.items():
        if ww != w or tag == ghost.get(w):
            continue
        g = G[(ww, tag)]
        k = klass(w, tag)
        a = agg[k]
        a[6] += 1
        for d in range(len(s)):
            a[0] += 1
            if ok(w, s[d]):
                a[1] += 1
                a[4] += s[d] if not evw else 0
                a[5] += 1
            if evw:
                a[4] += s[d]
            if ok(w, g[d * 4]):
                a[2] += 1
            a[3] += g[d * 4 + 2]
        if k == "CERT" or k == "UNTR":
            line = tag.split(".")[2]
            b = byline[(k, line)]
            b[0] += len(s)
            b[1] += sum(ok(w, x) for x in s)
            b[2] += sum(g[d * 4 + 2] for d in range(len(s)))
            b[3] += 1
    print(f"  {'arm':22s} buds  races   S%    B%    G%   {'meanSteps' if not evw else 'meanEv'}")
    for k, a in sorted(agg.items()):
        n = a[0]
        m = (a[4] / a[5] if a[5] else float('nan')) if not evw else a[4] / n
        print(f"  {k:22s} {a[6]:4d} {n:6d} {100*a[1]/n:5.1f} {100*a[2]/n:5.1f} {100*a[3]/n:5.1f}   {m:6.1f}")
    for (k, line), b in sorted(byline.items()):
        print(f"    {k}.{line:9s} buds {b[3]} S {100*b[1]/b[0]:5.1f}  G {100*b[2]/b[0]:5.1f}")
    c, u = agg.get("CERT"), agg.get("UNTR")
    if c and u:
        print(f"  z(CERT vs UNTR): S {z2(c[1], c[0], u[1], u[0]):.2f}  G {z2(c[3], c[0], u[3], u[0]):.2f}")
    # per-day ghost result (is the ghost itself finishing?)
    gs = [G[k] for k in G if k[0] == w]
    if gs:
        nd = len(gs[0]) // 4
        gf = sum(ok(w, g[d * 4 + 1]) for g in gs for d in range(nd))
        print(f"  ghost achieves its objective in {100*gf/(len(gs)*nd):.1f}% of h2h races")

if F:
    print("== solo on the trial track (fairness arena), mean events per race")
    fk = defaultdict(list)
    for (w, tag), v in F.items():
        fk[(w, klass(w, tag))].append(sum(v) / len(v))
    for (w, k), v in sorted(fk.items()):
        print(f"  {w} {k:10s} buds {len(v)}  mean {sum(v)/len(v):5.2f}  per-bud {' '.join(f'{x:.2f}' for x in sorted(v))}")

if P:
    print("== mirror pairs (car0 vs car1, shared items/plots)")
    pp = defaultdict(lambda: [0, 0, 0, 0, 0, 0, 0])  # races, car0 more, car1 more, ties, decided&pk-major-agrees, decided, car0 BEAT (DailyRaceLib.score, incl. the delivery done-first tie-break)
    for w, a, b, g in P:
        ka, kb = klass(w, a), klass(w, b)
        if b == a + ".twin" or a == b + ".twin":
            ka, kb = "SELF", "SELF"
        key = (w, ka, kb)
        nd = len(g) // 4
        for d in range(nd):
            m, o, beat, pk = g[d * 4], g[d * 4 + 1], g[d * 4 + 2], g[d * 4 + 3]
            x = pp[key]
            x[0] += 1
            x[6] += beat
            if m > o:
                x[1] += 1
            elif o > m:
                x[2] += 1
            else:
                x[3] += 1
            if m != o:
                x[5] += 1
                p0, p1 = pk >> 4, pk & 15
                if w[:2] == "W5":
                    if (p0 > p1) == (m > o) and p0 != p1:
                        x[4] += 1
    # does the stronger bud (higher solo mean on the trial arena) win?
    sw = defaultdict(lambda: [0, 0])
    for w, a, b, g in P:
        fa, fb = F.get((w[:2], a)), F.get((w[:2], b))
        if fa is None or fb is None:
            continue
        ma, mb = sum(fa) / len(fa), sum(fb) / len(fb)
        if abs(ma - mb) < 0.25:
            continue
        nd = len(g) // 4
        for d in range(nd):
            m, o = g[d * 4], g[d * 4 + 1]
            if m == o:
                continue
            sw[w][1] += 1
            if (m > o) == (ma > mb):
                sw[w][0] += 1
    for w, (a, n) in sorted(sw.items()):
        print(f"  {w}: stronger-by-solo bud (gap >= 0.25 ev/race) wins {a}/{n} decided races = {100*a/max(n,1):.1f}%")
    for (w, ka, kb), x in sorted(pp.items()):
        extra = f"  pickup-majority==winner {x[4]}/{x[5]}" if w.startswith("W5") else ""
        print(f"  {w} {ka:>6s}(car0) vs {kb:<6s}: n {x[0]:3d}  car0 more {100*x[1]/x[0]:5.1f}%  car1 more {100*x[2]/x[0]:5.1f}%  ties {100*x[3]/x[0]:5.1f}%  car0 BEATS {100*x[6]/x[0]:5.1f}%{extra}")

if T:
    # #32 grind: per arm, the meanX10 distribution over the rotating-seed Trials
    # (EVENT_COUNT: higher is better, pass iff meanX10 >= bar)
    print("== #32 trial grind (meanX10 per attempt; pass counts at candidate bars)")
    bars = [int(b) for b in (sys.argv[0] and __import__("os").environ.get("DD_BARS", "12,16,20,24,28,32,36")).split(",")]
    for (w, tag), v in sorted(T.items()):
        s = sorted(v)
        med = s[len(s) // 2]
        passes = " ".join(f"{b}:{sum(x >= b for x in v):2d}" for b in bars)
        print(f"  {w} {tag:34s} min {s[0]:3d} med {med:3d} max {s[-1]:3d} mean {sum(v)/len(v):5.1f}  pass@ {passes}")
