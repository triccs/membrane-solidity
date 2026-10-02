---
name: agent-board
description: How to READ and WRITE AGENT_BOARD.md (the cross-session board of rulings, wrong turns, open defects and open tasks) without loading all ~1.4k lines. PageIndex-style reasoning retrieval — the board's heading tree is the index; you read the tree of contents, reason about which nodes answer the question, and fetch only those via `scripts/board.py`. Load this at session start, before re-deriving or re-proposing anything ("was this ruled?", "did we try X?", "is R15 still open?", "what is T16?"), before filing a finding or task, and when the user says "add to the board", "check the board", "what's open". No grep-the-whole-file, no reading top-to-bottom.
---

# agent-board — reasoning retrieval over AGENT_BOARD.md

The board is long and append-only. It keeps *superseded* material on purpose,
so that nobody derives it again. A linear read wastes context. A keyword hit is
worse: it can land on a retracted entry as easily as on the ruling that
replaced it. So read the board the way a person reads a book:

1. Read the table of contents.
2. Decide which chapters answer the question.
3. Open only those chapters.
4. Follow their cross-references.

There is no chunking and no similarity search. The approach is PageIndex
"vectorless RAG": a tree index and LLM navigation, with no embeddings.

**Siblings.** `membrane-failure-archaeology` is the *curated* chronicle of
settled incidents. Use it first for "why was X reverted?" or "is this a known
bug?". This skill is the *live* board. It holds rulings in progress, open tasks
and defects, and recent wrong turns. For "did we already try X?", use both. The
board wins when it is newer.

## Read procedure (do the steps in order)

1. **Read the tree, not the text.** Run `scripts/board.py toc --depth 2`. Add
   `--gist` to see the first line of each node. Each node shows its `id`, line
   span, size, tags `[T16,R15…]` and status `{OPEN|RULED|LANDED|BLOCKER|SUPERSEDED…}`.
2. **Decide from the tree.** Write down which node ids answer the question, and
   why. Use the title, tag, status and date. Prefer `RULED` or `LANDED` over
   `SUPERSEDED`. Prefer the newest dated chapter.
3. **Get only those nodes.** `scripts/board.py get 4.16 1.2` prints each whole
   subtree. For a big parent, add `--shallow`. It prints the parent body and the
   list of children. Then go down one level at a time.
4. **Follow cross-references, not keywords.** `scripts/board.py refs <id>` lists
   each tag that the node cites. It also shows the node that *defines* each tag,
   with its status. A cited tag that resolves to `SUPERSEDED` is a stop sign.
   Get its successor.
5. **Look up stable tags.** `scripts/board.py tag R15` resolves a tag in this
   order, strongest first:
   - `register`: the tag's row in START HERE. This row is the **current** status.
   - `regmention`: another register row that cites the tag.
   - `defines`: a heading about the tag. Live headings come before struck ones.
   - `mentions`: another heading that carries the tag.
   - `body`: a node that introduces the tag as `**R15**`, or as the lead of a
     list item or table row.
   - `cited`: plain prose. This is the last resort.
6. **Trust the register row over a heading emoji.** A heading stays as written,
   and it goes stale. Example: the R15 heading still shows 🔴, but the register
   says T3 closed it.
7. **Use `find` only for untagged text.** `scripts/board.py find <regex>` reports
   *nodes* and their hit lines, never raw lines. It searches an invalid regex as
   literal text.
8. **Stop when a node answers the question.** If two nodes disagree, the later
   dated or `RULED` node wins. Say which ids you used.

Start each cold session with `get 1`. That is START HERE: the design, ruling
index, open tasks, open defects and corrections. It is about 100 lines long. It
tells you where to go next.

## Write procedure (it keeps the index good)

The index is only as good as the headings. When you add to the board, do this:

- **Put a new chapter directly ABOVE the newest `##` chapter.** The newest
  chapter goes at the top, under START HERE. Use this format:
  `## YYYY-MM-DD — <status emoji> <KIND> <TAG>: <one-line claim>`.
  Put sub-items under it as `###`. Never rewrite the entry of another session.
- **Put a stable tag in the heading.** Use `Q<n>` for a task, `R<n>` for a
  defect, `T<n>` for a ruling, `N<n>` for a rule, `O-<area>-<n>` for an item
  filed but not done. Run `scripts/board.py tags Q` to get the next free number.
  It prints `next free: Q<n>`.
- **Cite tags, never ids, in board text.** Ids like `4.16` are positional. They
  change when the board changes.
- **Put a status emoji in the heading.** The indexer reads it: 🔴 blocker,
  🟡 open, 🔑 ruling, ✅ ruled or closed, 🟢 landed, ⚠ warning, 📌 note.
- **Strike a superseded heading. Do not remove it.** Example:
  `~~T14~~ — SUPERSEDED BY T16`.
- **Make the first body line the claim.** `toc --gist` shows that line.
- **Add one row to the register in START HERE.** Put a task in `### Open tasks`,
  a defect in `### Open defects`, a ruling in `### Ruling index`. The row points
  at the tag.
- **Write in controlled English.** Use the names in `docs/GLOSSARY.md`. Keep
  sentences at 25 words or fewer. Do not use semicolons. CI runs
  `scripts/check-ste.py` on START HERE.
- **Give every load-bearing claim a `file:line` or a URL.**
- **Check your entry.** `scripts/board.py tag <TAG>` must resolve to your node.

## Commands

```
scripts/board.py toc [--depth N] [--gist]   tree of contents
scripts/board.py get ID [ID…] [--shallow]   get node(s)
scripts/board.py refs ID                    tags cited → defining nodes (+status)
scripts/board.py tag TAG                    resolve TAG: register row + nodes
scripts/board.py tags [PREFIX]              all tags; with PREFIX, next free number
scripts/board.py find REGEX                 matching NODES (fallback)
scripts/board.py json                       full index for tooling
```

The tool is pure stdlib Python 3. It ignores `#` inside code fences. Set
`AGENT_BOARD=<path>` to point it at another file. The regression test is
`python3 scripts/test-board.py`. It uses a synthetic fixture and checks full
line coverage of the real board. CI runs it.

Known shape: most 2026-09-06 material is under the `## SYNTHESIS` chapter as
`###` nodes. That node is about 900 lines long. Always open it with `--shallow`,
or use depth 2.
