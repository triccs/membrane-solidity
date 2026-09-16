#!/usr/bin/env python3
"""trace_items.py — parse a `forge test -vvvv` trace dump and produce
per-call gas line items for a gas audit.

Grammar assumed (forge's default trace renderer):

    Traces:
      [<gas>] <Contract>::<function>(<args>)              <- root frame (depth 0)
        <child lines, each prefixed with repeated 4-char indent units>

Each non-root frame line is:

    <indent><glyph> [<gas>] <Contract>::<function>(<args>)[ [staticcall|delegatecall|...]]
    <indent><glyph> [<gas>] -> new <Contract>@0x<address>

where <indent> is zero or more 4-character units, each unit being either
"|   " (a continuing sibling branch) or "    " (a closed-out branch), and
<glyph> is "|-" (has following siblings) or "`-" (last child). Event lines
look like "<indent><glyph> emit <EventName>(...)" and return/revert/stop
lines look like "<indent><glyph> <- [Return] ..." / "[Revert]" / "[Stop]".
`[0] VM::...` lines are Forge cheatcodes and are excluded from every
table/count produced here (they carry no real EVM gas).

Only the standard library is used - no third-party dependencies.
"""

import argparse
import json
import re
import sys
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# Line grammar
# ---------------------------------------------------------------------------

# A single indent "unit" is exactly 4 characters: either a continuing branch
# ("│   ") or a closed-out branch ("    "). depth = (len(indent) // 4).
_UNIT = "(?:│   |    )"
_GLYPH_LINE_RE = re.compile(r"^(?P<indent>(?:" + _UNIT + r")*)(?:├─|└─) (?P<rest>.*)$")

# The very first frame of a trace has no glyph at all, just leading spaces:
#   "  [511779] MorphoLiquidateGasTest::test_S1_partial_1pos()"
_ROOT_LINE_RE = re.compile(r"^(?P<indent>[ ]*)(?P<rest>\[\d+\].*)$")

# "[<gas>] -> new <Contract>@0x<hex>"
_CREATE_RE = re.compile(r"^\[(?P<gas>\d+)\]\s*→\s*new\s+(?P<contract>\S+?)@(?P<addr>0x[0-9a-fA-F]+)\s*$")

# "[<gas>] <rest-of-line>" — generic call/staticcall/delegatecall frame.
# Only the FIRST bracketed integer right after the glyph is ever consulted
# for gas: we anchor at the start of the (already glyph-stripped) string, so
# any "[<digits>]"-shaped numeric-literal annotation appearing later inside
# the argument list (e.g. "23611111111111111108 [2.361e19]") is never
# mistaken for the gas value.
_CALL_RE = re.compile(r"^\[(?P<gas>\d+)\]\s*(?P<body>.*)$")

# A trailing call-kind tag, e.g. " [staticcall]". Restricted to a fixed
# whitelist of known tags so that argument text containing brackets (decimal
# annotations like "[2.361e19]", or "Name: [0xaddr]" labels) can never be
# mistaken for it — none of those bracket contents are one of these words.
_TAG_RE = re.compile(r"^(?P<sig>.*)\s\[(?P<kind>staticcall|delegatecall|callcode|call)\]\s*$")

_EMIT_RE = re.compile(r"^emit\s+([A-Za-z_][A-Za-z0-9_]*)\(")


@dataclass
class Frame:
    depth: int
    gas: int
    call_kind: str
    label: str        # "Contract::function", no args
    contract: str
    function: str
    children: List["Frame"] = field(default_factory=list)
    events: List[str] = field(default_factory=list)  # event names emitted directly under this frame
    self_gas: int = 0


def _split_label(sig: str) -> Tuple[str, str, str]:
    """sig is 'Contract::function(args...)' (or without args). Returns
    (label, contract, function) where label = 'Contract::function' with no
    argument list — robust to '::' or brackets appearing *inside* the args,
    because we only ever look for the first '(' to find the boundary; a
    Solidity identifier can never itself contain '('."""
    paren = sig.find("(")
    head = sig[:paren] if paren != -1 else sig
    head = head.strip()
    contract, sep, function = head.partition("::")
    if not sep:
        # no "::" found (shouldn't normally happen for a real call) - treat
        # the whole thing as the function name with an unknown contract.
        function = head
        contract = ""
    return head, contract, function


def parse_traces(text: str) -> List[Frame]:
    """Parse the whole file text into a forest of root Frame trees (one root
    per 'Traces:' section / per top-level traced call)."""
    roots: List[Frame] = []
    stack: List[Tuple[int, Frame]] = []  # (depth, frame)
    seen_traces_header = False

    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r\n")

        if not seen_traces_header:
            if line.strip() == "Traces:":
                seen_traces_header = True
            continue

        m = _GLYPH_LINE_RE.match(line)
        if m:
            depth = len(m.group("indent")) // 4
            rest = m.group("rest")
        else:
            m = _ROOT_LINE_RE.match(line)
            if m:
                depth = 0
                rest = m.group("rest")
            else:
                continue  # blank line, headers/footers, "Suite result:", etc.

        if rest.startswith("emit "):
            em = _EMIT_RE.match(rest)
            if not em:
                continue
            event_name = em.group(1)
            while stack and stack[-1][0] >= depth:
                stack.pop()
            if stack:
                stack[-1][1].events.append(event_name)
            # a root-level bare emit (no parent frame) is not something
            # forge ever produces; silently drop it if it ever occurs.
            continue

        if rest.startswith("←"):
            # return / revert / stop line - carries no gas-audit information
            # we need; skip. (Deliberately not popped here: the *next*
            # frame/emit line pops whatever is stale via its own depth
            # check, so skipping is safe and simpler.)
            continue

        if not rest.startswith("["):
            continue  # unrecognized content

        cm = _CREATE_RE.match(rest)
        if cm:
            gas = int(cm.group("gas"))
            contract = cm.group("contract")
            frame = Frame(depth=depth, gas=gas, call_kind="create",
                           label=f"{contract}::new", contract=contract, function="new")
        else:
            cm = _CALL_RE.match(rest)
            if not cm:
                continue
            gas = int(cm.group("gas"))
            body = cm.group("body")
            tm = _TAG_RE.match(body)
            if tm:
                sig = tm.group("sig")
                call_kind = tm.group("kind")
            else:
                sig = body
                call_kind = "call"
            label, contract, function = _split_label(sig)
            frame = Frame(depth=depth, gas=gas, call_kind=call_kind,
                           label=label, contract=contract, function=function)

        if depth == 0:
            stack.clear()
            roots.append(frame)
        else:
            while stack and stack[-1][0] >= depth:
                stack.pop()
            if stack:
                stack[-1][1].children.append(frame)
            else:
                # malformed/unexpected indentation with no live ancestor -
                # treat defensively as a new root rather than dropping data.
                roots.append(frame)

        stack.append((depth, frame))

    _compute_self_gas(roots)
    return roots


def _compute_self_gas(roots: List[Frame]) -> None:
    def walk(f: Frame) -> None:
        f.self_gas = f.gas - sum(c.gas for c in f.children)
        for c in f.children:
            walk(c)
    for r in roots:
        walk(r)


def _iter_all(frame: Frame):
    yield frame
    for c in frame.children:
        yield from _iter_all(c)


def find_root_frame(roots: List[Frame], pattern: str, last: bool = False) -> Optional[Frame]:
    """Depth-first, document order search across every root tree for a frame
    whose 'Contract::function' label matches `pattern`. By default returns the
    FIRST such match (short-circuiting). With last=True, collects every match
    across every root tree (still document order) and returns the LAST one —
    used to skip past a priming call that shares its label with the measured
    call (e.g. a `_prime()` liquidation before the real one in a `_steady`
    scenario trace)."""
    regex = re.compile(pattern)

    if not last:
        def dfs_first(f: Frame):
            if regex.search(f.label):
                return f
            for c in f.children:
                hit = dfs_first(c)
                if hit is not None:
                    return hit
            return None

        for r in roots:
            hit = dfs_first(r)
            if hit is not None:
                return hit
        return None

    matches: List[Frame] = []

    def dfs_all(f: Frame):
        if regex.search(f.label):
            matches.append(f)
        for c in f.children:
            dfs_all(c)

    for r in roots:
        dfs_all(r)
    return matches[-1] if matches else None


# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

def truncate(s: str, n: int = 60) -> str:
    if len(s) <= n:
        return s
    return s[: n - 3] + "..."


def build_report(root: Frame, min_gas: int) -> Dict:
    subtree = list(_iter_all(root))
    non_cheat = [f for f in subtree if f.contract != "VM"]

    # counts of identical labels across the whole (unfiltered-by-min) subtree
    label_counts: Dict[str, int] = {}
    for f in non_cheat:
        label_counts[f.label] = label_counts.get(f.label, 0) + 1

    frame_rows = []
    for f in non_cheat:
        if f.gas < min_gas:
            continue
        frame_rows.append({
            "depth": f.depth - root.depth,
            "gas": f.gas,
            "self_gas": f.self_gas,
            "call_kind": f.call_kind,
            "label": f.label,
            "label_display": truncate(f.label, 60),
            "count": label_counts[f.label],
        })
    frame_rows.sort(key=lambda r: -r["gas"])

    agg: Dict[str, Dict] = {}
    for f in non_cheat:
        a = agg.setdefault(f.label, {"label": f.label, "n_calls": 0, "total_gas": 0, "total_self_gas": 0})
        a["n_calls"] += 1
        a["total_gas"] += f.gas
        a["total_self_gas"] += f.self_gas
    agg_rows = sorted(agg.values(), key=lambda r: -r["total_gas"])

    events_by_name: Dict[str, int] = {}
    transfers_by_contract: Dict[str, int] = {}
    for f in subtree:  # events fire even from cheatcode-adjacent frames' real children; VM frames never emit
        for ev in f.events:
            events_by_name[ev] = events_by_name.get(ev, 0) + 1
            if ev == "Transfer":
                transfers_by_contract[f.contract] = transfers_by_contract.get(f.contract, 0) + 1
    events_total = sum(events_by_name.values())
    transfers_total = events_by_name.get("Transfer", 0)

    distinct_contracts = len({f.contract for f in non_cheat})

    summary = {
        "root_label": root.label,
        "root_gas": root.gas,
        "frame_count": len(non_cheat),
        "distinct_callee_contracts": distinct_contracts,
        "events_total": events_total,
        "transfers_total": transfers_total,
    }

    return {
        "root": {"label": root.label, "gas": root.gas, "call_kind": root.call_kind},
        "min_gas": min_gas,
        "frames": frame_rows,
        "aggregated_by_label": agg_rows,
        "events": {"by_name": events_by_name, "transfers_by_contract": transfers_by_contract},
        "summary": summary,
    }


def print_table(headers: List[str], rows: List[List[str]]) -> None:
    if not rows:
        print("  (none)")
        return
    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(str(cell)))
    def fmt_row(cells):
        return "  ".join(str(c).ljust(widths[i]) for i, c in enumerate(cells))
    print(fmt_row(headers))
    print(fmt_row(["-" * w for w in widths]))
    for row in rows:
        print(fmt_row(row))


def print_report(report: Dict) -> None:
    root = report["root"]
    print(f"Root frame: [{root['gas']}] {root['label']} ({root['call_kind']})  (min_gas={report['min_gas']})")
    print()

    print(f"Per-frame gas line items (gas >= {report['min_gas']}), sorted by gas desc:")
    headers = ["depth", "gas", "self_gas", "call_kind", "label", "count"]
    rows = [[r["depth"], r["gas"], r["self_gas"], r["call_kind"], r["label_display"], r["count"]]
            for r in report["frames"]]
    print_table(headers, rows)
    print()

    print("Aggregated by label:")
    headers = ["label", "n_calls", "total_gas", "total_self_gas"]
    rows = [[truncate(a["label"], 60), a["n_calls"], a["total_gas"], a["total_self_gas"]]
            for a in report["aggregated_by_label"]]
    print_table(headers, rows)
    print()

    print("Events by name:")
    ev_rows = sorted(report["events"]["by_name"].items(), key=lambda kv: -kv[1])
    print_table(["event", "count"], [[k, v] for k, v in ev_rows])
    print()

    print("Transfer events by emitting contract:")
    tr_rows = sorted(report["events"]["transfers_by_contract"].items(), key=lambda kv: -kv[1])
    print_table(["contract", "transfer_count"], [[k, v] for k, v in tr_rows])
    print()

    s = report["summary"]
    print(f"SUMMARY root_gas={s['root_gas']} frames={s['frame_count']} "
          f"distinct_contracts={s['distinct_callee_contracts']} "
          f"events={s['events_total']} transfers={s['transfers_total']}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Parse a forge -vvvv trace into per-call gas line items.")
    ap.add_argument("trace_file", help="path to a forge test -vvvv trace text file")
    ap.add_argument("--root", required=True, help="regex matched against 'Contract::function' to find the analysis root frame")
    ap.add_argument("--min", type=int, default=0, dest="min_gas", help="minimum gas for a frame to appear in the per-frame table (default 0)")
    ap.add_argument("--json", default=None, dest="json_out", help="write the full report as JSON to this path")
    ap.add_argument("--last", action="store_true", help="pick the LAST frame matching --root (across the whole file, document order) instead of the first — use when a priming call shares its root label with the measured call")
    args = ap.parse_args()

    try:
        with open(args.trace_file, "r", encoding="utf-8") as fh:
            text = fh.read()
    except OSError as e:
        print(f"error: cannot read {args.trace_file}: {e}", file=sys.stderr)
        return 1

    roots = parse_traces(text)
    if not roots:
        print("error: no 'Traces:' section / no frames parsed from this file", file=sys.stderr)
        return 1

    try:
        root_frame = find_root_frame(roots, args.root, last=args.last)
    except re.error as e:
        print(f"error: invalid --root regex: {e}", file=sys.stderr)
        return 1

    if root_frame is None:
        print(f"error: no frame matching --root {args.root!r} found", file=sys.stderr)
        return 1

    report = build_report(root_frame, args.min_gas)
    print_report(report)

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump(report, fh, indent=2)
        print(f"\nwrote JSON report to {args.json_out}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
