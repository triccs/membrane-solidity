#!/usr/bin/env python3
"""PageIndex-style fetcher for AGENT_BOARD.md.

No chunking, no embeddings. The board's own heading hierarchy IS the index:
read the tree of contents, reason about which nodes answer the question, then
fetch only those nodes by id.

  scripts/board.py toc [--depth N]      tree of contents (id, lines, size, tags, gist)
  scripts/board.py get ID [ID ...]      print node(s); --shallow omits child nodes
  scripts/board.py find PATTERN         node ids whose title/body match (regex, -i)
  scripts/board.py refs ID              tags cited in a node -> nodes that define them
  scripts/board.py tag TAG              resolve a tag: register row + defining node(s)
  scripts/board.py tags [PREFIX]        every tag, where it resolves (next free number)
  scripts/board.py json                 full index as JSON (for tooling)

Node ids are positional ("3.2.1") and therefore change when the board changes;
re-run `toc` in each session instead of caching ids. Tags (T16, R15, N14,
O-GS-3, Q1 ...) are stable and are the right thing to cite.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

import os

BOARD = Path(os.environ.get("AGENT_BOARD") or
             Path(__file__).resolve().parent.parent / "AGENT_BOARD.md")
HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")
# Stable ruling / defect / task tags used across the board.
TAG = re.compile(r"(?<![\w-])((?:O-GS|O)-?\d+|[TRNQ]\d+|CS-\d+)(?![\w-])")
STATUS = {"🔴": "BLOCKER", "🟢": "LANDED", "✅": "RULED", "🔑": "RULING",
          "⚠": "WARN", "📌": "NOTE", "💰": "RULING", "▶": "INDEX", "🟡": "OPEN"}


@dataclass
class Node:
    id: str
    level: int
    title: str
    start: int            # 1-based line of the heading
    end: int = 0          # 1-based last line of the node INCLUDING children
    body_end: int = 0     # 1-based last line before the first child heading
    children: list["Node"] = field(default_factory=list)

    @property
    def tags(self) -> list[str]:
        return sorted(set(TAG.findall(self.title)), key=self.title.find)

    @property
    def status(self) -> str:
        if "~~" in self.title or "SUPERSEDED" in self.title or "RETRACTED" in self.title:
            return "SUPERSEDED"
        for mark, label in STATUS.items():
            if mark in self.title:
                return label
        for word, label in (("BLOCKER", "BLOCKER"), ("OPEN", "OPEN"), ("LANDED", "LANDED"),
                            ("RULED", "RULED"), ("RULINGS", "RULING"), ("DEAD", "RULED")):
            if re.search(rf"\b{word}\b", self.title):
                return label
        return ""


def parse(lines: list[str]) -> Node:
    root = Node("0", 0, BOARD.name, 1, len(lines), len(lines))
    stack = [root]
    counters: dict[str, int] = {}
    in_fence = False
    for i, line in enumerate(lines, 1):
        if FENCE.match(line):
            in_fence = not in_fence
            continue
        m = None if in_fence else HEADING.match(line)
        if not m:
            continue
        level = len(m.group(1))
        if level == 1:  # the document title; treat as root
            continue
        while stack[-1].level >= level:
            done = stack.pop()
            done.end = i - 1
        parent = stack[-1]
        if not parent.children:
            parent.body_end = i - 1
        counters[parent.id] = counters.get(parent.id, 0) + 1
        nid = (f"{parent.id}." if parent.id != "0" else "") + str(counters[parent.id])
        node = Node(nid, level, m.group(2), i)
        parent.children.append(node)
        stack.append(node)
    for n in stack[1:]:
        n.end = len(lines)

    def fix(n: Node) -> None:
        if not n.children:
            n.body_end = n.end
        for c in n.children:
            fix(c)
    fix(root)
    if root.children:
        root.body_end = root.children[0].start - 1
    return root


def walk(n: Node):
    yield n
    for c in n.children:
        yield from walk(c)


def gist(lines: list[str], n: Node, width: int = 96) -> str:
    in_fence = False
    for raw in lines[n.start:n.body_end]:
        if FENCE.match(raw):
            in_fence = not in_fence
            continue
        s = raw.strip()
        if in_fence or not s or s.startswith(("|", "---", "<")):
            continue
        s = re.sub(r"[*`_]", "", s)
        return s if len(s) <= width else s[: width - 1] + "…"
    return ""


def load():
    lines = BOARD.read_text(encoding="utf-8").splitlines()
    return lines, parse(lines)


def by_id(root: Node, nid: str) -> Node:
    for n in walk(root):
        if n.id == nid:
            return n
    sys.exit(f"board: no node {nid!r} (run `scripts/board.py toc`; ids are positional)")


def cmd_toc(args) -> None:
    lines, root = load()
    print(f"{BOARD.name}: {len(lines)} lines. Fetch with `scripts/board.py get <id>`.")
    for n in walk(root):
        if n is root or (args.depth and n.level - 1 > args.depth):
            continue
        indent = "  " * (n.level - 2)
        meta = f"L{n.start}-{n.end} ({n.end - n.start + 1}l)"
        tags = f" [{','.join(n.tags)}]" if n.tags else ""
        st = f" {{{n.status}}}" if n.status else ""
        print(f"{indent}{n.id:<7} {meta:<18} {n.title}{tags}{st}")
        if args.gist and (g := gist(lines, n)):
            print(f"{indent}{'':<7} {'':<18} ↳ {g}")


def cmd_get(args) -> None:
    lines, root = load()
    for nid in args.ids:
        n = by_id(root, nid)
        last = n.body_end if args.shallow else n.end
        print(f"<!-- board node {n.id} · L{n.start}-{last} -->")
        print("\n".join(lines[n.start - 1:last]).rstrip())
        if args.shallow and n.children:
            print(f"<!-- children: {', '.join(f'{c.id} {c.title}' for c in n.children)} -->")
        print()


def leaf_for(root: Node, line: int) -> Node:
    best = root
    for n in walk(root):
        if n.start <= line <= n.end and n.level >= best.level:
            best = n
    return best


def cmd_find(args) -> None:
    lines, root = load()
    try:
        rx = re.compile(args.pattern, re.I)
    except re.error as e:
        print(f"board: invalid regex ({e}); searching literally", file=sys.stderr)
        rx = re.compile(re.escape(args.pattern), re.I)
    hits: dict[str, tuple[Node, list[int]]] = {}
    for i, line in enumerate(lines, 1):
        if rx.search(line):
            n = leaf_for(root, i)
            hits.setdefault(n.id, (n, []))[1].append(i)
    for n, ls in sorted(hits.values(), key=lambda h: h[0].start):
        shown = ",".join(map(str, ls[:6])) + ("…" if len(ls) > 6 else "")
        print(f"{n.id:<7} {len(ls):>3} hit(s) L{shown:<24} {n.title}")


def primary(n: Node) -> str | None:
    """The tag a heading is ABOUT: its first tag, unless the heading is struck."""
    t = n.tags
    return t[0] if t else None


def resolve(lines: list[str], root: Node, tag: str) -> dict:
    """Resolution ladder for a tag, strongest evidence first.

    register: START HERE table rows whose FIRST cell carries the tag (current status)
    defines:  headings whose primary tag it is (non-superseded first)
    mentions: other headings carrying it
    body:     nodes that introduce it in the body as **TAG** / `- **TAG**` / `| TAG |`
    """
    rx = re.compile(rf"(?<![\w-]){re.escape(tag)}(?![\w-])")
    head = root.children[0] if root.children else root
    register, regmention = [], []
    for i in range(head.start, head.end + 1):
        if not lines[i - 1].lstrip().startswith("|"):
            continue
        cells = [c.strip() for c in lines[i - 1].strip().strip("|").split("|")]
        if rx.search(cells[0]):
            register.append((i, " | ".join(cells)))
        elif any(rx.search(c) for c in cells[1:]):
            regmention.append((i, " | ".join(cells)))
    heads = [n for n in walk(root) if n is not root and tag in n.tags]
    defines = sorted((n for n in heads if primary(n) == tag),
                     key=lambda n: (n.status == "SUPERSEDED", -n.start))
    mentions = [n for n in heads if n not in defines]
    body = []
    intro = re.compile(rf"(\*\*[^*]*{re.escape(tag)}[^*]*\*\*|^\s*[-|]\s*\**{re.escape(tag)}\b)")
    for i, line in enumerate(lines, 1):
        if intro.search(line) and rx.search(line) and not (head.start <= i <= head.end):
            n = leaf_for(root, i)
            if n not in heads and n not in body:
                body.append(n)
    cited = []
    if not (register or defines or body):  # last resort: plain-prose citations
        for i, line in enumerate(lines, 1):
            if rx.search(line):
                n = leaf_for(root, i)
                if n not in heads and n not in cited:
                    cited.append(n)
    return {"register": register, "regmention": regmention, "defines": defines,
            "mentions": mentions, "body": body, "cited": cited}


def fmt(n: Node) -> str:
    return f"{n.id} ({n.status or 'L' + str(n.start)})"


def cmd_tag(args) -> None:
    lines, root = load()
    r = resolve(lines, root, args.tag)
    if not any(r.values()):
        sys.exit(f"board: tag {args.tag!r} not found; try `find {args.tag}`")
    for key in ("register", "regmention"):
        for i, row in r[key]:
            print(f"{key:<10} L{i:<5} {row}")
    for key in ("defines", "mentions", "body", "cited"):
        for n in r[key]:
            print(f"{key:<10} {n.id:<7} L{n.start}-{n.end}  {n.title}" + (f" {{{n.status}}}" if n.status else ""))
    if r["register"]:
        print("(register row = current status; a heading's emoji is as-written and can be stale)")


def cmd_refs(args) -> None:
    lines, root = load()
    n = by_id(root, args.id)
    cited = []
    for t in TAG.findall("\n".join(lines[n.start - 1:n.end])):
        if t not in cited and t != primary(n):
            cited.append(t)
    for t in cited:
        r = resolve(lines, root, t)
        hits = [x for x in r["defines"] + r["body"] + r["cited"] if x is not n and not x.id.startswith(n.id + ".")]
        parts = []
        if r["register"]:
            parts.append(f"register L{r['register'][0][0]}")
        parts += [fmt(x) for x in hits[:3]]
        print(f"{t:<8} → {', '.join(parts) or '— only cited here'}")


def cmd_tags(args) -> None:
    lines, root = load()
    seen: dict[str, int] = {}
    for line in lines:
        for t in TAG.findall(line):
            seen[t] = seen.get(t, 0) + 1
    def key(t: str):
        m = re.match(r"(.*?)(\d+)$", t)
        return (m.group(1), int(m.group(2))) if m else (t, 0)
    pref = args.prefix
    for t in sorted(seen, key=key):
        if pref and not re.fullmatch(rf"{re.escape(pref)}-?\d+", t):
            continue
        r = resolve(lines, root, t)
        where = ([f"register L{r['register'][0][0]}"] if r["register"] else []) + \
                [fmt(x) for x in (r["defines"] + r["body"])[:2]]
        print(f"{t:<8} {seen[t]:>3}x  {', '.join(where) or '—'}")
    if pref:
        nums = [key(t)[1] for t in seen if re.fullmatch(rf"{re.escape(pref)}-?\d+", t)]
        print(f"next free: {pref}{max(nums, default=0) + 1}")


def cmd_json(_args) -> None:
    lines, root = load()

    def ser(n: Node) -> dict:
        return {"id": n.id, "title": n.title, "level": n.level, "start": n.start,
                "end": n.end, "tags": n.tags, "status": n.status,
                "gist": gist(lines, n), "children": [ser(c) for c in n.children]}
    json.dump(ser(root), sys.stdout, ensure_ascii=False, indent=1)
    print()


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("toc"); t.add_argument("--depth", type=int, default=0)
    t.add_argument("--gist", action="store_true", help="add each node's first prose line")
    t.set_defaults(fn=cmd_toc)
    g = sub.add_parser("get"); g.add_argument("ids", nargs="+")
    g.add_argument("--shallow", action="store_true"); g.set_defaults(fn=cmd_get)
    f = sub.add_parser("find"); f.add_argument("pattern"); f.set_defaults(fn=cmd_find)
    r = sub.add_parser("refs"); r.add_argument("id"); r.set_defaults(fn=cmd_refs)
    tg = sub.add_parser("tag"); tg.add_argument("tag"); tg.set_defaults(fn=cmd_tag)
    ts = sub.add_parser("tags"); ts.add_argument("prefix", nargs="?", default="")
    ts.set_defaults(fn=cmd_tags)
    sub.add_parser("json").set_defaults(fn=cmd_json)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    import signal
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # `| head` must not traceback
    main()
