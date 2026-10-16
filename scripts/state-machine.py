#!/usr/bin/env python3
"""State-machine registry for membrane-solidity + membrane-app: check it against code, render it.

The registry (specs/state-machine/machines.json) is the single source. The doc
(specs/state-machine/STATE_MACHINE.md) carries a generated block rendered from it.

  scripts/state-machine.py check [--app DIR] [--strict]
      Fails (exit 1) when:
        - a CURRENT transition trigger `Contract.fn` has no external/public `function fn(` in source
        - a `path#symbol` ref names a missing file or a symbol absent from that file
        - a transition names a state its machine does not declare
        - the generated block of STATE_MACHINE.md differs from `render` output
      Reports (fails only with --strict):
        - ASSUMED triggers that now exist in source (promote to CURRENT). An ASSUMED transition
          with `"modifies": true` is a planned change to an EXISTING function: its trigger must
          exist, and it is never reported for promotion.
        - external/public mutating functions of in-scope contracts that are neither a
          trigger nor matched by an `exclusions` pattern (unmodeled)
      `app:` refs and triggers are checked only when --app points at a membrane-app clone.
  scripts/state-machine.py render     rewrite the generated block of STATE_MACHINE.md
  scripts/state-machine.py coverage   list every in-scope mutating function and its machine(s)

Root override for tests: STATE_MACHINE_ROOT=<repo root>. STATE_MACHINE_REG=<file> checks another
registry file (a draft fragment) and skips the doc-drift check.
"""
from __future__ import annotations

import fnmatch
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(os.environ.get("STATE_MACHINE_ROOT") or Path(__file__).resolve().parent.parent)
REG = Path(os.environ.get("STATE_MACHINE_REG") or ROOT / "specs/state-machine/machines.json")
DOC = ROOT / "specs/state-machine/STATE_MACHINE.md"
BEGIN, END = "<!-- BEGIN GENERATED: scripts/state-machine.py render -->", "<!-- END GENERATED -->"
STATUSES = {"CURRENT", "ASSUMED"}
TRIGGER = re.compile(r"^([A-Z][A-Za-z0-9_]*)\.([a-zA-Z_][A-Za-z0-9_]*)$")
FUNC = re.compile(r"\bfunction\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)([^{;]*)[{;]", re.S)
SKIP_DIRS = {"mocks", "mock", "test", "interfaces", "invariants"}


def die(msg: str) -> None:
    print(f"state-machine: {msg}", file=sys.stderr)
    sys.exit(2)


def load() -> dict:
    if not REG.exists():
        die(f"registry not found: {REG}")
    try:
        reg = json.loads(REG.read_text(encoding="utf-8"))
    except ValueError as e:
        die(f"{REG.relative_to(ROOT)} is not valid JSON: {e}")
    if not isinstance(reg, dict) or not isinstance(reg.get("machines"), list):
        die("registry must be an object with a `machines` list")
    return reg


def strip_comments(src: str) -> str:
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


DECL = re.compile(r"^\s*(?:abstract\s+)?(contract|library|interface)\s+([A-Za-z_][A-Za-z0-9_]*)[^{]*\{", re.M)


def blocks(src: str) -> dict[str, tuple[str, str]]:
    """Top-level declarations in comment-stripped source: name -> (kind, body text)."""
    out: dict[str, tuple[str, str]] = {}
    for m in DECL.finditer(src):
        depth, i = 1, m.end()
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out.setdefault(m.group(2), (m.group(1), src[m.end():i]))
    return out


def contract_files() -> dict[str, Path]:
    """Map contract name -> source file, for every `contract|abstract contract|library X` in contracts/."""
    out: dict[str, Path] = {}
    for f in sorted((ROOT / "contracts").rglob("*.sol")):
        if SKIP_DIRS & set(p.lower() for p in f.relative_to(ROOT / "contracts").parts[:-1]):
            continue
        for name, (kind, _) in blocks(strip_comments(f.read_text(encoding="utf-8"))).items():
            if kind != "interface":
                out.setdefault(name, f)
    return out


def mutating_functions(f: Path, name: str | None = None) -> dict[str, bool]:
    """name -> True if external/public and not view/pure (False if it exists but is internal/view).

    With `name`, only functions declared in that contract's own body count (not an
    interface or another contract that shares the file)."""
    fns: dict[str, bool] = {}
    src = strip_comments(f.read_text(encoding="utf-8"))
    if name is not None:
        src = blocks(src).get(name, ("", ""))[1]
    for m in FUNC.finditer(src):
        mods = m.group(3)
        vis = re.search(r"\b(external|public)\b", mods) is not None
        ro = re.search(r"\b(view|pure)\b", mods) is not None
        fns[m.group(1)] = fns.get(m.group(1), False) or (vis and not ro)
    return fns


def resolve_ref(ref: str, app: Path | None) -> str | None:
    """Return an error string, or None if the ref resolves (or is not checkable here)."""
    base = ROOT
    if ref.startswith("app:"):
        if app is None:
            return None
        base, ref = app, ref[4:]
    elif ref.startswith(("board:", "doc:", "commit:")):
        return None
    path, _, sym = ref.partition("#")
    path = path.split(":", 1)[0]
    f = base / path
    if not f.is_file():
        return f"ref {ref!r}: file not found"
    if sym and re.search(rf"(?<![A-Za-z0-9_]){re.escape(sym)}(?![A-Za-z0-9_])",
                         f.read_text(encoding="utf-8", errors="replace")) is None:
        return f"ref {ref!r}: symbol {sym!r} not in {path}"
    return None


def items(reg: dict):
    for m in reg["machines"]:
        for s in m.get("states", []):
            yield m, "state", s
        for t in m.get("transitions", []):
            yield m, "transition", t


def check(reg: dict, app: Path | None, strict: bool) -> int:
    errs, warns = [], []
    files = contract_files()
    cache: dict[str, dict[str, bool]] = {}

    def fns(c: str) -> dict[str, bool]:
        if c not in cache:
            cache[c] = mutating_functions(files[c], c) if c in files else {}
        return cache[c]

    seen_ids = set()
    for m in reg["machines"]:
        mid = m.get("id", "?")
        if mid in seen_ids:
            errs.append(f"machine id {mid!r} is declared twice")
        seen_ids.add(mid)
        declared = {s.get("id") for s in m.get("states", [])}
        for t in m.get("transitions", []):
            for end in (t.get("from"), t.get("to")):
                if end not in declared and end not in ("[*]",):
                    errs.append(f"{mid}: transition {t.get('from')}->{t.get('to')} names undeclared state {end!r}")
    ids = {m.get("id") for m in reg["machines"]}
    for m in reg["machines"]:
        declared = {s.get("id") for s in m.get("states", [])}
        doms = {d.get("id") for d in reg.get("domains", [])}
        if doms and m.get("domain") not in doms:
            errs.append(f"{m.get('id')}: domain {m.get('domain')!r} is not declared in `domains`")
        for c in m.get("couplings", []):
            if c.get("state") not in declared:
                errs.append(f"{m.get('id')}: coupling names undeclared state {c.get('state')!r}")
            if c.get("target") not in ids:
                errs.append(f"{m.get('id')}: coupling target {c.get('target')!r} is not a machine id")
    for row in reg.get("seam", []):
        for key in ("app", "contract"):
            v = row.get(key, "")
            if v.startswith("app:") and (e := resolve_ref(v, app)):
                errs.append(f"seam: {e}")
        tm = TRIGGER.match(row.get("contract", ""))
        if tm and row.get("status") != "MISSING-IN-CONTRACT" and not fns(tm.group(1)).get(tm.group(2)):
            errs.append(f"seam: {row['contract']} is not an external mutating function (mark MISSING-IN-CONTRACT?)")
        if tm and row.get("status") == "MISSING-IN-CONTRACT" and fns(tm.group(1)).get(tm.group(2)):
            warns.append(f"seam: {row['contract']} now exists in source — update its status")
    for m, kind, it in items(reg):
        mid, label = m.get("id", "?"), it.get("id") or f"{it.get('from')}->{it.get('to')}"
        st = it.get("status")
        if st not in STATUSES:
            errs.append(f"{mid}: {kind} {label}: status {st!r} not in {sorted(STATUSES)}")
        if st == "ASSUMED" and not it.get("basis"):
            errs.append(f"{mid}: {kind} {label}: ASSUMED needs a `basis`")
        for ref in [it.get("ref")] if it.get("ref") else []:
            if (e := resolve_ref(ref, app)):
                errs.append(f"{mid}: {kind} {label}: {e}")
        if kind != "transition":
            continue
        trig = it.get("trigger", "")
        if trig.startswith("app:"):
            if (e := resolve_ref(trig, app)):
                errs.append(f"{mid}: {label}: trigger {e}")
            continue
        tm = TRIGGER.match(trig)
        if not tm:
            continue  # time / price-move / deploy-script / user action: not code-checkable
        c, fn = tm.groups()
        exists = fns(c).get(fn)
        if st == "ASSUMED" and it.get("modifies"):
            if not exists:
                errs.append(f"{mid}: {label}: ASSUMED change `modifies` {trig}, which does not exist in source")
            continue
        if st == "CURRENT" and not exists:
            why = "contract not found" if c not in files else (
                "function not found" if fn not in fns(c) else "function is internal or view/pure")
            errs.append(f"{mid}: {label}: CURRENT trigger {trig} — {why}")
        elif st == "ASSUMED" and exists:
            warns.append(f"{mid}: {label}: ASSUMED trigger {trig} now exists in source — promote to CURRENT")
    unmodeled = coverage(reg, files)[1]
    universe = [f"{c}.{fn}" for c in reg.get("scope", []) if c in files
                for fn, mut in mutating_functions(files[c], c).items() if mut]
    for e in reg.get("exclusions", []):
        if not any(fnmatch.fnmatchcase(n, e.get("pattern", "")) for n in universe):
            warns.append(f"exclusion {e.get('pattern')!r} matches no in-scope mutating function (stale?)")
    warns += [f"unmodeled: {u} (add a transition or an `exclusions` pattern)" for u in unmodeled]
    if DOC.exists() and not os.environ.get("STATE_MACHINE_REG"):
        text = DOC.read_text(encoding="utf-8")
        if BEGIN not in text or END not in text:
            errs.append(f"{DOC.relative_to(ROOT)}: generated-block markers missing")
        elif text.split(BEGIN, 1)[1].split(END, 1)[0] != "\n" + render_block(reg) + "\n":
            errs.append(f"{DOC.relative_to(ROOT)}: generated block is stale — run scripts/state-machine.py render")
        for path, content in render_domains(reg).items():
            if not path.exists() or path.read_text(encoding="utf-8") != content:
                errs.append(f"{path.relative_to(ROOT)}: generated page is stale — run scripts/state-machine.py render")
    for w in warns:
        print(f"WARN {w}")
    for e in errs:
        print(f"FAIL {e}")
    n = sum(1 for _ in items(reg))
    nc = sum(1 for _, _, it in items(reg) if it.get("status") == "CURRENT")
    if errs or (strict and warns):
        print(f"state-machine: {len(errs)} error(s), {len(warns)} warning(s)")
        print("How to fix: a renamed or removed function -> update its trigger/ref in "
              "specs/state-machine/machines.json (or mark the item ASSUMED with a basis, or delete it); "
              "then run `python3 scripts/state-machine.py render` and commit the regenerated pages. "
              "Details: specs/state-machine/STATE_MACHINE.md#how-to-use-it")
        return 1
    print(f"state-machine: {len(reg['machines'])} machines, {n} states+transitions "
          f"({nc} CURRENT, {n - nc} ASSUMED) resolve against source; {len(warns)} warning(s)"
          + ("" if app else "; app refs not checked (no --app)"))
    return 0


def coverage(reg: dict, files: dict[str, Path] | None = None) -> tuple[list[str], list[str]]:
    files = files if files is not None else contract_files()
    scope = reg.get("scope", [])
    pats = [e["pattern"] for e in reg.get("exclusions", [])]
    triggers = {t.get("trigger") for _, k, t in items(reg) if k == "transition"}
    rows, unmodeled = [], []
    for c in scope:
        if c not in files:
            unmodeled.append(f"{c} (scope contract not found in contracts/)")
            continue
        for fn, mut in sorted(mutating_functions(files[c], c).items()):
            if not mut:
                continue
            name = f"{c}.{fn}"
            hits = [m["id"] for m in reg["machines"] for t in m.get("transitions", []) if t.get("trigger") == name]
            ex = next((p for p in pats if fnmatch.fnmatchcase(name, p)), None)
            rows.append(f"{name}\t{','.join(sorted(set(hits))) or ('excluded:' + ex if ex else 'UNMODELED')}")
            if name not in triggers and not ex:
                unmodeled.append(name)
    return rows, unmodeled


def mid_state(machine: str, state: str) -> str:
    return "s_" + re.sub(r"[^A-Za-z0-9_]", "_", state)


def domain_file(dom: str) -> Path:
    return DOC.parent / f"{dom}.md"


def machine_link(reg: dict, m: dict) -> str:
    title = m.get("name", m["id"])
    target = f"{m['domain']}.md" if reg.get("domains") and m.get("domain") else ""
    return f"[{title}]({target}#{anchor(title)})"


def render_block(reg: dict) -> str:
    """The generated block of STATE_MACHINE.md (overview; machines too when there are no domains)."""
    count = lambda xs, st: sum(1 for x in xs if x.get("status") == st)
    doms = reg.get("domains") or [{"id": None, "title": None}]
    out = ["## Index", ""]
    for d in doms:
        ms = [m for m in reg["machines"] if d["id"] is None or m.get("domain") == d["id"]]
        if d["id"]:
            out += [f"### [{d['title']}]({d['id']}.md)", ""]
        out += ["| Machine | Repo | States (CURRENT / ASSUMED) | Transitions (CURRENT / ASSUMED) |",
                "|---|---|---|---|"]
        for m in ms:
            ss, ts = m.get("states", []), m.get("transitions", [])
            out.append(f"| {machine_link(reg, m)} | {m.get('repo', 'solidity')} | {count(ss, 'CURRENT')} / "
                       f"{count(ss, 'ASSUMED')} | {count(ts, 'CURRENT')} / {count(ts, 'ASSUMED')} |")
        out.append("")
    dom_of = {m["id"]: m.get("domain") for m in reg["machines"]}
    if reg.get("domains"):
        pairs: dict[tuple[str, str], int] = {}
        for m in reg["machines"]:
            for c in m.get("couplings", []):
                k = (m.get("domain"), dom_of.get(c.get("target")))
                pairs[k] = pairs.get(k, 0) + 1
        if pairs:
            out += ["## Composition between domains", "",
                    "Edge label = number of cross-machine guards. Each domain page draws its machine-level graph.", "",
                    "```mermaid", "flowchart LR"]
            out += [f'    {node(d["id"])}["{d["title"]}"]' for d in reg["domains"]]
            out += [f'    {node(x)} -->|{n}| {node(y)}' for (x, y), n in sorted(pairs.items()) if x and y]
            out += ["```", ""]
    elif any(m.get("couplings") for m in reg["machines"]):
        out += composition(reg["machines"])
    if reg.get("conflicts"):
        out += ["## Owner conflicts (modeled as neither side)", "", "| Topic | Side A | Side B | Affects |",
                "|---|---|---|---|"]
        out += [f"| {cell(c.get('topic'))} | {cell(c.get('a'))} | {cell(c.get('b'))} | "
                f"{cell(', '.join(c.get('affects', [])))} |" for c in reg["conflicts"]]
        out.append("")
    if reg.get("seam"):
        out += ["## App ↔ contract seam", "", "| App call site | Contract | Status | Note |", "|---|---|---|---|"]
        out += [f"| {cell(r.get('app'))} | `{cell(r.get('contract'))}` | {cell(r.get('status'))} | {cell(r.get('note'))} |"
                for r in reg["seam"]]
        out.append("")
    if reg.get("retired"):
        out += ["## Retired (deliberately not modeled as assumed)", ""]
        out += [f"- {r.get('item')} — {r.get('basis')}" for r in reg["retired"]]
        out.append("")
    if not reg.get("domains"):
        out += ["## Machines", ""] + machines_md(reg, reg["machines"])
    return "\n".join(out).rstrip("\n")


def composition(ms: list[dict]) -> list[str]:
    edges = [(m["id"], c) for m in ms for c in m.get("couplings", [])]
    if not edges:
        return []
    out = ["## Composition (cross-machine guards from this page)", "", "```mermaid", "flowchart LR"]
    for mid in sorted({e[0] for e in edges} | {e[1]["target"] for e in edges}):
        out.append(f'    {node(mid)}["{mid}"]')
    for mid, c in edges:
        lab = f"{c['state']}: {c.get('effect', '')}".replace('"', "'")
        out.append(f'    {node(mid)} -->|"{lab}"| {node(c["target"])}')
    return out + ["```", ""]


def render_domains(reg: dict) -> dict[Path, str]:
    out = {}
    for d in reg.get("domains", []):
        ms = [m for m in reg["machines"] if m.get("domain") == d["id"]]
        body = [f"# {d['title']}", "",
                "<!-- GENERATED by scripts/state-machine.py render from machines.json. Do not edit. -->", "",
                "[Overview, legend, conflicts, seam](STATE_MACHINE.md)", ""]
        body += composition(ms) + ["## Machines", ""] + machines_md(reg, ms)
        out[domain_file(d["id"])] = "\n".join(body).rstrip("\n") + "\n"
    return out


def machines_md(reg: dict, ms: list[dict]) -> list[str]:
    by_id = {m["id"]: m for m in reg["machines"]}
    out = []
    for m in ms:
        out += [f"### {m.get('name', m['id'])}", ""]
        meta = [f"`{m['id']}`", f"**Instance:** {m['instance']}" if m.get("instance") else "",
                f"**Key:** {m['key']}" if m.get("key") else "", f"**Repo:** {m.get('repo', 'solidity')}"]
        out += [" · ".join(x for x in meta if x), ""]
        out += ["```mermaid", "stateDiagram-v2", "    classDef assumed stroke-dasharray: 5 5,font-style:italic"]
        for st in m.get("states", []):
            label = st.get("label", st["id"]).replace('"', "'")
            out.append(f'    state "{label}" as {mid_state(m["id"], st["id"])}')
        for t in m.get("transitions", []):
            a = "[*]" if t["from"] == "[*]" else mid_state(m["id"], t["from"])
            b = "[*]" if t["to"] == "[*]" else mid_state(m["id"], t["to"])
            lab = t.get("trigger", "").replace(":", " ").replace(";", ",")
            tag = (" (assumed change)" if t.get("modifies") else " (assumed)") if t.get("status") == "ASSUMED" else ""
            out.append(f"    {a} --> {b}: {lab}{tag}")
        assumed = [mid_state(m["id"], st["id"]) for st in m.get("states", []) if st.get("status") == "ASSUMED"]
        if assumed:
            out.append(f"    class {','.join(assumed)} assumed")
        out += ["```", ""]
        out += ["| State | Status | Encoding | Basis / ref |", "|---|---|---|---|"]
        for st in m.get("states", []):
            out.append(f"| {st['id']} | {st.get('status')} | {cell(st.get('encoding'))} | "
                       f"{cell(st.get('basis') or st.get('ref'))} |")
        out += ["", "| From → To | Trigger | Actor | Guard | Effect | Status | Basis / ref |",
                "|---|---|---|---|---|---|---|"]
        for t in m.get("transitions", []):
            status = t.get("status", "") + (" (change)" if t.get("modifies") else "")
            out.append(f"| {t['from']} → {t['to']} | `{t.get('trigger', '')}` | {cell(t.get('actor'))} | "
                       f"{cell(t.get('guard'))} | {cell(t.get('effect'))} | {status} | "
                       f"{cell(t.get('basis') or t.get('ref'))} |")
        if m.get("couplings"):
            out += ["", "**Guards other machines:**", ""]
            out += [f"- {c['state']} → {machine_link(reg, by_id[c['target']]) if c.get('target') in by_id else c.get('target')}:"
                    f" {c.get('effect', '')}" for c in m["couplings"]]
        inbound = [(o, c) for o in reg["machines"] for c in o.get("couplings", []) if c.get("target") == m["id"]]
        if inbound:
            out += ["", "**Guarded by:**", ""]
            out += [f"- {machine_link(reg, o)} {c['state']}: {c.get('effect', '')}" for o, c in inbound]
        if m.get("forbidden"):
            out += ["", "**Forbidden (must never happen):**", ""]
            out += [f"- {f['text']}" + (f" — enforced by `{f['enforced_by']}`" if f.get("enforced_by") else
                                        " — **not enforced in code**") for f in m["forbidden"]]
        if m.get("gaps"):
            out += ["", "**Gaps:**", ""] + [f"- {g}" for g in m["gaps"]]
        out.append("")
    return out


def anchor(title: str) -> str:
    return re.sub(r"[^a-z0-9 _-]", "", title.lower()).replace(" ", "-")


def node(mid: str) -> str:
    return "m_" + re.sub(r"[^A-Za-z0-9_]", "_", mid)


def cell(v) -> str:
    return "" if v is None else str(v).replace("|", "\\|").replace("\n", " ")


def render(reg: dict) -> None:
    if not DOC.exists():
        die(f"{DOC} not found")
    text = DOC.read_text(encoding="utf-8")
    if BEGIN not in text or END not in text:
        die(f"{DOC.relative_to(ROOT)}: generated-block markers missing")
    head, rest = text.split(BEGIN, 1)
    tail = rest.split(END, 1)[1]
    DOC.write_text(f"{head}{BEGIN}\n{render_block(reg)}\n{END}{tail}", encoding="utf-8")
    pages = render_domains(reg)
    for path, content in pages.items():
        path.write_text(content, encoding="utf-8")
    print(f"state-machine: rendered {len(reg['machines'])} machines into {DOC.relative_to(ROOT)}"
          + (f" and {len(pages)} domain page(s)" if pages else ""))


def main(argv: list[str]) -> int:
    if not argv or argv[0] not in ("check", "render", "coverage"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    app, strict = None, "--strict" in argv
    if "--app" in argv:
        i = argv.index("--app")
        if i + 1 >= len(argv):
            die("--app needs a directory")
        app = Path(argv[i + 1]).expanduser()
        if not (app / "package.json").is_file():
            die(f"--app {app}: not a membrane-app clone (no package.json)")
    reg = load()
    if argv[0] == "render":
        render(reg)
        return 0
    if argv[0] == "coverage":
        rows, _ = coverage(reg)
        try:
            print("\n".join(rows))
        except BrokenPipeError:
            os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        return 0
    return check(reg, app, strict)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
