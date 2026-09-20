#!/usr/bin/env python3
"""Unguarded-mutator classification gate — the split-contract authorization class.

WHY THIS EXISTS
---------------
When a contract is SPLIT, every function that moves onto the split-off piece
keeps the caller set it had while it was internal to the original. Nothing in
Solidity carries that over: an `internal` function becomes `external` and its
caller set silently widens from "one organ" to "the whole world". The compiler
is happy, every test is happy (the tests call it as the organ did), and coverage
is happy (the lines DO execute).

THE INSTANCE (owner ruling 2026-09-17, change-control N12)
----------------------------------------------------------
`LiquidationEngine.liquidate` shipped `external nonReentrant` with NO sender
check while the solvency gate stayed behind on `Cdp.liquidate`. Anyone could
recall a HEALTHY borrower's venue funds and arm their delay timer. See
`.claude/projects/.../memory/split-contract-auth-inheritance.md`. The ruling:
a split-off organ is callable ONLY by whoever held that authority before the
split.

Change-control N9 says a recurring class gets a GATE, not a reminder. This is
that gate.

WHAT IT CHECKS
--------------
1. DEPLOYED SET. Everything `script/DeployFullSystem.s.sol` instantiates, plus
   the transitive closure of `new Y(...)` / `type(Y).creationCode` inside those
   contracts' own (and inherited) bodies — factories deploying children — plus
   `deployed_extra` from the register, minus `exclude_contracts`.

2. MUTATOR SET. For every deployed contract, every `external`/`public` function
   that is not `view`/`pure`, INCLUDING inherited ones (the inheritance chain is
   walked; the most-derived definition WITH A BODY wins, so a derived
   re-declaration that drops the base's modifier is what gets judged).

3. GATE. A mutator is GUARDED if a modifier whose name matches `gate_modifiers`
   AND whose body actually checks `msg.sender` is applied, or if one of the
   first statements of the body — before any recognizable state write or
   external call — is a sender check (`if (msg.sender != x) revert`,
   `require(msg.sender == x)`, `if (!isX[msg.sender]) revert`, `_checkOwner()`,
   a `inline_gate_helpers` helper whose body checks the sender). The helper
   form is recognized as a bare statement (`_onlyCdp();`) AND inside a
   condition, in the same shapes a direct sender comparison is recognized in
   (`if (!_authorizedFor(x)) revert ...`, `if (_authorizedFor(x) == false)
   revert ...`, `require(_authorizedFor(x), "...")`). `msg.sender`
   used merely as a mapping KEY is NOT a gate. `nonReentrant`, `notFrozen`,
   `whenNotPaused` are NOT caller gates.

4. CLASSIFICATION. Every UNGUARDED mutator must be accounted for in
   `scripts/unguarded-mutators.json`: a `standard_surfaces` group (applied only
   when the contract really inherits the matching OZ base), an explicit
   `permissionless_by_design` entry, or a `waivers` entry. Anything left is
   UNCLASSIFIED and fails the build — so a NEW unguarded mutator turns CI red
   until a human classifies it. A register entry whose function no longer
   exists, or which is now GUARDED, is STALE and also fails, so the register
   cannot rot.

5. ABI CROSS-CHECK (completeness oracle). Where `out/<File>.sol/<C>.json`
   exists, every ABI entry with stateMutability `nonpayable`/`payable` must have
   been resolved in source and vice versa. A parser miss is a HARD FAILURE: a
   gate that silently skips functions is worse than no gate. `--source-only`
   skips it (that is what the edit-time hook uses); `--allow-stale-abi`
   downgrades it to a warning for local use against a stale `out/`.

USAGE
-----
    forge build                                  # for the ABI cross-check
    python3 scripts/check-unguarded-mutators.py

    --source-only        no artifacts, no build; ~1s, safe from a hook
    --allow-stale-abi    ABI/source mismatch warns instead of failing
    --json               machine-readable dump of every unguarded mutator
    --dump-unclassified  ready-to-paste register stubs
    --verbose            per-function gate rule, Clones sites, modifier audit
    --contract NAME      restrict to one deployed contract
    --self-test          assert the detector still trips on known-bad fixtures

Exit codes: 0 = clean, 1 = unclassified/stale/parser-miss, 2 = tooling error.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONTRACTS = REPO / "contracts"
OUT = REPO / "out"
DEPLOY_SCRIPT = REPO / "script" / "DeployFullSystem.s.sol"
REGISTER_PATH = REPO / "scripts" / "unguarded-mutators.json"

# ---------------------------------------------------------------------------
# Solidity source handling
# ---------------------------------------------------------------------------


_BLANK_RE = re.compile(
    r"//[^\n]*"                      # line comment
    r"|/\*.*?\*/"                    # block comment
    r"|\"(?:\\.|[^\"\\\n])*\""       # double-quoted literal
    r"|'(?:\\.|[^'\\\n])*'",         # single-quoted literal
    re.S,
)


def _blank(m: re.Match) -> str:
    """Same length, same newlines, no content — so offsets and lines survive."""
    t = m.group(0)
    return " " * len(t) if "\n" not in t else "".join("\n" if ch == "\n" else " " for ch in t)


def strip_comments_and_strings(src: str) -> str:
    """Blank out comments and string literals, preserving byte offsets and lines.

    Offsets are preserved (everything becomes spaces, newlines kept) so a match
    index still converts to the correct 1-based line in the ORIGINAL file. This
    is what makes `// function foo() external {}` and `"function foo()"` inert.

    Leftmost-first alternation does the disambiguation for free: at a `"` the
    comment alternatives cannot match, so `"http://x"` keeps its `//` inside the
    literal it belongs to, and a `"` inside a comment is never read as a string.
    """
    return _BLANK_RE.sub(_blank, src)


def line_of(src: str, idx: int) -> int:
    return src.count("\n", 0, idx) + 1


def match_close(src: str, open_idx: int, opener: str = "(", closer: str = ")") -> int:
    """Index of the bracket matching the one at open_idx, or -1.

    Hops between brackets with str.find rather than walking every character:
    this runs on every function header and every statement block in the tree,
    and the naive loop was the single hottest frame in the profile.
    """
    depth, i, n = 0, open_idx, len(src)
    while i < n:
        a = src.find(opener, i)
        b = src.find(closer, i)
        if b < 0:
            return -1
        if 0 <= a < b:
            depth += 1
            i = a + 1
        else:
            depth -= 1
            if depth == 0:
                return b
            i = b + 1
    return -1


def split_top_level(text: str, sep: str = ",") -> list[str]:
    """Split on separators at bracket depth 0."""
    parts, depth, cur = [], 0, []
    for ch in text:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == sep and depth == 0:
            parts.append("".join(cur).strip())
            cur = []
            continue
        cur.append(ch)
    tail = "".join(cur).strip()
    if tail:
        parts.append(tail)
    return parts


def depth_zero_finditer(src: str, pattern: re.Pattern, start: int, end: int):
    """Matches of `pattern` in src[start:end] that sit at brace depth 0.

    Walks forward once, accumulating the brace delta of the text skipped since
    the previous match, so struct/enum/function/modifier bodies (depth > 0) are
    never mistaken for top-level declarations. Balanced braces inside a
    depth-0 expression (a struct literal in a state-var initializer) net to
    zero and are therefore harmless.
    """
    depth, pos = 0, start
    for m in pattern.finditer(src, start, end):
        seg = src[pos : m.start()]
        depth += seg.count("{") - seg.count("}")
        pos = m.start()
        if depth == 0:
            yield m


DECL_RE = re.compile(r"\b(abstract\s+contract|contract|interface|library)\s+([A-Za-z_]\w*)")
FUNC_RE = re.compile(r"\bfunction\s+([A-Za-z_]\w*)\s*\(")
MODIFIER_RE = re.compile(r"\bmodifier\s+([A-Za-z_]\w*)")
STATE_VAR_RE = re.compile(
    r"\b([A-Za-z_][\w.]*(?:\[\])*)\s+"
    r"(?:(?:public|private|internal|constant|immutable|override|transient)\s+)*"
    r"([A-Za-z_]\w*)\s*(?:=|;)"
)
NEW_RE = re.compile(r"\bnew\s+([A-Za-z_][\w.]*)\s*(?:\{[^{}]*\})?\s*(?:\(|\[)")
CREATION_CODE_RE = re.compile(r"\btype\s*\(\s*([A-Za-z_][\w.]*)\s*\)\s*\.\s*creationCode")
CLONES_RE = re.compile(r"\bClones\s*\.\s*(clone|cloneDeterministic)\s*\(")

HEADER_KEYWORDS = {
    "external", "public", "internal", "private",
    "view", "pure", "payable", "nonpayable",
    "virtual", "override", "returns", "immutable", "constant",
}
ELEMENTARY_RE = re.compile(
    r"^(address|bool|string|bytes|byte|"
    r"bytes([1-9]|1[0-9]|2[0-9]|3[0-2])|"
    r"u?int(8|16|24|32|40|48|56|64|72|80|88|96|104|112|120|128|136|144|152|160|168|176|184|192|200|208|216|224|232|240|248|256)?)$"
)


class Func:
    __slots__ = (
        "name", "params_raw", "visibility", "mutability", "modifiers",
        "has_body", "body", "line", "owner", "file", "is_payable",
    )

    def __init__(self, **kw):
        for k in self.__slots__:
            setattr(self, k, kw.get(k))

    @property
    def arity(self) -> int:
        return len(split_top_level(self.params_raw))


class Modifier:
    __slots__ = ("name", "body", "line", "owner", "file")

    def __init__(self, **kw):
        for k in self.__slots__:
            setattr(self, k, kw.get(k))


class Decl:
    __slots__ = (
        "kind", "name", "bases", "file", "rel", "line", "src",
        "body_start", "body_end", "funcs", "modifiers", "state_vars", "_scans",
    )

    def __init__(self, **kw):
        for k in self.__slots__:
            setattr(self, k, kw.get(k))
        self._scans = {}

    @property
    def is_contract(self) -> bool:
        return self.kind in ("contract", "abstract contract")

    def scan(self, pattern: re.Pattern):
        """Matches of `pattern` inside THIS declaration's body only.

        `src` is the whole (comment-stripped) file so match offsets still
        convert to real line numbers; the range confines the scan to this
        contract, so a sibling contract in the same file cannot leak in.

        Memoized: the deployed-set closure re-walks shared base contracts once
        per derived contract, and `Cdp`'s chain alone is re-scanned dozens of
        times.
        """
        cached = self._scans.get(pattern)
        if cached is None:
            cached = list(pattern.finditer(self.src, self.body_start, self.body_end))
            self._scans[pattern] = cached
        return cached


def _parse_header_tail(src: str, start: int, end: int):
    """Split a function header's tail into (visibility, mutability, modifiers).

    Handles `override(A,B)`, `virtual`, `payable`, `returns (...)` and modifiers
    with arguments (`onlyRole(X)`), in any order, across multiple lines.
    """
    visibility, mutability, mods = "internal", "nonpayable", []
    tail = src[start:end]
    # Token walk: an identifier optionally followed by a balanced (...) group,
    # which must be SKIPPED. `pokeCoverageAccrual(owner_)` is one modifier, not
    # a modifier plus a modifier called `owner_`.
    i, n = 0, len(tail)
    while i < n:
        m = re.compile(r"[A-Za-z_]\w*").search(tail, i)
        if not m:
            break
        word, i = m.group(0), m.end()
        j = i
        while j < n and tail[j] in " \t\r\n":
            j += 1
        if j < n and tail[j] == "(":
            close = match_close(tail, j)
            i = (close + 1) if close > 0 else n
        if word in ("external", "public", "internal", "private"):
            visibility = word
        elif word in ("view", "pure"):
            mutability = word
        elif word == "payable":
            mutability = "payable"
        elif word in HEADER_KEYWORDS:
            pass
        else:
            mods.append(word)  # anything else in a header tail is a modifier
    return visibility, mutability, mods


def _strip_returns(src: str, start: int, end: int) -> str:
    """Blank out the `returns (...)` and `override(...)` groups in a header tail.

    Their contents are types and base names, never modifiers, and leaving them
    in would make `returns (uint256 shares)` look like a `uint256` modifier and
    `override(ERC4626)` look like an `ERC4626` one.
    """
    text = list(src[start:end])
    s = "".join(text)
    for kw in ("returns", "override"):
        for m in re.finditer(r"\b" + kw + r"\s*\(", s):
            close = match_close(s, s.index("(", m.start()))
            if close < 0:
                continue
            for k in range(m.start(), close + 1):
                text[k] = " "
            s = "".join(text)
    return s


def parse_source(rel: str, raw: str) -> list[Decl]:
    """Tolerant hand-rolled parse of one .sol file into its declarations."""
    src = strip_comments_and_strings(raw)
    decls: list[Decl] = []
    n = len(src)
    for m in depth_zero_finditer(src, DECL_RE, 0, n):
        kind = "abstract contract" if m.group(1).startswith("abstract") else m.group(1)
        name = m.group(2)
        # Locate the body-opening brace, skipping a balanced `is Base(arg)` list.
        i, pdepth = m.end(), 0
        while i < n:
            ch = src[i]
            if ch == "(":
                pdepth += 1
            elif ch == ")":
                pdepth -= 1
            elif ch == "{" and pdepth == 0:
                break
            elif ch == ";" and pdepth == 0:
                i = -1
                break
            i += 1
        if i < 0 or i >= n:
            continue
        head = src[m.end() : i]
        bases: list[str] = []
        if head.strip().startswith("is"):
            for b in split_top_level(head.strip()[2:]):
                bn = re.match(r"([A-Za-z_][\w.]*)", b.strip())
                if bn:
                    bases.append(bn.group(1).split(".")[-1])
        close = match_close(src, i, "{", "}")
        if close < 0:
            close = n
        body_start, body_end = i + 1, close
        decl = Decl(
            kind=kind, name=name, bases=bases, file=rel, rel=rel,
            line=line_of(src, m.start()), src=src,
            body_start=body_start, body_end=body_end,
            funcs=[], modifiers=[], state_vars={},
        )

        for fm in depth_zero_finditer(src, FUNC_RE, body_start, body_end):
            popen = src.index("(", fm.end() - 1)
            pclose = match_close(src, popen)
            if pclose < 0:
                continue
            params_raw = src[popen + 1 : pclose]
            # Header tail runs to the body `{` or the `;` of a bodiless decl.
            j, pdepth = pclose + 1, 0
            while j < body_end:
                ch = src[j]
                if ch == "(":
                    pdepth += 1
                elif ch == ")":
                    pdepth -= 1
                elif pdepth == 0 and ch in "{;":
                    break
                j += 1
            tail = _strip_returns(src, pclose + 1, j)
            visibility, mutability, mods = _parse_header_tail(tail, 0, len(tail))
            has_body = j < body_end and src[j] == "{"
            fbody = ""
            if has_body:
                fclose = match_close(src, j, "{", "}")
                fbody = src[j + 1 : fclose if fclose > 0 else body_end]
            decl.funcs.append(Func(
                name=fm.group(1), params_raw=params_raw, visibility=visibility,
                mutability=mutability, modifiers=mods, has_body=has_body,
                body=fbody, line=line_of(src, fm.start()), owner=name, file=rel,
                is_payable=(mutability == "payable"),
            ))

        for mm in depth_zero_finditer(src, MODIFIER_RE, body_start, body_end):
            j = mm.end()
            if j < body_end and src[j : j + 40].lstrip().startswith("("):
                popen = src.index("(", j)
                j = match_close(src, popen) + 1
            while j < body_end and src[j] not in "{;":
                j += 1
            mbody = ""
            if j < body_end and src[j] == "{":
                mclose = match_close(src, j, "{", "}")
                mbody = src[j + 1 : mclose if mclose > 0 else body_end]
            decl.modifiers.append(Modifier(
                name=mm.group(1), body=mbody, line=line_of(src, mm.start()),
                owner=name, file=rel,
            ))

        for sm in depth_zero_finditer(src, STATE_VAR_RE, body_start, body_end):
            typ, var = sm.group(1), sm.group(2)
            if typ in ("function", "modifier", "event", "error", "struct", "enum", "using", "return"):
                continue
            decl.state_vars.setdefault(var, typ)

        decls.append(decl)
    return decls


# ---------------------------------------------------------------------------
# Source index — cheap name index, full parse on demand
# ---------------------------------------------------------------------------

CHEAP_DECL_RE = re.compile(
    r"^\s*(?:abstract\s+)?(?:contract|interface|library)\s+([A-Za-z_]\w*)", re.M
)
CHEAP_TYPE_RE = re.compile(r"^\s*(struct|enum)\s+([A-Za-z_]\w*)", re.M)


class Index:
    """Name -> declaration, over `contracts/` plus the remapped library roots.

    Files are indexed with one cheap regex and only FULLY parsed when a name in
    them is actually needed. OpenZeppelin is ~455 sources; parsing all of them
    for every run would put the edit-time hook well over its ~2s budget.
    """

    def __init__(self, roots: list[Path], lib_roots: list[Path] | None = None):
        self.roots = [r for r in roots if r.is_dir()]
        self.lib_roots = [r for r in (lib_roots or []) if r.is_dir()]
        self._by_name: dict[str, list[Path]] = {}
        self._kinds: dict[str, str] = {}
        self._parsed: dict[Path, list[Decl]] = {}
        self._decl_cache: dict[str, Decl | None] = {}
        self._libs_indexed = False
        self._index_roots(self.roots, primary=True)

    def _index_roots(self, roots: list[Path], *, primary: bool):
        for root in roots:
            for path in sorted(root.rglob("*.sol")):
                try:
                    text = path.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    continue
                for m in CHEAP_DECL_RE.finditer(text):
                    bucket = self._by_name.setdefault(m.group(1), [])
                    bucket.insert(0, path) if primary else bucket.append(path)
                for m in CHEAP_TYPE_RE.finditer(text):
                    self._kinds.setdefault(m.group(2), m.group(1))

    def _index_libs(self):
        """Index the remapped library roots on FIRST MISS, not up front.

        OpenZeppelin is ~455 sources. Indexing them eagerly on every run put the
        edit-time hook near its whole budget; most runs need a handful of names,
        and a run that needs none (a fixture, a --contract filter on an
        OZ-free organ) now pays nothing.
        """
        if self._libs_indexed:
            return
        self._libs_indexed = True
        self._index_roots(self.lib_roots, primary=False)

    def rel(self, path: Path) -> str:
        try:
            return str(path.relative_to(REPO))
        except ValueError:
            return str(path)

    def parse(self, path: Path) -> list[Decl]:
        if path not in self._parsed:
            try:
                raw = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                self._parsed[path] = []
                return []
            self._parsed[path] = parse_source(self.rel(path), raw)
        return self._parsed[path]

    def decl(self, name: str) -> Decl | None:
        if name in self._decl_cache:
            return self._decl_cache[name]
        found = self._lookup(name)
        if found is None and not self._libs_indexed:
            self._index_libs()
            found = self._lookup(name)
        self._decl_cache[name] = found
        return found

    def _lookup(self, name: str) -> Decl | None:
        for path in self._by_name.get(name, []):
            for d in self.parse(path):
                if d.name == name:
                    return d
        return None

    def type_kind(self, name: str) -> str:
        """'struct', 'enum', 'contract', 'interface', 'library' or ''."""
        if name in self._kinds:
            return self._kinds[name]
        d = self.decl(name)
        return d.kind.replace("abstract ", "") if d else ""

    def mro(self, name: str) -> list[Decl]:
        """Most-derived-first linearization. Dedupes, keeps first occurrence."""
        order: list[Decl] = []
        seen: set[str] = set()

        def walk(n: str):
            if n in seen:
                return
            seen.add(n)
            d = self.decl(n)
            if d is None:
                return
            order.append(d)
            for b in d.bases:
                walk(b)

        walk(name)
        return order


# ---------------------------------------------------------------------------
# Gate recognition
# ---------------------------------------------------------------------------

SENDER_RE = r"(?:msg\s*\.\s*sender|_msgSender\s*\(\s*\))"
SENDER_EQ_RE = re.compile(SENDER_RE + r"\s*(?:==|!=)|(?:==|!=)\s*" + SENDER_RE)
SENDER_KEY_RE = re.compile(r"[A-Za-z_]\w*\s*(?:\[[^\[\]]*\]\s*)*\[\s*" + SENDER_RE + r"\s*\]")
SENDER_CALL_RE = re.compile(r"[A-Za-z_]\w*\s*\([^()]*" + SENDER_RE + r"[^()]*\)")
MAGNITUDE_RE = re.compile(r"[<>]=?|\+|-|\*|/|%")
SENDER_ANY_RE = re.compile(SENDER_RE)


def split_bool(text: str, op: str) -> list[str]:
    """Split on a boolean operator at bracket depth 0."""
    parts, depth, i, cur, n = [], 0, 0, [], len(text)
    while i < n:
        ch = text[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if depth == 0 and text.startswith(op, i):
            parts.append("".join(cur))
            cur = []
            i += len(op)
            continue
        cur.append(ch)
        i += 1
    parts.append("".join(cur))
    return [p.strip() for p in parts if p.strip()]


def _atom_auth(s: str) -> str | None:
    """Is this single boolean term a check on WHO the caller is?

    `balances[msg.sender] >= amount` is a VALUE check and
    `_timerKey(msg.sender, id)` is a KEY derivation; neither restricts the
    caller. Only an identity comparison, a bare sender-keyed boolean, or a bare
    sender predicate does.
    """
    if not SENDER_ANY_RE.search(s):
        return None
    if SENDER_EQ_RE.search(s):
        return "inline: msg.sender identity comparison"
    if MAGNITUDE_RE.search(s):
        return None  # magnitude/arithmetic on a sender-keyed value: not a gate
    if SENDER_KEY_RE.search(s):
        return "inline: sender-keyed boolean (allow-list / role map)"
    if SENDER_CALL_RE.search(s):
        return "inline: sender-predicate call"
    return None


def sender_auth_rule(cond: str, form: str = "revert") -> str | None:
    """Does `cond` UNCONDITIONALLY gate on who the caller is?

    Polarity matters, and getting it wrong is how a conditional check gets read
    as a gate. `if (X) revert` fires when X holds, so OR-ing more terms only
    makes it stricter and any one OR-branch that is a sender check gates on its
    own -- while `if (recursiveCall && msg.sender != address(this)) revert`
    checks the sender ONLY on the recursive path and leaves the ordinary path
    wide open (Auction.buySuppliedMBRN:771 is exactly that, and it was read as
    guarded until this split existed). `require(X)` has the opposite polarity:
    AND-ing is strict, OR-ing is the escape hatch.
    """
    s = " ".join(cond.split())
    if not SENDER_ANY_RE.search(s):
        return None
    strict, weak = ("||", "&&") if form == "revert" else ("&&", "||")
    for operand in split_bool(s, strict):
        subs = split_bool(operand, weak)
        rules = [_atom_auth(x) for x in subs]
        # Every weak-joined term must itself be a sender check. All-sender is
        # the multi-principal allow-list (`if (s != owner && s != positions)
        # revert`, `require(s == a || s == b)`) and still restricts the caller
        # unconditionally. A single non-sender term makes the check conditional.
        if all(rules) and rules:
            return rules[0]
    return None


DECL_LOCAL_RE = re.compile(
    r"^([A-Za-z_][\w.]*(?:\[[^\]]*\])*)\s+(?:(memory|storage|calldata)\s+)?([A-Za-z_]\w*)\s*(?:=|$)"
)
ASSIGN_RE = re.compile(r"^([A-Za-z_]\w*)((?:\s*\[[^\]]*\]|\s*\.\s*[A-Za-z_]\w*)*)\s*(?:=[^=]|[+\-*/|&^]=|\+\+|--)")
CAST_CALL_RE = re.compile(r"\b[A-Z][A-Za-z0-9_]*\s*\([^;]*\)\s*\.\s*[A-Za-z_]\w*\s*\(")
LOW_LEVEL_RE = re.compile(r"\.\s*(?:call|delegatecall|staticcall|transfer|send)\s*[({]")
MEMBER_CALL_RE = re.compile(r"\b([A-Za-z_]\w*)\s*\.\s*([A-Za-z_]\w*)\s*\(")
WRITE_RE = re.compile(r"\bdelete\s+[A-Za-z_]|\.\s*(?:push|pop)\s*\(")


def statements(body: str, limit: int = 40) -> list[str]:
    """Top-level statements of a function body, blocks kept whole."""
    out, cur, depth, i, n = [], [], 0, 0, len(body)
    while i < n and len(out) < limit:
        ch = body[i]
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        if ch == ";" and depth == 0:
            out.append("".join(cur).strip())
            cur = []
            i += 1
            continue
        if ch == "{" and depth == 0:
            close = match_close(body, i, "{", "}")
            close = n if close < 0 else close
            cur.append(body[i : close + 1])
            out.append("".join(cur).strip())
            cur = []
            i = close + 1
            continue
        cur.append(ch)
        i += 1
    tail = "".join(cur).strip()
    if tail:
        out.append(tail)
    return [s for s in out if s]


def _condition_of(stmt: str) -> tuple[str, str]:
    """(condition text, polarity form) of the leading if/require, or ("", "").

    The form is what tells `sender_auth_rule` which boolean operator is the
    strict one: `if (...) revert` reverts when the condition HOLDS, `require`
    reverts when it does not.
    """
    m = re.search(r"\b(if|require)\s*\(", stmt)
    if not m:
        return "", ""
    open_idx = stmt.index("(", m.end() - 1)
    close = match_close(stmt, open_idx)
    cond = stmt[open_idx + 1 : close if close > 0 else len(stmt)]
    return cond, ("require" if m.group(1) == "require" else "revert")


def _reverts(stmt: str) -> bool:
    return bool(re.search(r"\brevert\b|\brequire\s*\(|\bassert\s*\(", stmt))


class GateAnalyzer:
    def __init__(self, index: Index, register: dict):
        self.index = index
        self.gate_mods = [re.compile(p) for p in register.get("gate_modifiers", [])]
        self.gate_mod_src = register.get("gate_modifiers", [])
        self.helpers = [re.compile(p) for p in register.get("inline_gate_helpers", [])]
        self.helper_src = register.get("inline_gate_helpers", [])
        self._findings: dict[tuple, dict] = {}  # gate-shaped names that do NOT check the sender
        self._mod_cache: dict[tuple[str, str], tuple[bool, str]] = {}
        self._helper_cache: dict[tuple[str, str], bool] = {}
        self._in_flight: set[str] = set()

    @property
    def findings(self) -> list[dict]:
        """Deduped: the same misleading modifier is applied by many contracts."""
        return sorted(self._findings.values(), key=lambda f: (f["kind"], f["name"], f["where"]))

    def _finding(self, **kw):
        self._findings.setdefault((kw["kind"], kw["name"], kw["where"]), kw)

    # -- lookups along the inheritance chain ---------------------------------

    def find_modifier(self, chain: list[Decl], name: str) -> Modifier | None:
        """Most-derived declaration WITH A BODY wins.

        `AlignedVaultBase` declares `modifier onlyOwner() virtual;` bodiless and
        leaves the body to each concrete template (contracts/vaults/
        AlignedVaultBase.sol:202-203). Returning the first name match in chain
        order would be correct there only by luck of ordering; requiring a body
        makes it correct by construction.
        """
        found = None
        for d in chain:
            for mod in d.modifiers:
                if mod.name != name:
                    continue
                if mod.body.strip():
                    return mod
                found = found or mod
        return found

    def find_function(self, chain: list[Decl], name: str) -> Func | None:
        for d in chain:
            for f in d.funcs:
                if f.name == name and f.has_body:
                    return f
        return None

    # -- does a body actually check the sender? -----------------------------

    def body_checks_sender(self, body: str, chain: list[Decl], depth: int = 0) -> str | None:
        """Anywhere in `body` (used for modifiers and gate helpers)."""
        for stmt in statements(body):
            cond, form = _condition_of(stmt)
            if cond and _reverts(stmt):
                rule = sender_auth_rule(cond, form)
                if rule:
                    return rule
            rule = self.helper_gate(stmt, chain, depth)
            if rule:
                return rule
        # A modifier may compare outside an if/require (rare) — last resort.
        if SENDER_EQ_RE.search(" ".join(body.split())):
            return "inline: msg.sender identity comparison"
        return None

    def _resolve_helper(self, name: str, chain: list[Decl], depth: int = 0) -> bool:
        """Is `name` (already known to match `inline_gate_helpers`) an actual
        caller gate: resolvable in the inheritance chain, and its body either
        carries a gate modifier or itself checks the sender? Cached per
        (contract, helper) since the same helper is applied by many mutators.
        """
        key = (chain[0].name if chain else "", name)
        if key not in self._helper_cache:
            fn = self.find_function(chain, name)
            if fn is None:
                # Helper matches the register pattern but is not resolvable
                # (external library, or renamed). Fail closed and say so.
                self._helper_cache[key] = False
                self._finding(
                    kind="unresolvable-gate-helper",
                    name=name,
                    where=(chain[0].rel if chain else "?"),
                    detail="matches inline_gate_helpers but no body found in the inheritance chain",
                )
            else:
                # A helper may carry the gate as a MODIFIER rather than inline
                # (`function _authorizeUpgrade(address) internal override
                # onlyOwner {}` — UUPS's whole authorization hook).
                ok = any(self.modifier_gate(mn, self.index.mro(fn.owner) or chain)[0]
                         for mn in fn.modifiers)
                ok = ok or bool(SENDER_ANY_RE.search(fn.body)) or (
                    depth < 2 and self.body_checks_sender(fn.body, chain, depth + 1) is not None
                )
                self._helper_cache[key] = ok
                if not ok:
                    self._finding(
                        kind="gate-helper-without-sender-check",
                        name=name,
                        where=f"{fn.file}:{fn.line}",
                        detail="matches inline_gate_helpers but its body never references msg.sender",
                    )
        return self._helper_cache[key]

    def helper_gate(self, stmt: str, chain: list[Decl], depth: int = 0) -> str | None:
        """`_checkOwner();` / `_onlyCdp();` / `_requireCaller(x);` as a statement."""
        m = re.match(r"^\s*([A-Za-z_]\w*)\s*\(", stmt)
        if not m:
            return None
        name = m.group(1)
        if not any(p.search(name) for p in self.helpers):
            return None
        return f"inline: gate helper {name}()" if self._resolve_helper(name, chain, depth) else None

    def _helper_call_atom(self, s: str, form: str, chain: list[Decl], depth: int) -> str | None:
        """Is this single boolean term a call to a registered `inline_gate_helpers`
        helper, in the polarity that actually restricts the caller?

        `if (!_authorizedFor(x)) revert ...` and `if (_authorizedFor(x) ==
        false) revert ...` say "only continue when the helper is true" — the
        same shape as `if (msg.sender != x) revert`. `require(_authorizedFor(x),
        "...")` says the same with require's positive polarity — the mirror of
        `require(msg.sender == x)`. The opposite polarity in either form
        (`if (_authorizedFor(x)) revert`, `require(!_authorizedFor(x))`) is not
        a gate — it would block the authorized caller instead of everyone else.
        """
        s = s.strip()
        m = re.match(r"^!\s*([A-Za-z_]\w*)\s*\((.*)\)$", s)
        negated = m is not None
        if not m:
            m = re.match(r"^([A-Za-z_]\w*)\s*\((.*)\)\s*==\s*false$", s)
            negated = m is not None
        if not m:
            m = re.match(r"^([A-Za-z_]\w*)\s*\((.*)\)$", s)
            negated = False
        if not m:
            return None
        if (form == "revert") != negated:
            return None  # wrong polarity: does not unconditionally gate
        name = m.group(1)
        if not any(p.search(name) for p in self.helpers):
            return None
        if not self._resolve_helper(name, chain, depth):
            return None
        return f"inline: gate helper {name}(){' (negated)' if negated else ''}"

    def helper_call_rule(self, cond: str, form: str, chain: list[Decl], depth: int) -> str | None:
        """Does `cond` unconditionally gate via a registered helper CALL used
        inside an `if`/`require` condition, rather than as a bare statement?

        Mirrors `sender_auth_rule`'s boolean-structure handling exactly (same
        strict/weak operator per polarity, same "any one OR-branch that is a
        full gate is enough" rule) so `if (!p.exists || !_authorizedFor(p.owner))
        revert ...` (Cdp.withdraw's real shape — the non-auth OR-branch does
        not weaken the other one) is still recognized. A require's message
        argument is a top-level comma sibling of the boolean, not part of it.
        """
        main = split_top_level(cond, ",")
        s = " ".join((main[0] if main else cond).split())
        strict, weak = ("||", "&&") if form == "revert" else ("&&", "||")
        for operand in split_bool(s, strict):
            subs = split_bool(operand, weak)
            rules = [self._helper_call_atom(x, form, chain, depth) for x in subs]
            if all(rules) and rules:
                return rules[0]
        return None

    def modifier_gate(self, mod_name: str, chain: list[Decl]) -> tuple[bool, str]:
        """Is applying `mod_name` a caller gate? Name pattern AND body proof."""
        if not any(p.search(mod_name) for p in self.gate_mods):
            return False, ""
        key = (chain[0].name if chain else "", mod_name)
        if key in self._mod_cache:
            return self._mod_cache[key]
        if mod_name in self._in_flight:
            return False, ""   # cycle guard: modifier -> helper -> same modifier
        mod = self.find_modifier(chain, mod_name)
        if mod is None:
            self._mod_cache[key] = (False, "")
            self._finding(
                kind="unresolvable-gate-modifier",
                name=mod_name,
                where=(chain[0].rel if chain else "?"),
                detail="matches gate_modifiers but no declaration found in the inheritance chain "
                       "(an uninitialized remapping target? see the TOOLING warning)",
            )
            return self._mod_cache[key]
        mchain = self.index.mro(mod.owner) or chain
        self._in_flight.add(mod_name)
        try:
            rule = self.body_checks_sender(mod.body, mchain)
        finally:
            self._in_flight.discard(mod_name)
        if rule is None:
            self._mod_cache[key] = (False, "")
            self._finding(
                kind="modifier-named-like-a-gate-but-is-not",
                name=mod_name,
                where=f"{mod.file}:{mod.line}",
                detail="name matches gate_modifiers but the body never checks msg.sender",
            )
        else:
            self._mod_cache[key] = (True, f"modifier {mod_name} ({rule.split(':', 1)[-1].strip()})")
        return self._mod_cache[key]

    # -- the inline-prefix test ---------------------------------------------

    def inline_gate(self, fn: Func, chain: list[Decl], depth: int = 0) -> str | None:
        """A sender check among the first statements, before any write or call."""
        locals_seen = {
            m.group(3)
            for p in split_top_level(fn.params_raw)
            for m in [DECL_LOCAL_RE.match(" ".join(p.split()) + "=")]
            if m
        }
        storage_locals: set[str] = set()
        stmts = statements(fn.body)

        # One-level delegate: `return _foo(...);` / `_foo(...);` as the whole body.
        if depth == 0 and len(stmts) == 1:
            m = re.match(r"^(?:return\s+)?([A-Za-z_]\w*)\s*\(", stmts[0])
            if m:
                inner = self.find_function(chain, m.group(1))
                if inner is not None and inner is not fn:
                    rule = self.inline_gate(inner, chain, depth + 1)
                    if rule:
                        return f"{rule} (via one-level delegate to {inner.name}())"

        for stmt in stmts:
            flat = " ".join(stmt.split())
            cond, form = _condition_of(flat)
            if cond and _reverts(flat):
                rule = sender_auth_rule(cond, form)
                if rule:
                    return rule
                rule = self.helper_call_rule(cond, form, chain, depth)
                if rule:
                    return rule
            rule = self.helper_gate(flat, chain, depth)
            if rule:
                return rule

            dm = DECL_LOCAL_RE.match(flat)
            if dm:
                # A local declaration is inert for our purposes; remember the
                # name so a later write THROUGH it is judged correctly.
                locals_seen.add(dm.group(3))
                if dm.group(2) == "storage":
                    storage_locals.add(dm.group(3))
                continue

            am = ASSIGN_RE.match(flat)
            if am:
                target, path = am.group(1), am.group(2)
                if target not in locals_seen or (target in storage_locals and path):
                    return None  # state write reached before any gate
                continue
            if WRITE_RE.search(flat):
                return None
            if CAST_CALL_RE.search(flat) or LOW_LEVEL_RE.search(flat):
                return None  # recognizable external call reached before any gate
            mc = MEMBER_CALL_RE.search(flat)
            if mc and mc.group(1) not in locals_seen and mc.group(1) not in ("super", "abi", "type", "Math", "Clones", "SafeCast", "Strings"):
                owner = chain[0] if chain else None
                if owner and mc.group(1) in owner.state_vars:
                    return None  # call on a state-held contract handle
        return None

    def analyze(self, fn: Func, chain: list[Decl]) -> tuple[bool, str]:
        for mod_name in fn.modifiers:
            ok, rule = self.modifier_gate(mod_name, chain)
            if ok:
                return True, rule
        rule = self.inline_gate(fn, chain)
        if rule:
            return True, rule
        return False, ""


# ---------------------------------------------------------------------------
# Signatures
# ---------------------------------------------------------------------------


def abi_canonical_type(component: dict) -> str:
    t = component["type"]
    if t.startswith("tuple"):
        inner = ",".join(abi_canonical_type(c) for c in component.get("components", []))
        return "(" + inner + ")" + t[len("tuple") :]
    return t


def abi_signature(entry: dict) -> str:
    return entry["name"] + "(" + ",".join(abi_canonical_type(i) for i in entry.get("inputs", [])) + ")"


def source_param_types(params_raw: str, index: Index) -> tuple[list[str], bool]:
    """Canonical-ish ABI types from a source parameter list.

    SOURCE-ONLY LIMITATION (documented in the register's _README): a
    contract/interface type becomes `address`, an enum becomes `uint8`, a struct
    becomes `tuple` WITHOUT its component list, and an unknown name becomes
    `tuple`. That is not the real ABI signature, so register keys are matched on
    name+arity whenever any parameter is non-elementary. With `out/` present the
    exact ABI signature is used instead.
    """
    types, exact = [], True
    for p in split_top_level(params_raw):
        toks = [t for t in re.split(r"\s+", " ".join(p.split())) if t]
        toks = [t for t in toks if t not in ("memory", "storage", "calldata", "indexed")]
        if not toks:
            continue
        if len(toks) > 1 and toks[-1] == "payable":
            toks = toks[:-1]
        if len(toks) > 1 and re.match(r"^[A-Za-z_]\w*$", toks[-1]) and not ELEMENTARY_RE.match(toks[-1]):
            base = " ".join(toks[:-1])
        else:
            base = " ".join(toks)
        base = base.replace("payable", "").strip()
        suffix = ""
        am = re.match(r"^(.*?)((?:\[[^\]]*\])+)$", base)
        if am:
            base, suffix = am.group(1).strip(), am.group(2)
        if base in ("uint", "int"):
            base += "256"
        if ELEMENTARY_RE.match(base):
            types.append(base + suffix)
            continue
        short = base.split(".")[-1]
        kind = index.type_kind(short)
        if kind in ("contract", "interface"):
            types.append("address" + suffix)
        elif kind == "enum":
            types.append("uint8" + suffix)
        else:
            types.append("tuple" + suffix)
            exact = False
    return types, exact


def main_checkout() -> Path | None:
    """The main working tree, when this repo is a git WORKTREE.

    A worktree's `.git` is a file (`gitdir: <main>/.git/worktrees/<name>`) and
    submodule working trees are NOT checked out in it. The remapped OZ sources
    therefore exist only in the main checkout. Falling back to it keeps the
    gate's verdict identical in a worktree and in CI instead of silently
    resolving fewer base contracts.
    """
    dotgit = REPO / ".git"
    if not dotgit.is_file():
        return None
    try:
        text = dotgit.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not text.startswith("gitdir:"):
        return None
    gitdir = Path(text.split(":", 1)[1].strip())
    for parent in [gitdir] + list(gitdir.parents):
        if parent.name == ".git":
            return parent.parent
    return None


def resolve_remapping_roots() -> tuple[list[Path], list[str]]:
    """Library source roots from remappings.txt, plus the ones that are missing."""
    roots: list[Path] = []
    missing: list[str] = []
    remap = REPO / "remappings.txt"
    if not remap.is_file():
        return roots, missing
    fallback = main_checkout()
    for line in remap.read_text(encoding="utf-8").splitlines():
        if "=" not in line or line.strip().startswith("#"):
            continue
        rel = line.split("=", 1)[1].strip()
        if not rel:
            continue
        target = (REPO / rel).resolve()
        if target.is_dir():
            roots.append(target)
            continue
        if fallback is not None:
            alt = (fallback / rel).resolve()
            if alt.is_dir():
                roots.append(alt)
                continue
        missing.append(rel)
    return roots, missing


def find_artifact(name: str) -> Path | None:
    direct = OUT / f"{name}.sol" / f"{name}.json"
    if direct.exists():
        return direct
    for candidate in sorted(OUT.glob(f"*/{name}.json")):
        return candidate
    return None


# ---------------------------------------------------------------------------
# Deployed set
# ---------------------------------------------------------------------------


def deployed_set(index: Index, deploy_script: Path, register: dict):
    """DeployFullSystem's `new X(` set, transitively closed, +extra, -excluded."""
    hints: list[dict] = []
    seed: set[str] = set()
    if deploy_script.is_file():
        src = strip_comments_and_strings(deploy_script.read_text(encoding="utf-8", errors="replace"))
        for m in NEW_RE.finditer(src):
            seed.add(m.group(1).split(".")[-1])
        for m in CREATION_CODE_RE.finditer(src):
            seed.add(m.group(1).split(".")[-1])
    seed |= set(register.get("deployed_extra", {}))

    resolved: set[str] = set()
    queue = sorted(seed)
    while queue:
        name = queue.pop()
        if name in resolved:
            continue
        d = index.decl(name)
        if d is None or not d.is_contract:
            continue
        resolved.add(name)
        # Constructor bodies of INHERITED contracts run too, so scan the whole
        # chain. Constructors are not in `funcs` (only `function name(` is
        # matched), so the scan covers the entire declaration body.
        for base in index.mro(name):
            for m in list(base.scan(NEW_RE)) + list(base.scan(CREATION_CODE_RE)):
                child = m.group(1).split(".")[-1]
                if child not in resolved:
                    queue.append(child)
            whole = base.src
            for cm in base.scan(CLONES_RE):
                popen = whole.index("(", cm.end() - 1)
                close = match_close(whole, popen)
                arg = whole[popen + 1 : close if close > 0 else popen + 1]
                parts = split_top_level(re.sub(r"^address\s*\(|\)\s*$", "", arg.strip()).strip())
                ident = parts[0].strip() if parts else arg.strip()
                declared = base.state_vars.get(ident, "")
                inferred = declared.split(".")[-1] if declared else ""
                hints.append({
                    "contract": base.name,
                    "at": f"{base.rel}:{line_of(whole, cm.start())}",
                    "arg": ident,
                    "declared_type": declared or "?",
                    "inferred": inferred,
                })

    excluded = {k for k in register.get("exclude_contracts", {}) if not k.startswith("_")}
    final = {n for n in resolved if n not in excluded}
    # Only report a Clones hint that points at a type NOT in the deployed set.
    open_hints = [
        h for h in hints
        if h["inferred"] and index.type_kind(h["inferred"]) in ("contract",)
        and h["inferred"] not in final
    ]
    return final, sorted(resolved - final), hints, open_hints


# ---------------------------------------------------------------------------
# Mutator enumeration
# ---------------------------------------------------------------------------


def mutators_of(index: Index, name: str) -> list[tuple[Func, Decl]]:
    """external/public non-view/pure functions, most-derived definition wins."""
    chain = index.mro(name)
    picked: dict[tuple[str, int], tuple[Func, Decl]] = {}
    for d in chain:
        if d.kind in ("interface", "library"):
            continue
        for f in d.funcs:
            key = (f.name, f.arity)
            if key in picked:
                continue  # a more-derived definition already won
            if not f.has_body:
                continue  # abstract/interface declaration: keep looking
            if f.visibility not in ("external", "public"):
                picked[key] = (f, d)  # shadows a base's public def: not a mutator
                continue
            if f.mutability in ("view", "pure"):
                picked[key] = (f, d)
                continue
            picked[key] = (f, d)
    return [
        (f, d) for (f, d) in picked.values()
        if f.visibility in ("external", "public") and f.mutability not in ("view", "pure")
    ]


# ---------------------------------------------------------------------------
# Analysis
# ---------------------------------------------------------------------------


def analyze(index: Index, deploy_script: Path, register: dict, *, source_only: bool,
            only_contract: str | None = None):
    deployed, excluded_hit, clone_sites, clone_hints = deployed_set(index, deploy_script, register)
    if only_contract:
        deployed = {c for c in deployed if c == only_contract}

    ga = GateAnalyzer(index, register)

    surfaces = {k: v for k, v in register.get("standard_surfaces", {}).items() if not k.startswith("_")}
    by_design = {k: v for k, v in register.get("permissionless_by_design", {}).items() if not k.startswith("_")}
    waivers = {k: v for k, v in register.get("waivers", {}).items() if not k.startswith("_")}

    # Register lookup: exact key, plus a name+arity fallback for source-only
    # mode, where a struct/enum/contract parameter cannot be canonicalized.
    def loose(key: str) -> tuple[str, str, int] | None:
        """(contract, function, arity) — the name+arity form of a register key.

        `.*` and a top-level split, NOT `[^)]*`: an ABI-canonical key carries
        expanded tuples (`create((address,uint256),bytes32)`) and a character
        class that stops at the first `)` silently fails to parse it, which
        used to make every struct-parameter entry look STALE in source-only
        mode.
        """
        m = re.match(r"^([A-Za-z_]\w*)\.([A-Za-z_]\w*)\((.*)\)$", key)
        if not m:
            return None
        return (m.group(1), m.group(2), len(split_top_level(m.group(3))))

    exact_reg: dict[str, tuple[str, dict]] = {}
    loose_reg: dict[tuple[str, str, int], tuple[str, dict, str]] = {}
    for kind, table in (("permissionless_by_design", by_design), ("waivers", waivers)):
        for k, v in table.items():
            exact_reg[k] = (kind, v)
            lk = loose(k)
            if lk:
                loose_reg.setdefault(lk, (kind, v, k))
    used_keys: set[str] = set()
    stale: list[dict] = []

    rows: list[dict] = []
    counts = dict(contracts=0, mutators=0, guarded=0, standard=0, by_design=0, waived=0,
                  unclassified=0, abi_only=0, source_only=0)
    abi_mismatches: list[dict] = []

    for cname in sorted(deployed):
        chain = index.mro(cname)
        if not chain:
            continue
        counts["contracts"] += 1
        chain_names = {d.name for d in chain}
        muts = mutators_of(index, cname)

        # --- ABI cross-check -------------------------------------------------
        abi_sigs: dict[tuple[str, int], str] = {}
        art = None if source_only else find_artifact(cname)
        if art is not None:
            try:
                abi = json.loads(art.read_text(encoding="utf-8")).get("abi", [])
            except (OSError, json.JSONDecodeError):
                abi = []
            for e in abi:
                if e.get("type") != "function":
                    continue
                if e.get("stateMutability") not in ("nonpayable", "payable"):
                    continue
                sig = abi_signature(e)
                abi_sigs[(e["name"], len(e.get("inputs", [])))] = sig
            src_keys = {(f.name, f.arity) for f, _ in muts}
            for k, sig in sorted(abi_sigs.items()):
                if k not in src_keys:
                    counts["abi_only"] += 1
                    abi_mismatches.append({"contract": cname, "kind": "ABI-ONLY", "signature": sig})
            for f, d in muts:
                if (f.name, f.arity) not in abi_sigs:
                    counts["source_only"] += 1
                    abi_mismatches.append({
                        "contract": cname, "kind": "SOURCE-ONLY",
                        "signature": f"{f.name}/{f.arity}", "at": f"{f.file}:{f.line}",
                    })

        for f, d in sorted(muts, key=lambda fd: (fd[0].name, fd[0].arity)):
            counts["mutators"] += 1
            guarded, rule = ga.analyze(f, chain)
            types, exact = source_param_types(f.params_raw, index)
            abi_sig = abi_sigs.get((f.name, f.arity))
            sig = abi_sig or f"{f.name}({','.join(types)})"
            key = f"{cname}.{sig}"
            lkey = (cname, f.name, f.arity)
            row = {
                "contract": cname,
                "signature": sig,
                "key": key,
                "guarded": guarded,
                "gate_rule": rule,
                "defining_contract": d.name,
                "file": f.file,
                "line": f.line,
                "at": f"{f.file}:{f.line}",
                "payable": f.is_payable,
                "modifiers": f.modifiers,
                "mentions_msg_sender": bool(SENDER_ANY_RE.search(f.body)),
                "signature_is_abi_exact": bool(abi_sig) or exact,
            }

            # Exact key first. The name+arity fallback is used ONLY when an
            # exact match is impossible on one side or the other — either this
            # signature could not be canonicalized (source-only mode, a
            # struct/enum/contract parameter) or the register entry itself is
            # such an approximation. Restricting it that way is what keeps two
            # same-arity overloads from inheriting each other's rationale.
            row_exact = bool(abi_sig) or exact
            hit = exact_reg.get(key)
            hit_key = key
            if hit is None:
                lr = loose_reg.get(lkey)
                if lr is not None and (not row_exact or "tuple" in lr[2]):
                    hit, hit_key = (lr[0], lr[1]), lr[2]

            if guarded:
                counts["guarded"] += 1
                if hit is not None:
                    used_keys.add(hit_key)
                    stale.append({
                        "key": hit_key, "table": hit[0], "reason": "now GUARDED",
                        "detail": f"{rule} — delete the entry",
                        "at": row["at"],
                    })
                row["classification"] = "GUARDED"
                rows.append(row)
                continue

            # --- standard surfaces ------------------------------------------
            surface_hit = None
            for gname, g in surfaces.items():
                bases = g.get("bases", [])
                if bases and not (set(bases) & chain_names):
                    continue
                # `defined_by_base` additionally demands that the definition
                # which WON the inheritance walk is the standard base's own. A
                # repo override of `withdraw` does not inherit OZ's rationale:
                # it is new code, and it gets classified like new code.
                if g.get("defined_by_base") and d.name not in set(bases):
                    continue
                for s in g.get("signatures", []):
                    sm = loose(f"X.{s}")
                    if s == sig or (sm and sm[1] == f.name and sm[2] == f.arity):
                        surface_hit = gname
                        break
                if surface_hit:
                    break
            if surface_hit:
                counts["standard"] += 1
                row["classification"] = "STANDARD-SURFACE"
                row["group"] = surface_hit
                rows.append(row)
                continue

            if hit is not None:
                used_keys.add(hit_key)
                kind, meta = hit
                counts["by_design" if kind == "permissionless_by_design" else "waived"] += 1
                row["classification"] = "BY-DESIGN" if kind == "permissionless_by_design" else "WAIVED"
                row["rationale"] = meta
                rows.append(row)
                continue

            counts["unclassified"] += 1
            row["classification"] = "UNCLASSIFIED"
            rows.append(row)

    # Register entries that matched nothing at all.
    if not only_contract:
        for k in sorted(set(exact_reg) - used_keys):
            stale.append({
                "key": k, "table": exact_reg[k][0], "reason": "no such mutator",
                "detail": "function no longer exists, was renamed, or its contract left the deployed set",
                "at": "",
            })

    return {
        "deployed": sorted(deployed),
        "excluded": excluded_hit,
        "rows": rows,
        "counts": counts,
        "stale": stale,
        "abi_mismatches": abi_mismatches,
        "gate_findings": ga.findings,
        "clone_sites": clone_sites,
        "clone_hints": clone_hints,
    }


# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------

FIXTURE_CONTRACTS = r"""
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// Interfaces and libraries are never deployed and must be skipped entirely.
interface IThing {
    function iface_mutator(uint256 a) external;
}

library ThingLib {
    function lib_mutator(uint256 a) external returns (uint256) { return a; }
}

struct Reallocation {
    address venue;
    uint256 amount;
}

abstract contract Base {
    address public owner;
    address public cdp;
    mapping(address => bool) public isKeeper;
    mapping(address => uint256) public balances;
    uint256 public total;
    bool internal once;

    modifier onlyOwner() {
        _checkOwner();
        _;
    }

    modifier onlyRole(bytes32 role) {
        require(msg.sender == owner, "role");
        _;
    }

    /// `only`-prefixed but NOT a caller gate: this is the shape the body check
    /// exists to catch.
    modifier onlyOnce() {
        require(!once, "once");
        once = true;
        _;
    }

    modifier nonReentrant() { _; }
    modifier whenNotPaused() { _; }

    function _checkOwner() internal view {
        if (msg.sender != owner) revert("not owner");
    }

    /// BAD: inherited unguarded mutator defined on an abstract base.
    function baseUnguarded(uint256 amount) external {
        total = total + amount;
    }

    /// GOOD: guarded on the base, and NOT re-declared by the derived contract.
    function baseGuarded(uint256 amount) external onlyOwner {
        total = total + amount;
    }

    /// GOOD: guarded on the base — the derived contract overrides it WITHOUT
    /// the modifier, which must be judged BAD on the derived contract.
    function overriddenGuard(uint256 amount) external virtual onlyOwner {
        total = total + amount;
    }
}

contract Fixture is Base, IThing {
    /// BAD: the incident shape — external mutator, reentrancy guard only.
    function liquidate(uint256 positionId, address positionOwner) external nonReentrant {
        total = positionId + uint160(positionOwner);
    }

    /// BAD: nonReentrant + whenNotPaused are not caller gates.
    function twoNonGates(uint256 a) external nonReentrant whenNotPaused {
        total = a;
    }

    /// BAD: msg.sender is only a mapping KEY here.
    function keyedOnly(uint256 amount) external {
        balances[msg.sender] = balances[msg.sender] + amount;
    }

    /// BAD: `only`-named modifier whose body does not check the sender.
    function guardedByOnlyOnce(uint256 a) external onlyOnce {
        total = a;
    }

    /// BAD: public (not external) mutator.
    function publicMutator(uint256 a) public {
        total = a;
    }

    /// BAD: multi-line header, no gate.
    function multiLineHeader(
        uint256 a,
        address b
    )
        external
        payable
        returns (uint256 out)
    {
        total = a + uint160(b);
        out = total;
    }

    /// BAD: the derived re-declaration drops the base's modifier.
    function overriddenGuard(uint256 amount) external override {
        total = total + amount;
    }

    /// GOOD: inline sender check as the first statement.
    function inlineGate(uint256 a) external {
        if (msg.sender != cdp) revert("NotCdp");
        total = a;
    }

    /// GOOD: require-form inline check.
    function requireGate(uint256 a) external {
        require(msg.sender == cdp, "not engine");
        total = a;
    }

    /// GOOD: sender-keyed allow-list boolean.
    function keeperGate(uint256 a) external {
        if (!isKeeper[msg.sender]) revert("NotKeeper");
        total = a;
    }

    /// GOOD: one-level delegate to an internal that checks the sender.
    function delegated(uint256 a) external {
        return _delegatedImpl(a);
    }

    function _delegatedImpl(uint256 a) internal {
        if (msg.sender != cdp) revert("NotCdp");
        total = a;
    }

    /// GOOD: gate helper used INSIDE a condition (negated if/revert) rather
    /// than as a bare statement -- Cdp.withdraw's real shape:
    /// `if (!_authorizedFor(p.owner)) revert NotPositionOwner();`.
    function helperInIfNegation(uint256 a) external {
        if (!_authorizedFor(owner)) revert("NotAuthorized");
        total = a;
    }

    /// GOOD: same helper, require-form (`require(helper(...), "...")`).
    function helperInRequire(uint256 a) external {
        require(_authorizedFor(owner), "NotAuthorized");
        total = a;
    }

    /// GOOD: one-level function delegate INTO a helper-in-condition gate --
    /// Cdp.increaseDebt's real shape (both overloads forward to the shared
    /// `_increaseDebt`, which gates via `if (!_authorizedFor(p.owner))
    /// revert`).
    function helperTwoLevelDelegate(uint256 a) external {
        return _helperTwoLevelImpl(a);
    }

    function _helperTwoLevelImpl(uint256 a) internal {
        if (!_authorizedFor(owner)) revert("NotAuthorized");
        total = a;
    }

    function _authorizedFor(address who) internal view returns (bool) {
        return msg.sender == who;
    }

    /// BAD: the helper matches `inline_gate_helpers` and is used in a
    /// condition exactly like `helperInIfNegation`, but its body never
    /// checks the sender -- must still be UNGUARDED (and reported as
    /// `gate-helper-without-sender-check`, same as the statement-form case).
    function badHelperInIf(uint256 a) external {
        if (!_authNoop(owner)) revert("NotAuthorized");
        total = a;
    }

    function _authNoop(address who) internal pure returns (bool) {
        return who != address(0);
    }

    /// BAD: CONDITIONAL sender check. The revert fires only when `flag` is
    /// also true, so the ordinary path is wide open. This is
    /// Auction.buySuppliedMBRN:771 and DeploymentVaultUSDe.startCooldown:69.
    function conditionalGate(uint256 a, bool flag) external {
        if (flag && msg.sender != cdp) revert("SelfCallRequired");
        total = a;
    }

    /// BAD: the require-form twin — an `||` escape hatch round the check.
    function conditionalRequire(uint256 a, bool flag) external {
        require(flag || msg.sender == cdp, "nope");
        total = a;
    }

    /// GOOD: multi-principal allow-list, revert form. Reverts unless the
    /// caller is one of the two named principals.
    function twoPrincipals(uint256 a) external {
        if (msg.sender != cdp && msg.sender != owner) revert("NotAuthorized");
        total = a;
    }

    /// GOOD: multi-principal allow-list, require form.
    function twoPrincipalsRequire(uint256 a) external {
        require(msg.sender == cdp || msg.sender == owner, "NotAuthorized");
        total = a;
    }

    /// GOOD: extra revert conditions OR-ed in only make it stricter.
    function orMoreReverts(uint256 a) external {
        if (a == 0 || msg.sender != cdp) revert("NotCdp");
        total = a;
    }

    /// GOOD: modifier with arguments.
    function roleGate(uint256 a) external onlyRole(bytes32("MINTER")) {
        total = a;
    }

    /// GOOD: not a mutator.
    function readOnly() external view returns (uint256) { return total; }
    function purely(uint256 a) external pure returns (uint256) { return a; }

    /// GOOD (invisible): commented out, and inside a string literal.
    /// function commentedOutMutator(uint256 a) external { total = a; }
    function stringLiteral() external view returns (string memory) {
        return "function hiddenMutator(uint256 a) external { }";
    }

    function iface_mutator(uint256 a) external onlyOwner { total = a; }

    /// Struct-parameter probe: the register keys this in ABI-canonical form,
    /// which source-only mode cannot reproduce (it sees `tuple`). It must still
    /// match on name+arity -- and must NOT be reported STALE.
    function structParam(Reallocation calldata r, bytes32 salt) external {
        total = r.amount + uint256(salt);
    }

    /// Standard-surface probe: only classified when the OZ base is inherited.
    function transfer(address to, uint256 amount) external returns (bool) {
        balances[to] = balances[to] + amount;
        return true;
    }
}

contract NotDeployed {
    uint256 public x;
    function neverReached(uint256 a) external { x = a; }
}
"""

FIXTURE_DEPLOY = """
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {Fixture} from "../contracts/Fixture.sol";
contract DeployFixture {
    function run() external {
        new Fixture();
    }
}
"""

FIXTURE_REGISTER = {
    "gate_modifiers": ["^only[A-Z_]", "^requiresAuth$", "^auth$", "^whenCalledBy"],
    "inline_gate_helpers": ["^_only", "^_require.*(Caller|Auth|Owner|Gov)", "^_check(Owner|Role|Auth)", "^_auth"],
    "deployed_extra": {},
    "exclude_contracts": {},
    "standard_surfaces": {
        "erc20": {
            "bases": ["ERC20"],
            "rationale": "self-keyed / allowance-gated",
            "signatures": ["transfer(address,uint256)"],
        }
    },
    "permissionless_by_design": {
        "Fixture.keyedOnly(uint256)": {"rationale": "fixture", "preconditions": "fixture"},
        "Fixture.structParam((address,uint256),bytes32)": {"rationale": "fixture", "preconditions": "fixture"},
    },
    "waivers": {},
}

EXPECTED_BAD = {
    "Fixture.liquidate(uint256,address)",
    "Fixture.twoNonGates(uint256)",
    "Fixture.guardedByOnlyOnce(uint256)",
    "Fixture.publicMutator(uint256)",
    "Fixture.multiLineHeader(uint256,address)",
    "Fixture.overriddenGuard(uint256)",
    "Fixture.baseUnguarded(uint256)",
    "Fixture.transfer(address,uint256)",
    "Fixture.conditionalGate(uint256,bool)",
    "Fixture.conditionalRequire(uint256,bool)",
    "Fixture.badHelperInIf(uint256)",
}
EXPECTED_GOOD = {
    "Fixture.inlineGate(uint256)",
    "Fixture.requireGate(uint256)",
    "Fixture.keeperGate(uint256)",
    "Fixture.delegated(uint256)",
    "Fixture.roleGate(uint256)",
    "Fixture.baseGuarded(uint256)",
    "Fixture.iface_mutator(uint256)",
    "Fixture.twoPrincipals(uint256)",
    "Fixture.twoPrincipalsRequire(uint256)",
    "Fixture.orMoreReverts(uint256)",
    "Fixture.helperInIfNegation(uint256)",
    "Fixture.helperInRequire(uint256)",
    "Fixture.helperTwoLevelDelegate(uint256)",
}
MUST_NOT_APPEAR = {
    "Fixture.readOnly()",
    "Fixture.purely(uint256)",
    "Fixture.commentedOutMutator(uint256)",
    "Fixture.hiddenMutator(uint256)",
    "Fixture.stringLiteral()",
    "IThing.iface_mutator(uint256)",
    "ThingLib.lib_mutator(uint256)",
    "NotDeployed.neverReached(uint256)",
}


def _run_fixture(register: dict, tmp: Path):
    (tmp / "contracts").mkdir(parents=True, exist_ok=True)
    (tmp / "script").mkdir(parents=True, exist_ok=True)
    (tmp / "contracts" / "Fixture.sol").write_text(FIXTURE_CONTRACTS, encoding="utf-8")
    (tmp / "script" / "DeployFixture.s.sol").write_text(FIXTURE_DEPLOY, encoding="utf-8")
    index = Index([tmp / "contracts"])
    return analyze(index, tmp / "script" / "DeployFixture.s.sol", register, source_only=True)


def self_test() -> int:
    """Assert the detector still trips on every known-bad shape.

    A classification gate that degrades into a no-op reports green forever,
    which is strictly worse than having no gate. Fixtures are inline (no build,
    no artifacts) so this runs anywhere in well under a second.
    """
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        rep = _run_fixture(FIXTURE_REGISTER, tmp)
        keys = {r["key"]: r for r in rep["rows"]}

        for k in sorted(MUST_NOT_APPEAR):
            if k in keys:
                failures.append(f"NOT A MUTATOR but enumerated: {k}")

        for k in sorted(EXPECTED_BAD):
            r = keys.get(k)
            if r is None:
                failures.append(f"MISSING from the mutator set (parser regression): {k}")
            elif r["guarded"]:
                failures.append(f"FALSE GUARDED (gate detector too loose): {k} via {r['gate_rule']}")

        for k in sorted(EXPECTED_GOOD):
            r = keys.get(k)
            if r is None:
                failures.append(f"MISSING from the mutator set (parser regression): {k}")
            elif not r["guarded"]:
                failures.append(f"FALSE UNGUARDED (gate detector too strict): {k}")

        # `transfer` must NOT get the ERC20 free pass: the fixture hand-rolls it
        # and does not inherit OZ's ERC20.
        t = keys.get("Fixture.transfer(address,uint256)")
        if t is not None and t.get("classification") == "STANDARD-SURFACE":
            failures.append("standard-surface applied to a hand-rolled transfer() (base not inherited)")

        # The `onlyOnce` modifier must be reported as named-like-a-gate-but-not.
        if not any(f["kind"] == "modifier-named-like-a-gate-but-is-not" and f["name"] == "onlyOnce"
                   for f in rep["gate_findings"]):
            failures.append("onlyOnce was not reported as an only*-named non-gate")

        # Register logic: by-design entry consumed, unclassified remain, exit 1.
        by_design = {r["key"] for r in rep["rows"] if r.get("classification") == "BY-DESIGN"}
        if by_design != {"Fixture.keyedOnly(uint256)", "Fixture.structParam(tuple,bytes32)"}:
            failures.append(f"permissionless_by_design entries were not applied as expected: {sorted(by_design)}")
        if rep["counts"]["unclassified"] == 0:
            failures.append("register logic: unclassified mutators did not fail the gate")
        if rep["stale"]:
            failures.append(f"register logic: unexpected stale entries {[s['key'] for s in rep['stale']]}")

        # Stale: an entry for a function that does not exist.
        reg2 = json.loads(json.dumps(FIXTURE_REGISTER))
        reg2["waivers"]["Fixture.goneAway(uint256)"] = {"why_tolerated": "x", "closes": "y", "ref": "z"}
        rep2 = _run_fixture(reg2, tmp)
        if not any(s["key"] == "Fixture.goneAway(uint256)" and s["reason"] == "no such mutator"
                   for s in rep2["stale"]):
            failures.append("register logic: a waiver for a non-existent function was not STALE")

        # Stale: an entry for a function that is now GUARDED.
        reg3 = json.loads(json.dumps(FIXTURE_REGISTER))
        reg3["waivers"]["Fixture.inlineGate(uint256)"] = {"why_tolerated": "x", "closes": "y", "ref": "z"}
        rep3 = _run_fixture(reg3, tmp)
        if not any(s["key"] == "Fixture.inlineGate(uint256)" and s["reason"] == "now GUARDED"
                   for s in rep3["stale"]):
            failures.append("register logic: a waiver on a now-GUARDED function was not STALE")

        # Standard surface applies once the OZ base IS inherited.
        reg4 = json.loads(json.dumps(FIXTURE_REGISTER))
        reg4["standard_surfaces"]["erc20"]["bases"] = ["Base"]
        rep4 = _run_fixture(reg4, tmp)
        t4 = {r["key"]: r for r in rep4["rows"]}.get("Fixture.transfer(address,uint256)")
        if t4 is None or t4.get("classification") != "STANDARD-SURFACE":
            failures.append("standard-surface group did NOT apply when its base is inherited")

    if failures:
        print("SELF-TEST FAIL: the unguarded-mutator detector has regressed.\n")
        for f in failures:
            print(f"  {f}")
        print("\nDo NOT fix this by editing the fixture or loosening the register —")
        print("fix the detector. The fixture IS the specification of the gate.")
        return 1

    print(f"SELF-TEST OK: {len(EXPECTED_BAD)} known-bad shapes flagged, "
          f"{len(EXPECTED_GOOD)} known-good shapes not flagged, "
          f"{len(MUST_NOT_APPEAR)} non-mutators excluded")
    print("SELF-TEST OK: register logic — by-design applied, unclassified fatal, "
          "stale (missing + now-guarded) detected, standard-surface base-gated")
    return 0


# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", action="store_true", help="machine-readable dump of every unguarded mutator")
    ap.add_argument("--dump-unclassified", action="store_true", help="print ready-to-paste register stubs")
    ap.add_argument("--self-test", action="store_true", help="assert the gate still trips on the known-bad fixtures")
    ap.add_argument(
        "--source-only",
        action="store_true",
        help="skip the ABI cross-check — no compiled artifacts, no build needed. Runs in ~1s, "
             "so it is safe from an edit-time hook. Cannot canonicalize struct/enum/contract "
             "parameter types, so register keys are matched on name+arity for those.",
    )
    ap.add_argument(
        "--allow-stale-abi",
        action="store_true",
        help="downgrade an ABI/source mismatch to a warning (the committed out/ is often stale locally; "
             "in CI this runs right after a fresh build, so there it must match)",
    )
    ap.add_argument("--verbose", action="store_true", help="per-function gate rule, clone sites, modifier audit")
    ap.add_argument("--contract", default=None, help="restrict to one deployed contract")
    args = ap.parse_args()

    if args.self_test:
        return self_test()

    if not OUT.is_dir() and not args.source_only:
        print("[unguarded-mutators] out/ not found — run `forge build` first, or pass "
              "--source-only to skip the ABI completeness cross-check.", file=sys.stderr)
        return 2

    try:
        register = json.loads(REGISTER_PATH.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        print(f"[unguarded-mutators] cannot read {REGISTER_PATH}: {exc}", file=sys.stderr)
        return 2

    lib_roots, missing_roots = resolve_remapping_roots()
    if missing_roots and not args.source_only:
        print("[unguarded-mutators] WARNING: remapping target(s) not present — base "
              "contracts declared there cannot be resolved, so their inherited mutators "
              "and modifiers are INVISIBLE to the source walk:", file=sys.stderr)
        for r in missing_roots:
            print(f"    {r}", file=sys.stderr)
        print("    run `git submodule update --init --recursive`. (The ABI cross-check is "
              "what catches the resulting parser misses; in CI the submodules are checked "
              "out, so this warning should never appear there.)", file=sys.stderr)

    index = Index([CONTRACTS], lib_roots)
    rep = analyze(index, DEPLOY_SCRIPT, register, source_only=args.source_only,
                  only_contract=args.contract)

    c = rep["counts"]
    unclassified = [r for r in rep["rows"] if r.get("classification") == "UNCLASSIFIED"]
    unguarded = [r for r in rep["rows"] if not r["guarded"]]
    abi_fatal = rep["abi_mismatches"] and not args.source_only and not args.allow_stale_abi

    if args.dump_unclassified:
        print("  // paste into scripts/unguarded-mutators.json — do NOT invent a")
        print("  // rationale; if the code does not make it evident, leave it in")
        print("  // _pending_classification so the gate stays red.")
        print('  "_pending_classification": [')
        for r in unclassified:
            print(f'    {{"key": {json.dumps(r["key"])}, "at": {json.dumps(r["at"])}, '
                  f'"defining_contract": {json.dumps(r["defining_contract"])}, "note": ""}},')
        print("  ],")
        print('  "permissionless_by_design": {')
        for r in unclassified:
            print(f'    {json.dumps(r["key"])}: {{"rationale": "", "preconditions": ""}},')
        print("  }")
        return 0

    if args.json:
        print(json.dumps({
            "counts": c,
            "deployed": rep["deployed"],
            "excluded": rep["excluded"],
            "unguarded": [
                {
                    "contract": r["contract"], "signature": r["signature"], "key": r["key"],
                    "file": r["file"], "line": r["line"],
                    "defining_contract": r["defining_contract"],
                    "classification": r["classification"],
                    "keyed_on_msg_sender": r["mentions_msg_sender"],
                    "payable": r["payable"], "modifiers": r["modifiers"],
                    "signature_is_abi_exact": r["signature_is_abi_exact"],
                }
                for r in unguarded
            ],
            "stale": rep["stale"],
            "abi_mismatches": rep["abi_mismatches"],
            "gate_findings": rep["gate_findings"],
            "clone_hints": rep["clone_hints"],
        }, indent=2))
        return 1 if (unclassified or rep["stale"] or abi_fatal) else 0

    if args.source_only:
        # Terse: this runs from an edit-time hook, where a wall of text is worse
        # than no text. Silence on success.
        if not unclassified and not rep["stale"]:
            return 0
        print("[unguarded-mutators] state-mutating external function(s) with NO caller gate "
              "and no classification:")
        for r in unclassified[:12]:
            print(f"  {r['key']}")
            print(f"      {r['at']}  (defined on {r['defining_contract']})")
        if len(unclassified) > 12:
            print(f"  ... and {len(unclassified) - 12} more")
        for s in rep["stale"][:6]:
            print(f"  STALE register entry: {s['key']} — {s['reason']}")
        print("  -> classify each in scripts/unguarded-mutators.json under")
        print("     `permissionless_by_design` (self-keyed / evident from NatSpec) or")
        print("     `waivers` (why tolerated + what closes it), or add a caller gate.")
        print("     A split-off organ keeps the caller set it had before the split")
        print("     (change-control N12): LiquidationEngine.liquidate shipped")
        print("     permissionless while the solvency gate stayed on Cdp.liquidate.")
        return 1

    print("=" * 78)
    print("UNGUARDED-MUTATOR CLASSIFICATION GATE")
    print("=" * 78)
    print(f"  deployed contracts analyzed             : {c['contracts']}")
    print(f"  state-mutating external functions       : {c['mutators']}")
    print(f"  guarded (recognized caller gate)        : {c['guarded']}")
    print(f"  standard surface (ERC20/4626/721/AC)    : {c['standard']}")
    print(f"  permissionless by design (register)     : {c['by_design']}")
    print(f"  waived (accepted-red defect register)   : {c['waived']}")
    print(f"  UNCLASSIFIED                            : {c['unclassified']}")
    print(f"  STALE register entries                  : {len(rep['stale'])}")
    if not args.source_only:
        print(f"  ABI cross-check mismatches              : "
              f"{c['abi_only']} ABI-ONLY / {c['source_only']} SOURCE-ONLY")
    print()

    if rep["excluded"]:
        print(f"  excluded by register: {', '.join(rep['excluded'])}")
        print()

    if args.verbose:
        print("-" * 78)
        print("GUARDED — which rule matched")
        print("-" * 78)
        for r in rep["rows"]:
            if r["guarded"]:
                print(f"  {r['key']}")
                print(f"      {r['gate_rule']}   [{r['at']}]")
        print()
        if rep["clone_sites"]:
            print("-" * 78)
            print(f"CLONE SITES — {len(rep['clone_sites'])} `Clones.clone*` call(s)")
            print("-" * 78)
            for h in rep["clone_sites"]:
                print(f"  {h['at']}  clones `{h['arg']}` (declared {h['declared_type']})")
            print()

    if rep["gate_findings"]:
        print("-" * 78)
        print(f"ADVISORY — {len(rep['gate_findings'])} gate-shaped name(s) that do NOT check the sender")
        print("-" * 78)
        print("  A name is not a gate. These are listed so the register's")
        print("  `gate_modifiers` / `inline_gate_helpers` patterns cannot buy a free")
        print("  pass for something that never reads msg.sender.")
        for f in rep["gate_findings"]:
            print(f"  ! {f['name']}  [{f['where']}]")
            print(f"      {f['kind']}: {f['detail']}")
        print()

    if rep["clone_hints"]:
        print("-" * 78)
        print(f"HINT — {len(rep['clone_hints'])} clone implementation(s) not in the deployed set")
        print("-" * 78)
        print("  A `Clones.clone(impl)` target is a DEPLOYED contract even though no")
        print("  `new` expression names it. Add it to `deployed_extra`.")
        for h in rep["clone_hints"]:
            print(f"  ? {h['inferred']}  cloned at {h['at']} from `{h['arg']}`")
        print()

    if rep["abi_mismatches"]:
        label = "WARNING" if (args.allow_stale_abi or args.source_only) else "FAIL"
        print("-" * 78)
        print(f"{label} — {len(rep['abi_mismatches'])} ABI/source mismatch(es)")
        print("-" * 78)
        print("  ABI-ONLY    = the compiled ABI has a nonpayable/payable function the")
        print("                source parser did not resolve => PARSER MISS, fail closed.")
        print("  SOURCE-ONLY = the parser resolved a mutator the ABI does not have =>")
        print("                stale artifacts, or a mis-parse.")
        print("  The committed out/ can lag the source on a feature branch; in CI this")
        print("  step runs right after a fresh build, so there they MUST match.")
        print("  --allow-stale-abi downgrades this to a warning for local use.")
        for m in rep["abi_mismatches"][:40]:
            where = f"  [{m['at']}]" if m.get("at") else ""
            print(f"  {m['kind']:<12} {m['contract']}.{m['signature']}{where}")
        if len(rep["abi_mismatches"]) > 40:
            print(f"  ... and {len(rep['abi_mismatches']) - 40} more")
        print()

    if rep["stale"]:
        print("-" * 78)
        print(f"FAIL — {len(rep['stale'])} STALE register entry/entries")
        print("-" * 78)
        print("  The register cannot rot: an entry whose function is gone, or which is")
        print("  now GUARDED, must be DELETED. That deletion is how the defect closes.")
        for s in rep["stale"]:
            print(f"  ! {s['key']}   [{s['table']}]")
            print(f"      {s['reason']}: {s['detail']}")
        print()

    if unclassified:
        print("-" * 78)
        print(f"FAIL — {len(unclassified)} unguarded mutator(s) with no classification")
        print("-" * 78)
        print("  Each of these is an external state-mutating function with NO recognized")
        print("  caller gate. That may be correct (a self-keyed user entrypoint) or it may")
        print("  be the next LiquidationEngine.liquidate. The gate cannot tell — a HUMAN")
        print("  must, and record the answer in scripts/unguarded-mutators.json under")
        print("  `permissionless_by_design` (rationale + preconditions) or `waivers`")
        print("  (why_tolerated + closes + ref). `--dump-unclassified` prints the stubs.")
        for r in unclassified:
            defined = "" if r["defining_contract"] == r["contract"] else f"  (defined on {r['defining_contract']})"
            print(f"\n  ? {r['key']}{defined}")
            print(f"      at            : {r['at']}")
            if r["modifiers"]:
                print(f"      modifiers     : {', '.join(r['modifiers'])}   <-- none is a caller gate")
            print(f"      msg.sender    : {'referenced (key or value, not a gate)' if r['mentions_msg_sender'] else 'never referenced'}")
            if not r["signature_is_abi_exact"]:
                print("      signature     : source-only approximation (non-elementary parameter)")
        print()

    if unclassified or rep["stale"] or abi_fatal:
        print("=" * 78)
        print("RESULT: FAIL")
        print("=" * 78)
        return 1

    print("=" * 78)
    print("RESULT: PASS — every unguarded state-mutating external function is classified.")
    print("=" * 78)
    return 0


if __name__ == "__main__":
    sys.exit(main())
