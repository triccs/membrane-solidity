---
name: agent-board
description: How to READ and WRITE AGENT_BOARD.md (the cross-session board of rulings, wrong turns, open defects and open tasks) without loading all ~1.4k lines. PageIndex-style reasoning retrieval — the board's heading tree is the index; you read the tree of contents, reason about which nodes answer the question, and fetch only those via `scripts/board.py`. Load this at session start, before re-deriving or re-proposing anything ("was this ruled?", "did we try X?", "is R15 still open?", "what is T16?"), before filing a finding or task, and when the user says "add to the board", "check the board", "what's open". No grep-the-whole-file, no reading top-to-bottom.
---

# agent-board — reasoning retrieval over AGENT_BOARD.md

The board is long, append-only, and full of *superseded* material kept on
purpose so nobody re-derives it. Reading it linearly wastes context and — worse —
a keyword hit lands you on a retracted entry as easily as on the ruling that
replaced it. So retrieve the way a person reads a book: **table of contents →
reason → open the chapter → follow its cross-references.** No chunking, no
similarity search. (Approach: PageIndex "vectorless RAG" — tree index + LLM
navigation instead of embeddings.)

**Siblings.** `membrane-failure-archaeology` is the *curated* chronicle of
settled incidents — check it first for "why was X reverted / is this a known
bug". This skill is the *live* board: rulings in flight, open tasks/defects,
this week's wrong turns. "Did we already try X?" → both; the board wins when
it is newer.

## Read protocol (do this, in order)

1. **Tree, not text.** `scripts/board.py toc --depth 2` (add `--gist` for each
   node's first line). Every node shows `id`, line span, size, tags `[T16,R15…]`
   and status `{OPEN|RULED|LANDED|BLOCKER|SUPERSEDED…}`.
2. **Reason over the tree.** Write down (to yourself) which node ids should
   answer the question and *why* — title, tag, status, date. Prefer
   `RULED`/`LANDED` over `SUPERSEDED`; prefer the newest dated chapter.
3. **Fetch only those nodes.** `scripts/board.py get 4.16 1.2` — whole subtree;
   `--shallow` for a big parent (prints its own body + the child list, so you
   can descend one level at a time instead of pulling 900 lines).
4. **Follow cross-references, not keywords.** `scripts/board.py refs <id>` lists
   every tag the node cites and which node *defines* it, with status. A cited
   tag that resolves to `SUPERSEDED` is a stop sign: fetch its successor.
5. **Stable tag lookup.** `scripts/board.py tag R15` resolves a tag down a
   ladder, strongest first: `register` (its row in START HERE — the **current**
   status), `regmention` (another register row citing it), `defines` (heading
   about it; live before struck), `mentions`, `body` (introduced as `**R15**`
   or a list/table lead), `cited` (plain prose, last resort). **Trust the
   register row over a heading's emoji** — headings are as-written and go
   stale (R15's heading still says 🔴; the register says closed by T3).
   `find <regex>` is the fallback for untagged text — it reports *nodes*
   (with hit lines), never raw lines; an invalid regex is searched literally.
6. **Stop when the node answers it.** If two nodes disagree, the later-dated /
   RULED one wins; say which ids you relied on.

Always start a cold session with `get 1` (START HERE: design, ruling index,
open tasks, open defects, corrections) — it is ~100 lines and routes the rest.

## Write protocol (keeps the index good)

The index is only as good as the headings. When you add to the board:

- **New chapter = `##` heading, inserted directly ABOVE the newest existing
  `##` chapter** (newest at top, under START HERE). Format:
  `## YYYY-MM-DD — <status emoji> <KIND> <TAG>: <one-line claim>`.
  Sub-items are `###` under it. Never rewrite another session's entry.
- **Give it a stable tag** in the heading: `Q<n>` task, `R<n>` defect,
  `T<n>` ruling, `N<n>` rule, `O-<area>-<n>` filed-not-fixed. Check the next
  free number with `scripts/board.py tags Q` (prints `next free: Q<n>`). Ids like `4.16`
  are positional and change — cite **tags**, never ids, in board text.
- **Status emoji in the heading** (the indexer reads them): 🔴 blocker,
  🟡 open, 🔑 ruling, ✅ ruled/closed, 🟢 landed, ⚠ warning, 📌 note.
  Superseding something? Strike the old heading `~~T14~~ — SUPERSEDED BY T16`
  rather than deleting it.
- **First body line is the gist** — `toc --gist` shows it. Make it the claim,
  not throat-clearing.
- **Register in START HERE**: open tasks → `### Open tasks` table; defects →
  `### Open defects`; rulings → `### Ruling index`. One row, pointing at the tag.
- Every load-bearing claim carries `file:line` or a URL (board rule).
- Verify after writing: `scripts/board.py tag <TAG>` must resolve to your node.

## Commands

```
scripts/board.py toc [--depth N] [--gist]   tree of contents
scripts/board.py get ID [ID…] [--shallow]   fetch node(s)
scripts/board.py refs ID                    tags cited → defining nodes (+status)
scripts/board.py tag TAG                    resolve TAG: register row + nodes
scripts/board.py tags [PREFIX]              all tags; with PREFIX, next free number
scripts/board.py find REGEX                 matching NODES (fallback)
scripts/board.py json                       full index for tooling
```

Pure stdlib Python 3; ignores `#` inside code fences; `AGENT_BOARD=<path>`
points it at another file. Regression test: `python3 scripts/test-board.py`
(synthetic fixture + full-coverage check on the real board; runs in CI). Known shape quirk: most
2026-09-06 material sits under the `## SYNTHESIS` chapter as `###` nodes, so
that node is ~900 lines — always `--shallow` it or go to depth 2.
