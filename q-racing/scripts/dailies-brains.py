#!/usr/bin/env python3
"""Stage-1 log -> stage-2 brains json for test/DailyDifficultySim.t.sol.

usage: dailies-brains.py <raise.log> [<raise.log> ...] > cache/dd-brains.json

Reads "BRAIN|<tag>|<kind>|<w0>,..." and "RAISE|<tag>|cert|..." lines and emits
{"brains": {tag: {kind, words}}, "arms": {W1..W6: [tags]},
 "ghostCands": {W1..W6: [tags]}, "pairs": {W5, W6: [a, b, a, b, ...]}}
(research/dailies-difficulty.md).
"""
import json
import re
import sys

brains = {}
for path in sys.argv[1:]:
    for line in open(path):
        line = line.strip()
        if line.startswith("BRAIN|"):
            _, tag, kind, words = line.split("|", 3)
            brains[tag] = {"kind": int(kind), "words": words.split(",")}


def tags(prefix):
    return sorted(t for t in brains if t.startswith(prefix))


def arms_for(w):
    own = [f"W{w}.CERT.", f"W{w}.UNTR.", f"W{w}.FAIL.", f"W{w}.OVER."]
    off = {1: ["W2.CERT."], 2: ["W1.CERT."], 3: ["W1.CERT.", "W2.CERT."],
           4: ["W1.CERT.", "W2.CERT."], 5: ["W6.CERT.", "W1.CERT."],
           6: ["W5.CERT.", "W1.CERT."]}[w]
    out = []
    for p in own + off:
        out += tags(p)
    out += [f"BLANK.{k}" for k in range(4)]
    return out


arms = {f"W{w}": arms_for(w) for w in range(1, 7)}
# a world no NN bud certifies (W5 on the current product path) falls back to its
# trained-but-uncertified buds (FLAGGED in the memo)
cands = {f"W{w}": tags(f"W{w}.CERT.") or tags(f"W{w}.FAIL.") for w in (1, 2, 5, 6)}
cands["W3"] = tags("W3.CERT.") or tags("W1.CERT.") + tags("W2.CERT.")
cands["W4"] = tags("W4.CERT.") or tags("W1.CERT.") + tags("W2.CERT.")
pairs = {}
for w in (5, 6):
    c = tags(f"W{w}.CERT.") or tags(f"W{w}.FAIL.")
    u = tags(f"W{w}.UNTR.")
    p = []
    for i in range(0, len(c) - 1, 2):  # certified vs certified (equal class)
        p += [c[i], c[i + 1]]
    for i in range(min(len(c), len(u))):  # certified vs its own untrained twin
        p += [c[i], u[i]]
    for i in range(min(len(c), 2)):  # certified vs blank
        p += [c[i], f"BLANK.{i}"]
    pairs[f"W{w}"] = p
json.dump({"brains": brains, "arms": arms, "ghostCands": cands, "pairs": pairs}, sys.stdout)
