#!/usr/bin/env python3
"""Export the picked daily ghosts from the stage-1 brains json to
script/data/daily-ghosts.json (research/dailies-difficulty.md §2, §5).

usage: dailies-ghosts.py cache/dd-brains.json w1=<tag> w2=<tag> ... > script/data/daily-ghosts.json
"""
import json
import sys

src = json.load(open(sys.argv[1]))["brains"]
out = {"_note": "Certified NN daily ghosts (research/dailies-difficulty.md §2, §5). "
       "Imported by script/RegisterGhosts.s.sol via script/GhostImport.sol. "
       "Words are decimal strings (packed int8 weights, engine.getNNBrain)."}
for kv in sys.argv[2:]:
    w, tag = kv.split("=")
    b = src[tag]
    out[w] = {"kind": b["kind"], "source": tag, "words": b["words"]}
json.dump(out, sys.stdout, indent=1)
print()
