# Carry-Spine Risk Review — working inventory

**Date opened:** 2026-09-06 · **Branch:** `docs/carry-spine-risk-review` (off
`feat/carry-usp-free-deployed-debt` @ `f44de61d`) · **Owner ask:** "iron out what
the actual risks are" of the carry-spine landing (free deployed debt CS-1/CS-2 +
the three-way split). Base design: `docs/CARRY-SPINE-DESIGN.md`; N2 rows
HP-A16/HP-A17 in `specs/CAPITAL_LOSS_SURFACE.md`.

This file is the session's working ledger: every risk gets a verdict —
ACCEPT (with reasoning), HARDEN (with the change), or ESCALATE (owner ruling
needed). Nothing here is settled yet; seeded from the build session's own notes.

## Seed inventory (from the build session — verify, don't trust)

| # | Risk | Where | Seed notes |
|---|---|---|---|
| R1 | **Canonical allowlist freezes at renounce** — post-renounce, no NEW venue can ever become rate-eligible; the zero-rate universe is frozen at the launch-curated set. Conflicts with the "autonomous evolution" thesis the rest of the protocol follows (autonomous collateral onboarding exists; autonomous venue onboarding does not). | `DeploymentVaultFactory.registerCanonicalVenueTarget` (onlyOwner) | Deliberate trade in HP-A16. The design alternative on record: HP-31's payment-floor discipline (a venue qualifies by PAYING ≥ avoidance rate — unfakeable settled CDT) could replace owner curation and is renounce-proof. Deferred in the build; this review should decide ACCEPT vs build the floor. |
| R2 | **Unregister has no grace window** — de-canonicalizing a target starts charging every position deployed there at the next touch, retroactively for the current window (min-clamp charges the whole elapsed window at the lower coverage). | `canonicalVenue` computed live; vault-agent note #4 | Borrowers punished for an owner action they didn't cause. Candidate hardening: unregister stamps a grace timestamp; coverage counts until grace end. Or ACCEPT: pre-renounce-only lever, operational discipline. |
| R3 | **Recall principal-vs-claim skew** — `repayUserDebt` reduces `depositPrincipal` by CDT *sent* but burns shares at pre-fee value; for USDC vaults sent < valueSpent (usage-fee haircut), so post-recall principal errs HIGH. Claim leg usually still binds via the min(). | vault-agent note #3; `DeploymentVaultBase.repayUserDebt` | Quantify the worst case (max usage fee × recall size); confirm the claim leg always caps it; if not, subtract valueSpent instead. |
| R4 | **Coverage warm-up overcharge UX** — deposit mid-window ⇒ that window fully charged; withdraw needs a pre-poke (`accrue`) or the closing window is fully charged. Errors deliberately on the charge side, but the UX depends on frontends poking accrual around coverage changes. | `_accruePosition` STEP 1b min-clamp | Confirm CdpRouter can batch poke+deposit / poke+withdraw atomically; if not, add router helpers. App-side note for membrane-app. |
| R5 | **Undeployed-debt asymmetry as marketing honesty** — "zero interest" copy must say deployed-into-canonical-venues; undeployed debt pays the avoidance base (1% genesis). Shell-dodge via non-canonical wrappers is blocked, but the copy and the docs must not overclaim. | marketing no-dials-usp.md; audit session pinged | Verify the audit session's re-check lands; align copy. |
| R6 | **CDT-vault payment floor still unbuilt** (HP-31 second half) — a CDT-denominated *listed* CuratorVault faces no redemption discipline and no minimum payment; deferred as vault-side (not borrower-side) in the build. Re-examine whether any borrower-side leak reopens through it. | CuratorRegistry; deferred item in CARRY-SPINE-DESIGN §5 | Interacts with R1's alternative (payment floor machinery would serve both). |
| R7 | **Curator fee cap is 100%** — `curatorFeeWad ≤ WAD`; a curator can (after the 7d gate) take the entire residual gain above the protocol leg. Depositors' only defense is exit during the gate. MetaMorpho caps fee at 50%. | `CuratorVault.declareCuratorFee` | Decide: hard cap (e.g. 50%) vs market discipline. Note protocol leg is gathered first either way. |
| R8 | **Per-owner-per-venue stamp UX** — first-registered position monopolizes a venue's coverage for that owner; moving it requires deregister+re-register (and eats a charged window per R4). Multi-position borrowers may be surprised. | `venueCoverageClaimedBy` | Probably ACCEPT + document; check the lens should expose the stamp. |
| R9 | **Dust principal after full exit** — `depositPrincipal` can hold wei-dust with zero shares (floor rounding); `coverageOf` correctly reports 0. Confirm nothing else ever reads `depositPrincipal` directly for eligibility. | vault-agent note #2 | Grep-and-verify item. |
| R10 | **Gas-bomb/griefing economics at accrual** — 3 venues × 2 gas-capped external calls per accrual on every position touch. Capped at 150k each; failure = charge side. Verify the added gas on hot paths (borrow/repay/liquidate) is acceptable and that a reverting canonical venue can't make accrual annoying-expensive (it can't make it revert). | `_positionCoverage` | Measure with forge snapshot on the hot paths. |
| R11 | **Settle liveness for the curator leg** — partial-liquidity settles pay protocol first (correct), curator gets remainder; a chronically illiquid vault under-pays the curator silently. Curator's own lever is buffer management. | `settleProtocolPayment` gather order | Probably ACCEPT (matches HP-38c teeth direction); confirm no accounting residue. |
| R12 | **3-way-apply contamination class** — the build session caught two stale-branch hunks (withdraw gate removal, setAssetToken auth) via the test suite. Worth a one-off `git diff master` full-hunk audit on this branch as review hygiene, since one commit carries multiple agents' work. | branch diff | Mechanical sweep; also confirms nothing else slid in. |

## Method

Adversarial per-row: try to REFUTE the mitigation, not confirm it. Use the
evm-defi-audit skill's posture; read `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
first (N3). Code changes that fall out go through bug-to-hardening (N1) on their
own branches; rulings get dated entries per membrane-change-control §5.
