---
name: sync-verbose-specs
description: Keep `specs/verbose/0[0-4]-*.md` in sync with material changes to (a) `contracts/*.sol` source code or (b) canonical spec docs (`specs/AUTONOMOUS_COLLATERAL.md`, `specs/BAD_DEBT_WATERFALL.md`, `specs/CAPITAL_LOSS_SURFACE.md`, `specs/SOLIDITY_PORT_GUIDE.md`, `specs/SPEC_MAP.md`). For contract edits, invoke when state variables / external functions / preconditions / invariants / REMEDIATION markers / cross-organ calls change. For spec-doc edits, invoke to update stale §N cross-references in the verbose specs. Triggered automatically by the PostToolUse hook in `.claude/hooks/check-spec-sync.sh`.
---

# sync-verbose-specs — keep the verbose specs in sync with the code

Five verbose specs under `specs/verbose/` document the protocol at a level of detail meant to feed formal-verification frameworks (Tama / Verity, Certora, Halmos, Apalache). They are the durable artifact — implementations come and go; the spec is what proofs are written against.

The PostToolUse hook in `.claude/hooks/check-spec-sync.sh` fires after every `Edit | Write | MultiEdit` against `contracts/*.sol` and emits a reminder pointing at the matching spec file. This skill is the workflow for ACTUALLY DOING the spec update when invoked.

## When to invoke

The hook tells the agent which spec file to update. Use this skill when ANY of the following changed:

| Change category | What to update in the spec |
|---|---|
| New / removed state variable | §1 state-variable table |
| New / removed external function | §2 entry-point table (auth, preconditions, state writes, external calls, events, postconditions, failure modes) |
| Changed precondition / new revert | §2 for the affected function + §11 (verification obligations) |
| New invariant predicate (lib + wired call) | §4 invariant table + §9-12 (verification obligations) |
| New `REMEDIATION (...)` marker in source | §5 / §11 remediation map (marker → finding → fix mechanism → regression test) |
| New cross-organ external call | §3 cross-organ interactions (sequence + side-effects) |
| New constant in `Constants.sol` | `04-infrastructure.md` §4.2 |
| New Math primitive | `04-infrastructure.md` §4.1 + Lean theorem map (if any) |
| Architectural shift (new bucket of behavior) | `00-protocol-architecture.md` §1 (architectural invariants) |

**Do NOT spec-update for:**
- Comment-only edits (NatSpec OK if the rule changed; otherwise skip).
- Whitespace / formatting / import-reorder.
- Test-file edits (those don't affect the spec — but a new regression test for an existing REMEDIATION marker should be cited in the spec's regression-test column).

## File-to-spec mapping

### Contract edits → verbose spec

| Edited file | Spec file |
|---|---|
| `contracts/Cdp.sol`, `Debt.sol`, `LiquidationEngine.sol`, `LiqQueue.sol`, `lib/CdpInternal.sol` | `specs/verbose/01-credit-core.md` |
| `contracts/Transmuter.sol`, `LtvDisco.sol`, `RevenueDistributor.sol`, `Auction.sol` | `specs/verbose/02-tranche-disco-revenue.md` |
| `contracts/Governance.sol`, `Staking.sol`, `Vesting.sol`, `Acquisition.sol`, `SystemDiscounts.sol`, `PointsSystem.sol` | `specs/verbose/03-auxiliary-economic.md` |
| `contracts/Oracle.sol`, `TwalOracle.sol`, `Collateral.sol`, `lib/*.sol`, `interfaces/*.sol` | `specs/verbose/04-infrastructure.md` |
| Cross-cutting (waterfall, architectural invariant, upgrade path) | `specs/verbose/00-protocol-architecture.md` |

### Canonical-spec-doc edits → verbose spec cross-ref sync

When you edit any of:

- `specs/AUTONOMOUS_COLLATERAL.md`
- `specs/BAD_DEBT_WATERFALL.md`
- `specs/CAPITAL_LOSS_SURFACE.md`
- `specs/SOLIDITY_PORT_GUIDE.md`
- `specs/SPEC_MAP.md`

…the verbose specs likely contain `<doc>.md §N` citations that may have gone stale (added section, renumbered section, retitled section, moved content). The skill's workflow for this case:

1. `grep -n "<changed-doc-name>" specs/verbose/0[0-4]-*.md` — list every cross-reference.
2. For each hit, verify the cited `§N` still matches the section in the changed doc.
3. Update stale citations. If a referenced section has been split or renumbered, decide whether to point at the new section number or expand the reference into a more specific anchor.
4. If the canonical doc grew a NEW section that the verbose spec should now reference, add that cross-reference (typically in the matching verbose section's "Spec ref" line).

A single edit can touch multiple specs. If a new `REMEDIATION (B-N)` marker on a Cdp function references a cross-organ flow, update both `01-credit-core.md` §5 AND `00-protocol-architecture.md` §1 (if it adds an architectural invariant).

## Workflow

1. **Identify the delta.** Use git diff to see what changed in the source file. If the file is staged but not committed, `git diff --cached <file>`; otherwise `git diff <file>`.

2. **Read the affected spec section.** Don't update blind — pull the existing §1/§2/§4/§5/§11 entries first, then plan the diff.

3. **Update only the affected rows / paragraphs.** Don't re-flow the whole spec. Add / remove / modify specific cells in the tables. Use `Edit` not `Write`.

4. **Preserve citations.** Every claim is grounded in `file:line`. When the function moves, update the line numbers. Use grep to find new line numbers.

5. **Add / update verification obligations.** A new external function or new invariant means a new V-N entry in the obligation list (§9 / §11 / §12 depending on doc). Give it: ID, statement, affected functions, difficulty class (trivial / structural / arithmetic / cross-organ).

6. **Cross-check the matrix.** If the change touched a function listed in `00-protocol-architecture.md` §1 (INV-1..INV-7), update that file's "participating functions" column.

7. **Update word count if the doc has one.** The five specs are sized roughly: 00 (~7k), 01 (~10k), 02 (~10k), 03 (~8k), 04 (~7k). If you've added a substantial section, note the new approximate count at the top.

8. **Run a final consistency check.** `grep` the spec for any reference to the OLD signature / OLD precondition / OLD value. If found, fix.

## Anti-patterns

- **Don't rewrite the whole spec.** Surgical edits only. Reflowing a 10k-word doc on every code change is wasteful and risks introducing inconsistencies elsewhere.
- **Don't speculate.** If the source code is unclear, read more of it before writing the spec. Don't invent behavior.
- **Don't drop unrelated content.** The spec covers more than what changed today; only touch what's affected.
- **Don't break the verification-obligation numbering.** V-C-1, V-D-3, V-LE-7 are stable IDs. If you remove an obligation (because the function was deleted), mark it `[deprecated]` rather than re-numbering.
- **Don't update on cosmetic edits.** Comment-only / whitespace / import-reorder don't justify a spec change. The hook is over-eager by design; you decide whether the edit was material.

## Output

A single spec file (or two, if the change is cross-cutting) updated via `Edit`. No new files; no Write. Confirm with one sentence: "Updated `specs/verbose/0N-X.md` §Y to reflect <change>. <N> new verification obligations added."

If the change is cosmetic and no update is needed, say so explicitly: "Spec-sync skipped: edit to <file> was cosmetic (<reason>). No spec change needed."
