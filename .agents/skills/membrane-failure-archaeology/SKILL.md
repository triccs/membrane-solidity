---
name: membrane-failure-archaeology
description: >-
  The chronicle of every major investigation, dead end, revert, and settled
  ruling in membrane-solidity — one entry per incident as Symptom → Root cause
  → Evidence → Status. Load this BEFORE re-investigating anything that "looks
  broken," before re-opening a closed finding, before re-proposing a design
  that was tried, or when you hit a comment/TODO/dead-code path and wonder "why
  is it like this?" Trigger phrases: "why was this reverted", "didn't we
  already try", "is this a known bug", "why is staking dead", "why does the
  drift gate not run", "history of the USDC auction flag", "what happened with
  the SwapRouter ABI", "why isn't liqPremium used", "was this a real finding or
  by design", "why does CdpRouter need positionOperator". Every entry ends with
  a "Settled: do not re-fight" or "Still open: see <where>" verdict so you know
  whether to move on or pick up the thread.
---

# Membrane Failure Archaeology

This is the institutional memory of what already broke, what was tried and
abandoned, and what is settled-by-ruling. Its job is to stop you from
re-fighting battles that were already lost, won, or deliberately called off.
**Read the relevant entry before you re-investigate a symptom, re-open a
finding, or re-propose a mechanism.** Every entry carries a blunt final
verdict: `Settled: do not re-fight` or `Still open: see <where>`.

## When NOT to use this skill

- **A live symptom you need to triage right now** (a failing test, a revert,
  an unexpected value) → `membrane-debugging-playbook` (symptom→triage table).
  Come here only to check whether that symptom has a *known history*.
- **How a change must be classified / gated / merged** → `membrane-change-control`.
- **The design rationale of an organ, or the wiring/auth graph** →
  `membrane-architecture-contract`.
- **The register of intentional drift that must never be re-flagged** →
  `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` (read it first, every audit
  pass). This skill *narrates* how those rulings came to be; the register is
  the authority.
- **The open research tail** (the peg→float transition, L8 self-hardening as a
  contribution) → `membrane-research-frontier`.

## Orientation for a zero-context reader

Terms used below, defined once:

| Term | One-line meaning |
|---|---|
| **Rust source-of-truth** | The sibling CosmWasm repo `membrane-core` (branch `new-age-cdp`); the Solidity here is a *port* of it. Parity = "does the port match the Rust." |
| **Organ** | One core contract (Cdp, Transmuter, LtvDisco, LiquidationEngine, etc.); the system is a 20-organ deploy. |
| **Parity finding** vs **security finding** | Parity = the port dropped/changed Rust behavior. Security = a bug in code that IS present. Tracked in separate artifact sets; never merged. |
| **Known-by-design (KBD)** | An intentional divergence the protocol owner has ruled must never be re-flagged. Registered in `03-KNOWN-BY-DESIGN.md`. |
| **L7 / L8** | L7 = mutation-survival ("do TESTS catch broken code"). L8 = audit-recall ("does the AUDIT AGENT catch broken code," using real historical findings as mutants). See `formal-verification` (L7) and `evm-defi-audit` + `audit/seed-corpus/` (L8). |
| **Bug-to-hardening protocol** | Every bug must ship (a) an instance regression, (b) a class detector wired into `forge test`, (c) a negative control proving the detector fails on the un-fixed bug. Origin: FA-07. |

**Stable-ID rule (house style):** every incident has an `FA-NN` id. IDs are
never renumbered or reused. Cite them in commit messages and cross-references.
Because the working tree is dirty (~244+ modified files vs HEAD `04ba404` as of
2026-07-08), entries anchor on **commit hashes, doc paths/sections, and
function names** — not raw line numbers in the volatile contracts. Re-verify
volatile numbers with the commands in "Provenance and maintenance."

## Index

| ID | Incident | Era | Verdict |
|---|---|---|---|
| FA-01 | FROZEN-CORE pivot: VersionRegistry/migration model deleted | pre-repo 2026-05-15 | Settled |
| FA-02 | 2026-05-10 audit generation: 144 findings + 4 "catastrophic" parity gaps | pre-repo → 2026-07-02 | Mostly settled; tail open |
| FA-03 | F1–F4 production findings (L8 precision control on unmutated code) | 2026-06-09 → -06-10 | Settled |
| FA-04 | The L8 recall lesson: blind auditors miss omissions | 2026-06-09 | Settled (method) |
| FA-05 | Auto-checkpoint silently dropped new files | 36e9d98, 2026-06-16 | Settled |
| FA-06 | USDC auction-flag: add → revert in same session | 0afb7d9→5ede667→5ff6517, 2026-06-17 | Settled: do not re-fight |
| FA-07 | SwapRouter v1-vs-02 `deadline` ABI bug → L0 layer + protocol | af8aa90 → 4ca7b0d, 2026-06-19/20 | Settled |
| FA-08 | Disco double-transfer / mock-tautology blindspot | edccc10, 2026-06-20 | Settled |
| FA-09 | Dormant drift gate: `xargs` quote bug (gate never ran) | 735a890, 2026-06-20 | Settled |
| FA-10 | LiqQueue wired to CDP not Engine; missing BURNER_ROLE grants | eb6b349, eba2123, 2026-06-20 | Settled |
| FA-11 | 2026-07 audit wave C1–C7 + deferred H6/H8 | 2026-07-05/06 | Mostly settled; H6/H8 open |
| FA-12 | CdpRouter blocked → positionOperator approved → shipped | 42630ed, 2026-07-06 | Settled |
| FA-13 | Staking payout gap → KNOWN-BY-DESIGN; Governance C7 interim stub | 8ab13bc→04ba404, 2026-07-06 | Settled (deploy-gated) |
| FA-14 | Volatility tracker SUSPENDED (a retirement example) | 2026-04-30 | Settled: do not implement |

---

## Era 0 — Pre-repo (documented, not visible as git diffs)

> Git history begins at `19c9d99` (2026-06-10, a 1451-file bulk import). Nothing
> before that date exists as a diff here — it is documented in prose only.
> **No file has ever been deleted in this repo's git history**
> (`git log --diff-filter=D --summary --all` is empty); every destructive edit
> in-repo is a same-file diff.

### FA-01 — FROZEN-CORE pivot: the migration model was deleted

- **Symptom:** Early design carried an "iOS-akin opt-in migration" upgrade model
  — a `VersionRegistry` contract plus per-organ `migrateFromV` / `markPositionMigrated`
  / `migratedAway` flags across Cdp, Transmuter, LtvDisco, Acquisition, Vesting.
  It added a large auth/versioning surface to every stateful organ.
- **Root cause / decision:** The protocol chose a **frozen-core + third-party
  extension** model instead (the Bitcoin "frozen L1 + L2 innovation" analogy):
  deploy once, freeze at `renounceOwnership`, and let innovation live in
  extension contracts that consume the stable public mutator + view surface.
  The migration machinery became pure liability.
- **Evidence:** `audit/FROZEN-CORE-PIVOT.md` (dated 2026-05-15). Deleted:
  `contracts/VersionRegistry.sol`, `contracts/interfaces/IVersionedReaders.sol`,
  per-organ migration storage/modifiers/events/functions,
  `specs/quint/solidity_lift/upgrade_path.qnt`, and audit docs `STREAM3B-MIGRATE.md`
  / `STREAM3C-VERSION-REGISTRY.md`. **Kept** (now the core safety property):
  Stream 3.A's one-shot `initialize(...)` + irrevocable `renounceOwnership`.
  These deletions predate git history — you will not find them as a diff.
  Acceptance grep (still passes): `grep -rE "VersionRegistry|migrateFromV|markPositionMigrated|migratedAway|onlyRegisteredVersion|IVersionedReaders" contracts/ test/`
  returns zero hits.
- **Status:** **Settled: do not re-fight.** The frozen-core model is a load-bearing
  invariant (INV-6, reformulated in `specs/verbose/00-protocol-architecture.md` §4).
  Do not propose re-introducing on-chain versioning/migration — flexibility is a
  third-party extension concern by design (`specs/AUTONOMOUS_COLLATERAL.md` §9–§10).

### FA-02 — The 2026-05-10 audit generation: 144 findings + 4 "catastrophic" parity gaps

- **Symptom:** A full 10-contract security audit (2026-05-10) produced **144
  findings** (20 Critical / 41 Major / 45 Minor / 38 Info — `audit/README.md`
  aggregate table). A *separate* parity audit (`audit/PARITY-README.md`, same
  date) catalogued ≥150 Rust↔Solidity divergences including **4 "catastrophic
  gaps"**: whole Rust features unported — (1) `Transmuter.execute_transmute`,
  (2) CDP interest accrual / `rates.rs`, (3) RevDist junior/senior routing,
  (4) 7 missing LtvDisco handlers.
- **Root cause:** Early port coverage was incomplete; the parity axis (missing
  features) was not the same axis as security (bugs in present code), and the
  two must never be conflated (`03-KNOWN-BY-DESIGN.md` scope-boundary rule).
- **Evidence & closure arc:** Remediated across Phase M/N and M1/M2 re-audits.
  Current status of the 4 catastrophic gaps, verified against the tree:
  - **execute_transmute → CLOSED.** `transmute(bool cdtIn, uint256 amount, address recipient)`
    exists at `contracts/Transmuter.sol` (function present; ported end-to-end
    with volume window + rate history + fee distribution per
    `audit/PHASE-M-AGGREGATE.md`, item P-1).
  - **CDP accrual / rates → CLOSED.** New `accrue(address owner, uint256[] positionIds)`
    signature, server-side elapsed, frozen-gated (`audit/M2-Cdp-Transmuter-LtvDisco-parity-recheck.md`,
    row C-3). Legacy `accrueGlobal` shim retained.
  - **RevDist junior/senior routing → PRESENT.** `RevenueDistributor.sol` now
    does a 4-way junior/senior/disco/reserve split with a senior-haircut refill
    hook `refillSeniorClaim(...)` into the Transmuter (see contract header
    doc-block and `specs/BAD_DEBT_WATERFALL.md`).
  - **7 missing LtvDisco handlers → CLOSED.** All seven (`updateDeposit`,
    `addDepositTokenRevenue`, `setAffiliate`, `cleanManagerFee`,
    `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`, `createQueue`/`removeQueue`)
    ported and tested (`audit/PHASE-M-AGGREGATE.md`).
- **Status:** **Mostly settled; a tail is open.** Do not re-open the 4 headline
  gaps as "unported" — they are closed. Residual OPEN Transmuter parity items
  remain (`P-3` `repayUserDebt` handler not ported; `P-6`, `P-20`) per
  `audit/PHASE-M-AGGREGATE.md`. **Still open: see** the parity artifact set
  (`M2-*-parity-recheck.md`) and `membrane-port-semantics` for the current
  parity ledger. Note the B-2/P-19 "swap_pool_cdt" item is CLOSED as
  *design-intent* (tranche capital IS swap inventory — a KBD, not a gap).

### FA-03 — F1–F4 production findings, found by the L8 precision control

- **Symptom:** Before the repo's first commit, an L8 audit-recall **precision
  control** (auditing *unmutated* production `Cdp.sol`, not a planted mutant)
  surfaced 4 real bugs, F1–F4.
- **Root cause (per finding):**
  - **F1 (Major):** `liquidate` assumed a full position closure regardless of
    what the engine actually seized — ignored partial seizure.
  - **F2 (Major):** `withdraw` checked price-safety only on *withdrawn* denoms,
    not all collateral.
  - **F3:** `deposit` credited unregistered collateral → phantom credit.
  - **F4:** `deposit` credited nominal amount, not the balance-delta received
    (fee-on-transfer unsafe).
- **Evidence:** `audit/PRODUCTION-FINDINGS-2026-06-09.md` — status banner
  "**ALL IMPLEMENTED + tested (2026-06-10)**". F1's fix left a durable trace:
  the `residualDustValue` "< $1 residual" threshold in
  `contracts/LiquidationEngine.sol` (the fix also closed `LE-D-12`, and a
  peg-debt Critical + `AUC-D-01` + `Min-2` landed same session). The precision
  control scored **0.80** on clean source — an audit-quality metric, not a bug.
- **Status:** **Settled: do not re-fight.** These are fixed + tested. Per the
  dedup rule (`05-VERIFICATION-STATUS.md`), do not re-open F1–F4 or F1-adjacent
  CDP items in new audit passes. Note the *stale-TODO trap*:
  `contracts/LiquidationEngine.sol` still carries a "`< $1 residual` TODO"
  doc-comment that `residualDustValue` already implements — that is
  documentation drift, **not** an open engineering gap.

### FA-04 — The L8 recall lesson: blind auditors miss omissions

- **Symptom:** The first L8 recall campaign (2026-06-09) re-injected 7 historical
  Cdp findings as mutants and scored blind auditors. Result: the auditor **caught**
  `CDP-C-3` (caller-supplied prices — an *added* bad parameter; Brier 0.01) but
  **missed every `missing-asset-transfer` mutant** — `CDP-C-1` (repay),
  `CDP-C-2` (deposit), `CDP-C-5` (closePosition), `CDP-C-6` (liquidate), plus
  `CDP-M-5`/`M-7`.
- **Root cause:** A deleted transfer/burn is an *absence*. There is no bad token
  to flag — you must notice something MISSING in 3000+ lines. LLM auditors reliably
  catch *additions* of bad input and reliably miss *omissions* of a required
  transfer. This is the single most important blind spot for an LLM auditor on a port.
- **Evidence:** `evm-defi-audit/SKILL.md` Debug finds #22/#23; reinforced by
  #28 ("the omission class dominated again — and wears many masks": watermark-
  advance-without-transfer, subtract-baseline-never-initialized-at-entry,
  increment-basis ≠ decrement-basis). The C2 LtvDisco snipe (FA-11) is the
  *inverse* omission — a subtract-baseline never checkpointed at deposit.
- **Status:** **Settled (method).** The fix is procedural and is now the
  **omission-detection mandate** (`audit/artifacts-2026-07/04-REVIEW-CHECKLIST.md`
  §0): for EVERY state-mutating function, mechanically build the parity table —
  every accounting mutation must have a matching, *amount-bounded* transfer/mint/burn.
  `audit-recall.js`'s method-equipped framing now reads Steps 1–3 of
  `evm-defi-audit/SKILL.md` (excluding `## Debug finds`) so the *method*, not the
  answer key, reaches the auditor. Do not treat "the auditor passed" as
  sufficient without the parity table. See `evm-defi-audit` and `audit/seed-corpus/README.md`.

---

## Era 1 — Repo genesis and the USDC / liquidation arc (2026-06-10 → 06-22)

### FA-05 — Auto-checkpoint silently dropped new files

- **Symptom:** A branch that should compile didn't — auto-checkpoint commits had
  captured edits to `Cdp.sol`/`Auction.sol` but not the **new files those edits
  depend on** (`lib/UsdcCustody.sol`, `interfaces/IFiatTokenBlacklist.sol`, mocks,
  `lib/DeploymentDefaults.sol`).
- **Root cause:** An auto-checkpointing mechanism (agent/IDE-driven, `git add -u`
  style) staged only *tracked* modifications and silently ignored *untracked* new
  files. A branch can look committed and still be missing its own dependencies.
- **Evidence:** `36e9d98` (2026-06-16), message: *"The auto-checkpoint commits
  captured the Cdp.sol/Auction.sol edits but missed the new files they depend on."*
  Caught and repaired in the very next commit before merge.
- **Status:** **Settled.** Standing trap: **after any auto-checkpoint, run
  `git status` and confirm no untracked source/test file is left behind before
  relying on a build.** `git add -u` is not `git add -A`.

### FA-06 — USDC auction-flag: added then reverted within the same session

- **Symptom:** A `hasGoneThroughUSDCAuction` per-position flag + `markUsdcAuctionEnded`
  (replacing the direct `routeFrozenToBadDebt`) + a new `liquidate()` STEP 2.6 was
  built to make bad-debt routing of frozen (blacklisted) USDC "bot-runnable" — then
  fully reverted ~25 minutes later, same author, same day.
- **Root cause:** The mechanism was over-engineered *without first checking the
  incentive model*. Bots chase profitable liquidations (the caller fee). A frozen
  USDC position has **no residual value** — so a bot wouldn't call `liquidate` on
  it any more than it would call `conclude`. The flag + reset + extra `liquidate`
  branch added a 2-call flow and new state for **zero real incentive gain**. Its
  own add-commit message already flagged the weakness: *"the incentive is still
  weak — no value is left in the position."*
- **Evidence (full arc, 2026-06-17):**
  `0afb7d9` (20:48) add → `5ede667` (21:06) `git revert` of merge `4f07908` →
  `5ff6517` (21:13) merge-the-revert, with the verdict in the message:
  *"a value-less frozen position wouldn't attract them via liquidate any more
  than via conclude … Restore the simpler direct conclude → routeFrozenToBadDebt."*
  Baseline it reverted to was set by `ccd0d24`/`26dfd43` (frozen-USDC valued at 0
  in `_liquidationPrices`; standard cascade leaves frozen USDC via
  `_applyPartialLiquidation`, solvency assertion skipped since residual debt is
  intentionally backed by not-yet-liquidatable USDC pending the blacklist auction).
- **Status:** **Settled: do not re-fight.** The current mechanism is the *simpler*
  direct `conclude → routeFrozenToBadDebt`. Do not re-propose a bot-incentive flag
  for frozen-USDC bad-debt routing **unless you first change the incentive model so
  a value-less position actually pays a caller** — otherwise you are rebuilding
  exactly what was measured and thrown away. This is the repo's cleanest example of
  implement→measure-against-goal→revert self-correction.

### FA-07 — SwapRouter v1-vs-02 `deadline` ABI bug → the L0 layer and bug-to-hardening protocol

- **Symptom:** The sell-wall adapter's `ISwapRouter.ExactInputParams` struct
  included a `deadline` field, but the deploy comment pointed at Uniswap
  `SwapRouter02` (`0x68b3…`), whose struct **dropped `deadline`**. The struct as
  written matches the *original* V3 `SwapRouter` (`0xE592…`). Against the intended
  target this would have **mis-encoded the calldata in production** — a silent,
  fund-losing ABI mismatch invisible to any test using a self-written mock.
- **Root cause:** A hand-declared external interface encoded an assumption about a
  third-party contract's ABI that was never checked against the real deployed
  contract — and the project's own mock encoded the *same* wrong assumption, so
  unit tests were green against broken production logic.
- **Evidence:** fix `af8aa90` (2026-06-19) "Fix sell-wall router ABI target
  (SwapRouter v1, not 02) + add edge-case tests."
- **Status:** **Settled — and it created a standing protocol.** Direct response:
  `4ca7b0d` (2026-06-20) added the **L0 external-boundary conformance layer**
  (every hand-declared external interface must have a fork-conformance or
  pinned-selector test) and the **bug-to-hardening protocol**: every bug must
  produce (a) an instance regression, (b) a class detector wired into `forge test`,
  (c) a negative control proving the detector fails on the original bug. *"A Debug
  finds entry with no enforceable hook is half a fix."* This protocol is now
  non-negotiable change control (see `membrane-change-control`, `formal-verification`).
  Do not add a hand-declared external interface without an L0 conformance test.

### FA-08 — Disco double-transfer, hidden by a mock-tautology blindspot

- **Symptom:** `RevenueDistributor.distribute()` STEP D-9 did
  `cdt.safeTransfer(disco, x)` and *then* called `addExcessYield` — but the real
  `LtvDisco.addExcessYield` **pulls** via `safeTransferFrom`. Value moved twice;
  and with no approval set, it would have reverted in production.
- **Root cause:** Same class as FA-07 — a self-written mock encoded the wrong
  assumption. `MockDisco` recorded `totalReceived += amount` **without ever pulling**,
  so unit tests were green against broken production logic (a "mock-tautology
  blindspot": the mock is written to agree with the code under test).
- **Evidence:** `edccc10` (2026-06-20) "fix disco double-transfer." Fixed via
  `_creditDisco` (forceApprove + let the sink pull), matching the pre-existing
  correct `_creditTrancheRevenue` path. Logged as `evm-defi-audit` Debug find #27.
- **Status:** **Settled.** Standing trap: **a mock that records receipt without
  modeling the real transfer *direction* (push vs pull) proves nothing.** For any
  cross-organ value move, verify push/pull against the *real* sink, not the mock.
  Note: the `RevenueDistributor.sol` "TODO log" comments on unwired sinks are
  largely stale relative to this fix (held-revenue ledgers now exist) — a doc-drift
  follow-up, low risk.

### FA-09 — The drift gate was silently doing nothing (`xargs` quote bug)

- **Symptom:** The port-parity drift gate (`specs/scripts/check_drift.sh`) appeared
  to be running but was actually a no-op — it never reached its Part 2 (the actual
  line-range/drift check).
- **Root cause:** Cell-trimming used `echo "$cell" | xargs`, which parses the cell
  as a shell word list. An apostrophe in any source/note cell (e.g. "every organ's
  safety") threw `xargs: unterminated quote`; under `set -e` that killed the whole
  gate before the drift check ran. **The port-parity gate had been silently doing
  nothing.**
- **Evidence:** `735a890` (2026-06-20) "fix drift-gate quote bug." Fixed with a
  quote-safe parameter-expansion trim.
- **Status:** **Settled — but a *related* gate weakness is still live.** The
  `xargs` bug is fixed. **Still open: see** the CI drift gate itself:
  `.github/workflows/drift.yml` checks out `membrane-core` with **no `ref:`
  specified** (line ~25), so it uses that repo's default branch (`main`, ~11
  months stale) rather than the canonical `new-age-cdp`. The gate runs, but
  against a stale baseline. **Flag it; do not route around it** (see
  `membrane-change-control` for the change-control posture, and
  `membrane-port-semantics` for the source-of-truth policy). Meta-lesson: a green
  gate that never actually executes its check is worse than a red one — assert the
  gate *reaches* its assertion.

### FA-10 — LiqQueue wired to CDP not the Engine; missing BURNER_ROLE grants

- **Symptom:** Two cross-organ wiring bugs surfaced only once *integration* /
  *full-deploy* tests existed — invisible to any single-organ unit test (each unit
  test wires its own isolated stack).
- **Root cause:**
  - `liqQueue.initialize(cdp)` wired the CDP as the caller, but the
    **LiquidationEngine** — not the CDP — is the actual caller of `q.liquidate`.
  - The full 20-organ deploy separately surfaced **two missing CDT `BURNER_ROLE`
    grants** (to `LiqQueue` and to `RevenueDistributor`) that the narrower core
    deploy script never needed.
- **Evidence:** `eb6b349` (2026-06-20) queue + bad-debt real-CDP integration tests;
  `eba2123` (2026-06-20) full 20-organ deploy script with a **conformance gate**.
- **Status:** **Settled — and it created the deploy-conformance gate.** Standing
  rule: cross-organ auth/role wiring is only provable by a **full-system deploy +
  conformance gate**, never by unit tests. See `membrane-run-and-operate` (deploy
  anatomy + conformance gates) before touching wiring or role grants. Related
  framing fix same era: `f8f0c87` corrected the mainnet deploy checklist's
  collateral basket from a Cosmos/Osmosis set (ATOM/OSMO/allBTC/NobleUSDC) to EVM
  majors (WETH/WBTC/USDC/wstETH), all values TBD pending a real EVM risk model.

---

## Era 2 — The 2026-07 audit wave and frontend views (2026-07-05 → 07-06)

### FA-11 — The 2026-07 security wave: C1–C7 and the deferred H6/H8

- **Symptom:** A 7-cluster read-only Sonnet fan-out (2026-07-05, remediated
  2026-07-06) surfaced 6+ criticals and a large High/Medium tail. Roughly half the
  criticals were the omission class from FA-04, each wearing a different mask.
- **Findings and current status** (verified against
  `audit/artifacts-2026-07/00-EXECUTIVE-SUMMARY.md` + `06-REMEDIATION.md`):

  | ID | One-line | Status |
  |---|---|---|
  | C1 | `Staking.claimRewards` advances watermark, never transfers/mints | **DE-SCOPED** — Staking not deployed (FA-13) |
  | C2 | LtvDisco fresh deposit snipes the entire historical revenue pool (`revenueClaimedOf` never checkpointed at deposit) | **FIXED** — deposit-time checkpoint; `test_submitDeposit_C2_freshDepositCannotSnipeRevenue` |
  | C3 | LE passes full `sentAmount` while capping only CDT budget → over-seizure + fictitious bad debt | **FIXED** — `_step4_lqQueue` bounds seizure; `test_LE_C3_QueueSeizureBoundedToBudget` |
  | C4 | Vesting `addAllocation` skips `onlyOwner` when `vp_provided==false` → instant-vest mint | **FIXED** — create branch unconditionally owner-gated |
  | C5 | Acquisition `sendAcquisitionRewardsToDisco` mints caller-supplied amount, `>0` only, no reentry guard | **FIXED** — mints own accrued entitlement + replay guard |
  | C6 | Transmuter `PROPORTIONAL`/`PAIRED`-fallback exits pay raw balance, don't net `seniorRefillEscrow` (CDT branch does) | **FIXED** — both branches net escrow + `invariant_escrow_is_backed` |
  | C7 | Governance trusts caller-supplied voting power; `stakingVotingPower` set but unread → zero-stake takeover | **DE-SCOPED** — documented Phase-C interim stub; Governance not deployed (FA-13) |

- **Root cause pattern:** C2/C6 are the omission class (uninitialized reward-debt;
  escrow not netted on a branch); C3 is amount-basis mismatch (cap one quantity,
  pass another uncapped); C4/C5 are access-control/mint-bound gaps.
- **Deferred Highs (analysis complete, NOT fixed):**
  - **H8 — Transmuter post-wipeout share resurrection: fix ATTEMPTED AND REVERTED.**
    A per-tranche share "generation" counter is the right shape, but
    `test_seniorHaircut_stackedFifoRefill` caught that it **conflicts with the
    senior-refill epoch accounting** — the senior tranche's `vault_token_supply` is
    load-bearing for `_openHaircutEpoch`'s pro-rata refill snapshots; resetting it
    on re-seed underflows the refill math. Reverted cleanly (276 Transmuter tests
    green). A correct fix needs per-generation supply tracking + formal
    re-verification. **Do not re-attempt the naive generation-counter reset** — it
    is already known to break senior-refill epochs.
  - **H6 — LiqQueue `liqPremium` is dead code.** Confirmed against Rust `bid.rs:607-608`
    (premium prices a bid at `oracle_price × (1 − liq_premium)`). The port replaced
    price-based collateral with fixed-pool pro-rata
    (`slotCollateral = sentAmount × cdtConsumed / wantTotal`), which has no place
    for a per-bid price — so `liqPremium` never affects payout and every rational
    bidder bids `MIN_PREMIUM`. Restoring it is a **model-level re-architecture** of
    the LiqQueue↔LiquidationEngine interface (would also touch C3 sizing and Liquity
    S/P accounting) — deliberately not rushed.
- **Evidence:** `audit/artifacts-2026-07/{00,01,05,06}-*.md`. Fixes carry named
  regression tests (table above). Halmos symbolic layer for the CDP ledger Highs
  was **not run** (halmos not installed) — flagged as follow-up in
  `06-REMEDIATION.md`.
- **Status:** **Mostly settled; H6 and H8 still open.** Do not re-open C2–C6 (fixed
  + tested) or re-flag C1/C7 as surprises (de-scoped, deploy-gated). **Still open:
  see** `06-REMEDIATION.md` for H6/H8 and `membrane-research-frontier` for the
  re-architecture framing. Note the wave-C IDs (C1–C7) are a *distinct* ID space
  from the 2026-05 findings and the seed-corpus `CDP-C-*` seeds — do not conflate.

### FA-12 — CdpRouter: blocked memo → positionOperator approved → shipped

- **Symptom:** A periphery `CdpRouter` (`depositAndBorrow` / `repayAndWithdraw`)
  was found **infeasible** as designed.
- **Root cause:** `Cdp.increaseDebt` and `Cdp.withdraw` hard-gate `p.owner ==
  msg.sender` and pay only to `msg.sender`. `deposit`/`repay` were already
  delegation-friendly (funds pulled from caller, credited to a `positionOwner`
  param), but no delegation/operator/approval primitive existed for the debt/withdraw
  side. A stateless router literally could not act on a user's behalf.
- **Evidence & resolution:** `42630ed` (2026-07-06) shipped the blocked feasibility
  memo `docs/CDPROUTER-DESIGN.md` (explicitly "decision needed before router work").
  The owner **approved** the minimal opt-in diff (2026-07-06,
  `03-KNOWN-BY-DESIGN.md` → "## Intentionally unwired / dead code" → the "Position
  operators + owner-targeted payouts" bullet; the register has no numbered items)
  and it **shipped**: `contracts/Cdp.sol` now has
  a `positionOperator[owner][op]` mapping, `setPositionOperator(operator, approved)`,
  an `_authorizedFor(positionOwner)` gate on `withdraw`/`increaseDebt`, and payouts
  retargeted `msg.sender → p.owner`. Consumed by `contracts/periphery/CdpRouter.sol`
  (present in tree).
- **Status:** **Settled.** `positionOperator`/`_authorizedFor` is **PORT-ONLY** (no
  Rust counterpart) and is registered under KBD's "Intentionally unwired / dead
  code" section ("Position operators" bullet) — **do not flag it as parity
  drift.** It is an approval-phishing surface (parallel to ERC-721
  `setApprovalForAll`); the memo's security mitigations should be re-checked against
  the shipped `CdpRouter.sol` if you touch it. See `membrane-port-semantics` for the
  PORT-ONLY surface list.

### FA-13 — Staking payout gap ruled KNOWN-BY-DESIGN; Governance C7 is a deploy-gated stub

- **Symptom:** Two independent staking gaps: (1) **no producer** —
  `Staking.depositFee` lists RevDist/CDP/auction as fee sources "when wired," but
  no production contract calls it (RevDist routes junior/senior/disco/reserve +
  founder-skim only); (2) **no payout** — `Staking.claimRewards` computes `claimed`,
  zeroes accrual, emits an event, but **transfers/mints nothing** (contradicting its
  own NatSpec). Staking rewards are "doubly dead."
- **Root cause / ruling:** Not a bug — a **design decision**. The protocol owner
  ruled (2026-07-06) that **Staking is not in use in the port**; no fee source will
  ever be wired; the frontend's `pendingRewards*` views correctly return 0.
- **Evidence:** finding `8ab13bc` (W2 views + payout-gap finding) → resolution
  `04ba404` (2026-07-06, current HEAD) "Resolve staking payout-gap finding:
  KNOWN-BY-DESIGN, contract not in use." Canonical:
  `docs/STAKING-REWARDS-PAYOUT-GAP.md`; register: `03-KNOWN-BY-DESIGN.md` → the
  "## Intentionally unwired / dead code" section, "Staking contract is NOT IN USE" bullet.
  This is why wave-C C1/H9/H10 were de-scoped (FA-11).
- **Status:** **Settled (deploy-gated).** **Parity audits must not flag staking
  revenue as drift.** But the de-scoping rule is conditional: the mechanism is
  recorded as *live-if-deployed* — **re-deploying Staking (or Governance) re-opens
  the gate.** Governance C7 (FA-11) is the sibling case: caller-supplied voting
  power is a documented Phase-C interim stand-in and a **complete governance-bypass
  primitive as written** — do not ship it live without wiring real stake reads
  (`03-KNOWN-BY-DESIGN.md` → the "## Governance (interim Phase-C stand-in)" section).

---

## Retirement ledger — ideas deliberately called off

### FA-14 — Volatility tracker: SUSPENDED (a clean retirement example)

- **Symptom / proposal:** A natural TWAL-oracle extension — a per-asset rolling
  buffer of price observations yielding a realized-volatility metric for dynamic
  LTV / liquidation-threshold tuning.
- **Root cause of retirement:** Deliberately **suspended** (2026-04-30). It would
  introduce a new param surface (window length, weight scheme, threshold mappings)
  that expands the access-control review burden **before its risk benefit is
  proven** — against the frozen-core minimalism posture (FA-01).
- **Evidence:** `specs/OPEN_QUESTIONS.md` §3 "Volatility tracker — SUSPENDED."
  Explicit prohibitions: do **not** implement the tracker, add any
  `var volatility_for` / `VOLATILITY_BUFFER` storage, or reference a volatility
  metric from any organ's invariant or action.
- **Status:** **Settled: do not implement.** This is the template for an *idea
  retirement* — a proposal killed on cost/benefit grounds and documented so it is
  not silently rebuilt. If the risk case is ever proven, it re-enters via
  `membrane-research-methodology`'s idea lifecycle, not as a drive-by addition.
  Related open design questions (e.g. oracle-derived initial LTV) live in
  `specs/OPEN_QUESTIONS.md`; the open *research* tail is in
  `membrane-research-frontier`.

---

## How to add a new entry

When an investigation reaches a resolution (fixed / reverted / parked /
known-by-design / open):

1. Claim the next `FA-NN` id (never reuse or renumber).
2. Write it as **Symptom → Root cause → Evidence → Status**, anchored on commit
   hashes / doc sections / function names (not volatile line numbers).
3. Verify every hash with `git show --stat <hash>` and every doc claim by
   reading the cited file. A wrong archaeology entry is worse than none.
4. End with the blunt verdict: `Settled: do not re-fight` or
   `Still open: see <where>`.
5. If it is a *bug*, it must also satisfy the bug-to-hardening protocol (FA-07)
   and, if it changes a `CAPITAL_LOSS_SURFACE` row, obey the row-before-handler
   rule — see `membrane-change-control`. This skill records; it never routes
   around change control.
6. If it is a KBD ruling, the authority is `03-KNOWN-BY-DESIGN.md`; add the FA
   entry as the *narrative*, and cross-reference the register item number.

## Provenance and maintenance

Volatile facts are dated **as of 2026-07-08** against a dirty working tree
(HEAD `04ba404`). Re-verify by group:

| Claim group | Re-verify command (from repo root) |
|---|---|
| All FA commit hashes still resolve | `for h in 04ba404 36e9d98 0afb7d9 5ede667 5ff6517 af8aa90 4ca7b0d edccc10 735a890 eb6b349 eba2123 42630ed 8ab13bc; do git log -1 --format='%h %ci %s' $h; done` |
| No files ever deleted in git history (FA-01/05) | `git log --diff-filter=D --summary --all` (expect empty) |
| FROZEN-CORE removal complete (FA-01) | `grep -rn "VersionRegistry\|migrateFromV\|onlyRegisteredVersion\|IVersionedReaders" contracts/ test/` (expect empty; BRE `\|` alternation — do NOT use `-E`, which makes `\|` a literal and matches nothing → a false "removal complete") |
| Catastrophic gaps closed (FA-02) | `grep -n "function transmute" contracts/Transmuter.sol`; `grep -n "refillSeniorClaim" contracts/RevenueDistributor.sol`; parity status in `audit/M2-*-parity-recheck.md`, `audit/PHASE-M-AGGREGATE.md` |
| positionOperator shipped (FA-12) | `grep -n "setPositionOperator\|_authorizedFor" contracts/Cdp.sol`; `ls contracts/periphery/CdpRouter.sol` |
| Wave-C statuses (FA-11) | `sed -n '1,45p' audit/artifacts-2026-07/00-EXECUTIVE-SUMMARY.md`; H6/H8 in `audit/artifacts-2026-07/06-REMEDIATION.md` |
| Staking KBD ruling (FA-13) | `git log -1 --format='%s' 04ba404`; `sed -n '1,20p' docs/STAKING-REWARDS-PAYOUT-GAP.md`; `grep -n 'Staking contract is NOT IN USE' audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` |
| Volatility tracker still SUSPENDED (FA-14) | `grep -n -A6 "Volatility tracker — SUSPENDED" specs/OPEN_QUESTIONS.md` |
| Drift gate still points at stale core branch (FA-09) | `grep -n "ref:\|membrane-core" .github/workflows/drift.yml` (expect a checkout of `membrane-core` with NO `ref:`) |

If any command's output diverges from the entry it backs, update the entry (or
mark it UNVERIFIED with the date and reason) — do not leave a stale runbook.
