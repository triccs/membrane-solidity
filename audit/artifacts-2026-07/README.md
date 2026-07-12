# Membrane-Solidity Security Audit Artifacts — 2026-07-05

A **security-focused** audit pass (exploitable bugs, not parity/coverage — that lives in
`audit/*-parity.md`). Produced with a fan-out of 7 read-only exploration agents, one per
contract cluster, each told about the known-by-design register so intentional drift was not
re-flagged. The highest-severity findings were then independently re-verified against source.

These artifacts are meant to be **reused**: a durable system map, a known-by-design register that
stops the next audit from re-flagging design decisions, a reusable per-contract review checklist,
and a verification-status ledger.

## Contents

| File | What it is | Reuse it for |
|---|---|---|
| [00-EXECUTIVE-SUMMARY.md](00-EXECUTIVE-SUMMARY.md) | Severity counts + one-line findings table | Triage / standup |
| [01-FINDINGS.md](01-FINDINGS.md) | Full findings: file:line, failure scenario, load-bearing lines | Fixing / ticketing |
| [02-SYSTEM-MAP.md](02-SYSTEM-MAP.md) | Contract inventory, cross-organ call graph, reentrancy/access surface | Onboarding / scoping the next pass |
| [03-KNOWN-BY-DESIGN.md](03-KNOWN-BY-DESIGN.md) | Register of intentional drift — DO NOT re-flag | Every future audit — read first |
| [04-REVIEW-CHECKLIST.md](04-REVIEW-CHECKLIST.md) | Reusable per-contract security checklist + omission-detection method | Every future audit — work through it |
| [05-VERIFICATION-STATUS.md](05-VERIFICATION-STATUS.md) | Which findings were personally re-verified vs agent-only | Deciding what to fix without re-checking |
| [06-REMEDIATION.md](06-REMEDIATION.md) | **Fix + test map for the 9 fixed findings (C2–C6, H1/H2/H3/H5)** | Tracking what's done vs open |

## Scope

All 22 production contracts under `contracts/` + 11 libraries. Excluded from *findings* (but
mapped): the `contracts/invariants/` harness (test-only) and generated `out/` artifacts.

## Important caveats

- **Overlap with existing docs is possible.** The repo already carries an extensive parity/audit
  trail (`audit/PARITY-README.md`, `audit/PRODUCTION-FINDINGS-2026-06-09.md`, the `*-findings.md`
  set). Some items here may already be tracked or fixed on a branch. **Cross-reference before
  ticketing** — see 05 for what is genuinely new vs. what may duplicate.
- **Severity is proposed, not adjudicated.** Confirm economic impact against the Rust
  source-of-truth in `~/membrane-core` before acting on anything marked Critical.
- **Two findings carry deployment/context caveats** (Governance interim-stub, Oracle
  circuit-breaker vs `isPriceSafe` gating) — read the finding body, not just the severity.

## Method (so it's repeatable)

1. Cluster the contracts (7 groups by subsystem coupling).
2. One read-only Sonnet agent per cluster; each returns conclusions with `file:line`, never dumps.
3. Feed each agent the known-by-design register (03) up front to suppress design-intent false positives.
4. Re-verify every Critical + top High against source directly before recording it.
5. Record verification status (05) so downstream readers know the confidence level per finding.
