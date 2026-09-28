---
name: membrane-change-control
description: >
  How changes get classified, gated, and merged in membrane-solidity, and the
  non-negotiable rules you must not route around. Load this BEFORE you open a PR,
  merge a branch, or write a commit message here; before you "just fix a bug"
  (there is a mandatory 3-artifact protocol); before adding a governance param
  (there is a design-review gate that runs BEFORE you write the handler); before
  an audit pass (a register must be read first); when a CI check is red and you
  need to know whether a red `--sizes` build is YOUR regression or the accepted
  known-red EIP-170 trio (can I add a size override? — no; don't route around it);
  when you touch a .sol, a .qnt spec, SPEC_MAP, or a deploy script and need to know
  which gates fire. Trigger phrases: "open a PR", "merge this", "commit message",
  "which CI gate", "why did drift.yml fail", "is the known-red --sizes build my
  regression", "bug-to-hardening", "the KNOWN-BY-DESIGN gate/register (read before
  an audit pass)", "PORT-ONLY", "CAPITAL_LOSS_SURFACE", "spec sync", "can I revert
  this". (To WHY EIP-170 breaks the build → membrane-build-and-env; to AUTHOR a
  KNOWN-BY-DESIGN entry → membrane-docs-and-writing.)
---

# membrane-change-control

The rulebook for landing a change in `membrane-solidity` at a principal-engineer
standard. Run every command from the repo root `/Users/EBmic/membrane-solidity`.

This repo is a Solidity port of a Rust/CosmWasm protocol (**Membrane**). The Rust
repo `membrane-core` is the parity source-of-truth. **Quint** is a state-machine
spec language; **Lean**/**Certora**/**Halmos** are formal-proof tools. You do not
need to know any of them to follow this skill — you only need to know which gate
each touches and what fails a PR.

**Two terms used throughout:** an **"organ"** is one protocol contract/module
(Cdp, Transmuter, LtvDisco, …). **L0–L8** are the numbered verification layers
defined in the **formal-verification** skill (e.g. L0 = external-boundary
conformance, L6 = differential spec-trace replay, L7 = mutation kill tests,
L8 = self-hardening audit) — this skill references them by number only.

## When NOT to use this skill

- HOW to run/interpret a gate's tooling (coverage, mutation, invariants) → **membrane-diagnostics-and-tooling**.
- HOW to build / why EIP-170 breaks the build → **membrane-build-and-env**; the launch plan to fix it → **membrane-launch-campaign**.
- The Rust↔Solidity parity method and PORT-ONLY semantics in depth → **membrane-port-semantics** and the global **port-parity-audit** skill.
- The mechanics of editing a verbose spec → the repo-local **sync-verbose-specs** skill.
- The 3-artifact protocol's verification-layer details → the repo-local **formal-verification** skill.
- The audit method itself → the repo-local **evm-defi-audit** skill.
- Templates for a design memo / KNOWN-BY-DESIGN entry → **membrane-docs-and-writing**.

This skill is the *process and non-negotiables*. Those siblings are the *how-to* for each step.

---

## 1. The de-facto change process

One unit of work = one topic branch = one merge commit into `master`. Verified from
`git log` as of 2026-07-08.

### Branch naming: `<type>/<slug>`

Prefixes actually used in history: `feat/`, `fix/`, `chore/`, `test/`, `docs/`,
`ci/`, `revert/`. Real examples:

| Branch | Merge commit |
|---|---|
| `feat/full-system-deploy` | `7199c8e Merge feat/full-system-deploy: full 20-organ deploy script + conformance gate` |
| `fix/sell-wall-router-abi-and-tests` | `f98d8a9 Merge: sell-wall router ABI fix (v1 SwapRouter) + edge-case tests` |
| `chore/l0-external-boundary-conformance` | `78d8e18 Merge: L0 external-boundary conformance + bug-to-hardening protocol` |
| `ci/deploy-conformance-gate` | `ffae0ca Merge ci/deploy-conformance-gate: run deploy-conformance sims in CI` |
| `revert/usdc-auction-flag` | `5ff6517 Merge: revert the hasGoneThroughUSDCAuction flag (over-complex)` |

Do NOT imitate the earliest commits (`f2bb187`, `19c9d99`, `5bb6555 "partial
lliquidation"`, `168a8c0 "checkpoint  o"`). Those are a pre-discipline bulk-import
phase, superseded by the `type/slug` convention.

### Merge style: squash-then-merge-with-summary, never fast-forward-silent

Each branch typically shows **two** commits in the log: the work commit, then a
`Merge: ...` commit. The merge summary is a real sentence, not "Merge branch X".

- Ungrouped work: `Merge: <what landed>` — e.g. `78d8e18 Merge: L0 external-boundary conformance + bug-to-hardening protocol`.
- Descriptive branch: `Merge <branch>: <what landed>` — e.g. `71a65b4 Merge docs/deploy-notes-evm-collateral: EVM collateral framing + note A rewrite`.

### Commit-message conventions (from real commits)

- **Conventional-ish prefix on the work commit** (not strictly enforced):
  `eba2123 feat(deploy): full 20-organ system deploy script with conformance gate`,
  `b8ed3af ci(foundry): run deploy-conformance sims so wiring bugs gate PRs`,
  `edccc10 feat(revdist): post-deploy sub-sink wiring + flush-held; fix disco double-transfer`,
  `38c877f docs(deploy): mainnet operational checklist in DeployFullSystem`.
- **Body = bullet list of what changed**, with explicit callouts. **PORT-ONLY**
  surfaces are named in the body (see rule N4). Example `e1fda69`: "MembraneToken
  gains OZ v5.6.1 ERC20Permit ... PORT-ONLY, flagged for its own security review."
- **State the test count in the message** when the suite was run. Real examples:
  `e1fda69` — "Full suite with all workstreams: 1834 passed, 0 failed." `5ff6517`
  — "1773 tests green." Bump/restore counts are stated so a reviewer can see the
  delta (the revert dropped from 1774 → 1773 = one gate test removed).
- **`Co-Authored-By` trailer on every commit, verbatim.** Two forms appear, both
  `<noreply@anthropic.com>`:
  - `Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>`
  - `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`
  Use the trailer for the model that co-authored the work.
- A `W<N>:` workstream-tag prefix (`c59b5d4 W1: ...`, `e1fda69 W3+W5: ...`) appears
  on the most recent `frontend-support-views` push. That is a sprint-local scheme
  for one multi-workstream branch — do NOT adopt it as the general convention.

### A "resolve finding" commit is a valid unit of work

`04ba404 Resolve staking payout-gap finding: KNOWN-BY-DESIGN, contract not in use`
— body is a dated protocol-owner ruling plus an instruction to future auditors
("Parity audits must not flag staking revenue as drift."). This is the git-level
twin of a KNOWN-BY-DESIGN register entry (rule N3).

---

## 2. CI gates — every workflow and what fails a PR

Four workflows in `.github/workflows/`. Verified against the files as of 2026-07-08.

| Workflow | Trigger | Steps that can fail a PR |
|---|---|---|
| **foundry.yml** | every `pull_request` + push to `main` (30-min job) | `forge build --sizes`; EIP-170 size gate; **selector-conformance gate**; chunked test matrix; deploy-conformance sims; coverage thresholds |
| **drift.yml** | every `pull_request` (10-min job) | `check_drift.sh` (SPEC_MAP staleness + Solidity-existence); Quint baseline-tree parity vs `membrane-core` |
| **lean.yml** | `pull_request` **only** on path filter | `lake build` |
| **certora.yml** | push to `main` **only** | per-spec `certoraRun` (secret-gated) |

### foundry.yml — the primary gate (`foundry.yml`)

1. Checkout `submodules: recursive`; install Foundry `stable` (floats, not pinned).
2. **`forge build --sizes`** (`foundry.yml:34`). **KNOWN-RED — see §3.**
2b. **Selector-conformance gate** — `python3 scripts/check-selector-conformance.py
   --advisory`, in the `build-and-size` job (reuses that job's `out/` artifacts;
   ABIs only, seconds). Diffs every in-repo interface's compiled selectors against
   the contract wired to it in `script/DeployFullSystem.s.sol`. Fails on (a) a
   declared-but-unimplemented selector, (b) an interface used as a call target but
   **unclassified** in `scripts/selector-conformance.json`, (c) a map entry whose
   interface no longer exists.

   Like §3's size gate it carries an accepted-red baseline — the `waivers` block,
   which IS the defect register. Green on merge, red on anything new. **Deleting a
   waiver is how a defect gets closed; adding one to clear a red gate without
   checking reachability in the deploy script is routing around it (see §4).**

   Exists because Solidity type-checks `IFoo(addr).bar()` against the interface,
   never against what `addr` implements — so a call to a selector the callee lacks
   compiles clean and either reverts hard or is swallowed by a `try/catch`. Three
   shipped defects had that shape; the sweep that added the gate found six more.
   A `.claude/hooks/check-selector-conformance.sh` PostToolUse hook runs the
   build-free half at edit time so you learn before CI.

3. **`forge test -vvv`** (`foundry.yml:37`), capped at `timeout-minutes: 5`.
4. **Deploy-conformance sims** (`foundry.yml:47-53`): runs
   `forge script script/DeployLiquidationCore.s.sol` and
   `forge script script/DeployFullSystem.s.sol` with
   `--sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38`. Each script ends in a
   `require()` conformance block; a revert makes `forge script` exit non-zero and
   fails the PR. This exists because unit/integration tests each wire their OWN
   isolated stack, so a cross-organ mis-wire in a deploy script is invisible to
   `forge test` (incident behind it: rule N-wiring below).
5. **Coverage thresholds** (`foundry.yml:55-107`): runs
   `forge coverage --ir-minimum --no-match-coverage 'test/|script/' --report summary`,
   then a Python parser extracts the `| Total` row and enforces **line ≥ 95%,
   branch ≥ 90%** (`MIN_LINE=95`, `MIN_BRANCH=90`). A missing/malformed Total row
   also hard-fails (`exit 2`). `--ir-minimum` is mandatory: full instrumentation
   under `via_ir` blows the stack on wide structs.

### drift.yml — spec-drift + Quint parity (`drift.yml`)

Two independent checks; either fails the PR:

- **`check_drift.sh`** (`specs/scripts/check_drift.sh`, base ref = PR base):
  - **Part 1 (Rust drift):** for each `SPEC_MAP.md` row, if the referenced source
    file's last-modifying SHA ≠ the row's `Last synced commit` SHA **AND** this
    PR's diff touches that file, it fails. It fires only on the *intersection* of
    (source drifted) AND (PR touches it) — "cheap and deterministic" by design
    (`check_drift.sh:7-11`). Rows with SHA `<pending-init-sync>` or `—` are skipped.
  - **Part 2 (Solidity existence):** every `.sol` reference in SPEC_MAP must still
    exist, and any cited line range must lie within the file's current length
    (`check_drift.sh:87-159`). Catches stale line numbers after a refactor.
- **Quint baseline-tree parity** (`drift.yml:38-73`): checks out sibling
  `membrane-core` and runs `diff -r` between
  `membrane-core/specs/quint/{lib,organs,shared,infrastructure,compositions,tests}`
  and the matching `membrane-solidity` subtree. **Any diff fails the PR.** The
  Solidity Quint tree is strictly downstream of the Rust repo's. Only
  `solidity_lift/` may exist on the Solidity side alone.

  > **KNOWN DEFECT — flag, do not route around.** `drift.yml:22-28` checks out
  > `${{ github.repository_owner }}/membrane-core` with **no `ref:`** and
  > `fetch-depth: 1` → it pulls that repo's **default branch (`main`)**, which is
  > ~11 months stale. The actual parity source-of-truth is `membrane-core` branch
  > `new-age-cdp` (tip `c87c2ff70035603998fdb9d7d77d07b68339d8df` — the same SHA
  > used as the "pre-sync" sentinel in `SPEC_MAP.md`). So this job compares
  > against the wrong tree. And if the checkout fails entirely the step is
  > `continue-on-error: true` and the parity job **warns and passes**. Treat green
  > Quint parity as weak evidence until this is fixed; do not "fix" a parity diff
  > by matching the stale `main`.

### lean.yml — path-filtered proofs (`lean.yml`)

Runs **only** when a PR touches `contracts/lib/Math.sol`, `specs/lean/**`, or
`.github/workflows/lean.yml` (`lean.yml:4-8`). Installs Lean via
`specs/lean/lean-toolchain` and runs `lake build`. Most PRs never trigger it — but
any change to the math primitive in `contracts/lib/Math.sol` does.

### certora.yml — push-to-main, secret-gated (`certora.yml`)

Runs on **push to `main` only**, not on PRs. Gated on the `CERTORA_KEY` secret: if
absent it warns and skips the whole job (`certora.yml:24-32`). If present, pins
solc 0.8.28 and runs `certoraRun <spec> --rule_sanity advanced` over every
`certora/*.spec`; any spec failure fails the job. Because it is push-only, it never
blocks a PR — a regression here surfaces after merge, so do not rely on it as a
pre-merge gate.

---

## 3. The known-red build: `forge build --sizes` (EIP-170)

**`forge build --sizes` currently exits non-zero** — reproduced against the working
tree on 2026-07-08. EIP-170 caps deployed runtime bytecode at **24,576 B**; these
contracts breach it (working-tree measurements, `forge build --sizes`):

| Contract | Runtime (B) | Runtime margin (B) | Initcode margin (B) |
|---|---|---|---|
| `Cdp` | 49,802 | **−25,226** | **−1,917** |
| `LtvDisco` | 48,144 | **−23,568** | +90 (2026-07-11 refresh; was 47,068 / −22,492 / +1,166) |
| `Transmuter` | 37,910 | **−13,334** | +9,727 |

> Canonical byte table: `membrane-launch-campaign` §1.2 (source of truth). These are duplicated here for the red-build triage and rot together as the WIP lands — re-measure before quoting.

The prior discovery run measured slightly smaller figures against **clean HEAD**
(`04ba404`): `Cdp` 46,631 B, `LtvDisco` 42,288 B, `Transmuter` 34,907 B — the
working tree (the in-flight bad-debt waterfall rework) has grown them. Either way,
the step fails; `foundry.yml:34` runs the bare command with no size-limit override.

**What this means for PR hygiene:**

- A red `build / test / coverage` job caused by the EIP-170 size error is the
  **expected baseline**, not your regression. Confirm it is *only* the size error:
  `forge build --sizes 2>&1 | tail -5` should end in
  `Error: some contracts exceed the runtime size limit (EIP-170: 24576 bytes)` and
  nothing else. If `forge build` (without `--sizes`) succeeds, compilation is fine.
- Do NOT treat this red as license to ignore the whole job — `forge test`, the
  deploy sims, and coverage still run locally and still gate correctness. Run them
  directly: `forge test -vvv` and `scripts/coverage.sh`.
- Do NOT silently add `--ignore-eip-3860` / a size override to the workflow to make
  it green. Shrinking these contracts under 24,576 B is a tracked launch blocker —
  it is owned by **membrane-launch-campaign**, not worked around here.
- Deploy/dev paths already route around size at *execution* time (`script/anvil-test.sh`
  uses `anvil --code-size-limit 49152` and `forge script --disable-code-size-limit`).
  That is a dev affordance, not a fix, and it does not apply to the `--sizes` gate.

---

## 4. The non-negotiables

Each rule below has a rationale and the incident that created it. Do not route
around any of them. Stable IDs — cite them, never renumber them.

### N1 — Bug-to-hardening: every bug ships THREE artifacts

No bug is closed by a fix alone. Before it is "done" you must produce
(`formal-verification/SKILL.md:148-176`):

1. **Instance regression** — a test that fails on the bug, passes on the fix.
2. **Class detector** — a mechanical check that catches the *category*, not the one
   occurrence (a mutation kill test, an L0 conformance test, an audit-skill grep
   hook, or a whole new layer if none exists).
3. **Wiring** — the detector runs in the standard workflow (`forge test` / CI).
   `formal-verification/SKILL.md:160`: "A class that is documented but not enforced
   still bypasses the suite and is **INCOMPLETE**."

There is a source→home routing table at `formal-verification/SKILL.md:164-174`
(math→L7 kill test + `mutation_campaign/<name>/REPORT.md`; external ABI→L0
`_AbiMatches`/`_ForkConformance`; deploy/wiring→deploy-script `require()` block;
LLM-auditor miss→`evm-defi-audit` Debug-finds + seed corpus; spec/impl drift→L6).

> **Incident.** 2026-06-19, the UniswapV3 sell-wall adapter used
> `ISwapRouter.ExactInputParams` **with** a `deadline` field (Uniswap V3
> `SwapRouter`, `0xE592…`) while the deploy comment pointed at `SwapRouter02`
> (`0x68b3…`) whose struct **drops** `deadline` — a production mis-encode. 15+3
> green tests never caught it because the hand-written mock matched the wrong ABI
> (the "mock-tautology blindspot"). Fixed in `af8aa90`; the fix spawned the whole
> **L0 external-boundary conformance** layer in `4ca7b0d` and this protocol.

### N2 — CAPITAL_LOSS_SURFACE row BEFORE the handler

Any new admin/governance parameter that could cause user capital loss gets a row in
`specs/CAPITAL_LOSS_SURFACE.md` **before** you write the handler
(`specs/CAPITAL_LOSS_SURFACE.md:129`, `specs/README.md:233`). The row must name a
recognized mitigation — `TL` (timelock), `GOV` (governance multisig), `CAP`
(hard code cap), `WIN` (onboarding/switching window). "If no mitigation fits, the
param is rejected at design review" (`specs/README.md:233`). This file is a
**pre-code admission gate on new params**, not documentation written after the fact.
The top-level invariant it enforces: no single address can cause capital loss in one
tx or before a public mitigation window elapses
(`AC.inv_no_unilateral_capital_loss_path`, `CAPITAL_LOSS_SURFACE.md:5-9`).

### N3 — Read the KNOWN-BY-DESIGN register BEFORE any audit pass

`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` header: "Read this **before** every
audit pass." Each entry has the shape *what looks wrong → why it's intentional →
canonical source*. Flagging a known-by-design item wastes a review cycle and erodes
trust in the report. You append to it only via a **dated protocol-owner ruling** —
never on your own authority.

> **Incident.** 2026-07-06 staking payout-gap: `Staking.depositFee` has no
> production caller and `claimRewards` (`Staking.sol:402-416`) computes/emits but
> transfers nothing. Rather than "fix" it, the protocol owner ruled it dead surface
> — "Staking earns nothing in the port; no fee source will be wired. Parity audits
> must not flag staking revenue as drift" (`KNOWN-BY-DESIGN.md:75-81`, commit
> `04ba404`, dated ruling `2026-07-06`).

### N4 — Tag PORT-ONLY at the moment of introduction

Solidity-only additions with no Rust counterpart are **PORT-ONLY** and are
pre-exempted from parity audits — but only if you say so at introduction, in **both**
the commit body **and** the durable register (`KNOWN-BY-DESIGN.md:32-36,83-88`).
Known PORT-ONLY surfaces: the 9% founder vest (`Vesting.sol`) + 1% revenue skim
(RevenueDistributor STEP D-2.5 → `FounderRevenue.sol`); `Cdp.positionOperator` +
`setPositionOperator` + the `CdpRouter` periphery; frontend read views; the
`MembraneToken` ERC-2612 permit. Do NOT let a parity audit flag any of these as
drift — but do NOT assume something is PORT-ONLY without a register entry either.

### N5 — Mutation runs in a sandbox; never mutate canonical source

`slither-mutate` rewrites source in place per mutant; a killed run (Ctrl-C, OOM,
timeout) can leave the canonical tree mutated. Always run through
`scripts/mutation-sandbox.sh`, which copies the project to an isolated tree and
keeps canonical read-only from the mutator's POV (`mutation-sandbox.sh:1-22`).
Results land in `mutation_campaign/<name>/REPORT.md`. Never point `slither-mutate`
at `contracts/` directly.

### N6 — Spec-sync obligations on material contract/spec edits

Three coupled obligations when a change is material (new state var, new external
function, changed precondition, new invariant, new REMEDIATION marker, new
cross-organ call):

1. **Paste the PR checklist** from `specs/PR_CHECKLIST.md` into the PR when it
   touches SPEC_MAP-referenced code (updated `.qnt` invariants + bumped
   `Last synced commit`; new handler → new Quint `action` + invariant per
   `require!`/`return Err`; new state var → Quint `var` + SPEC_MAP row).
2. **Run `sync-verbose-specs`** (the repo-local skill) to update the matching
   `specs/verbose/0[0-4]-*.md`. The PostToolUse hook `.claude/hooks/check-spec-sync.sh`
   *reminds* but does not enforce — **materiality is your call, not the hook's**.
   Cosmetic edits (comments/whitespace/imports) → decline explicitly with a one-line
   "Spec-sync skipped: cosmetic." The hook's contract→spec routing:

   | Contracts | Verbose spec |
   |---|---|
   | `Cdp`, `Debt`, `LiquidationEngine`, `LiqQueue`, `lib/CdpInternal` | `01-credit-core.md` |
   | `Transmuter`, `LtvDisco`, `RevenueDistributor`, `Auction` | `02-tranche-disco-revenue.md` |
   | `Governance`, `Staking`, `Vesting`, `Acquisition`, `SystemDiscounts`, `PointsSystem` | `03-auxiliary-economic.md` |
   | `Oracle`, `TwalOracle`, `Collateral`, `lib/*`, `interfaces/*` | `04-infrastructure.md` |
   | anything else under `contracts/` | `00-protocol-architecture.md` |

3. **Bump the SPEC_MAP row** — add/update the row and set `Last synced commit` to
   the current HEAD once the organ's Quint module is reviewed
   (`SPEC_MAP.md:5,7`). This is exactly what `check_drift.sh` Part 1 checks.

### N7 — De-scoping: owner rules a contract not-deployed → findings are de-scoped, not fixed

When the protocol owner rules a contract is **not in the canonical deployment**,
its findings are **de-scoped** (recorded, not remediated) rather than fixed. If the
contract is later re-deployed, those findings **re-open**. Verify deployment status
*before* rating anything on such a contract.

> **Incidents.** Staking (N3) — dead surface, findings de-scoped 2026-07-06.
> `Governance.sol` accepts caller-supplied voting power because Staking isn't wired
> — "It IS a complete bypass primitive as written (C7); the caveat is that it may
> not be deployed live … DO gate deployment on wiring real stake reads. Verify
> current deployment status before rating" (`KNOWN-BY-DESIGN.md:45-51`). The register
> also flags intentionally-dead: `DenomResolver`, `DecimalNormalizer`, `Cdp.freezeTimer`
> (`KNOWN-BY-DESIGN.md:67-73`) — "don't build on them." **Stale (2026-07-08):**
> `DenomResolver` is genuinely unwired, but `DecimalNormalizer` is now WIRED
> (`Oracle.sol:973`, `LtvDisco.sol:3213/3218`) — the KBD:67-73 entry is stale for it;
> flag that drift (cf. membrane-config-and-flags §4), do not treat it as dead.

### N8 — Revert is a first-class outcome

Reverting an over-engineered change is a normal, nameable unit of work, not a
failure to hide. Ship it on a `revert/<slug>` branch with a merge message that
states *why*.

> **Incident.** 2026-06-17, `hasGoneThroughUSDCAuction` flag (`0afb7d9`/`4f07908`,
> 20:48) added a per-position toggle + a new `liquidate` STEP 2.6 to route a frozen
> USDC-only position into bad debt via the bot-run liquidate path. Reverted the same
> session (`5ede667` 21:06, merge `5ff6517` 21:13). Verdict in the merge message:
> "Bots chase profitable liquidations … a value-less frozen position wouldn't
> attract them via liquidate any more than via conclude, so the flag + reset + extra
> branch added a 2-call flow and state with no real incentive gain. Restore the
> simpler direct conclude → routeFrozenToBadDebt." Under 30 minutes, add to full
> revert. Test count moved 1774 → 1773, stated in the message.

### N10 — Invariants are TWO-SIDED, and you must name the attacker's direction

Every conservation-style invariant asserts BOTH bounds, and the test body states
which direction is profitable for an attacker. A bound written only in the safe
direction cannot fail; it is documentation wearing a test's costume.

Before writing `assertLe`/`assertGe` on a ledger, balance, denominator or
accounting total, answer in one line **in the test body**: *which way does an
attacker want this number to move, and what would they gain?* If you cannot
answer, you have not found the attack surface yet — stop and find it.

Corollary, equally binding: **never assert an error-direction property
("rounding lands on the safe side", "over-states, which is conservative",
"self-punishing") in a commit body, NatSpec, or design memo unless a test drives
the adversarial direction and fails without the fix.** "Safe by construction" is
a hypothesis until something has tried to make it unsafe.

> **Incident (R22, 2026-09-07).** `CuratorAllocator.unwind` debited principal
> pro-rata as `principal × shares / held`. The fuzz asserted
> `trackedAum <= routedTotal` — an UPPER bound, i.e. the safe direction — and
> passed 256 runs while a venue-markdown loop drained a 1,000,000e18 ledger to
> ~12,001e18. The exploitable direction was DOWN and was never bounded. The
> commit body had already claimed the debit "only ever errs on the over-stated
> side, which is safe"; that claim was written about code its author had not
> read, and was false. Adding `assertGe(tracked + returned, routed)` caught it
> immediately — and then caught a SECOND, different exploit in the first
> attempted fix. Two bugs, one missing bound.
>
> Root cause worth generalizing: removing a manipulable input from one TERM does
> not remove it from the FORMULA. `principalOf` was mark-free — that was the R15
> fix — but `held` was not: shares bought per unit of principal are
> `amount / sharePrice`, and share price IS the venue mark. A ratio has two
> sides. When you kill a manipulable input, enumerate every term and ask what
> each is derived from, transitively.
>
> Second-order lesson: a test asserting `trackedAum == 0` after a full exit read
> as tidiness, but it FORCED the special case that made the exploit work. When a
> test pins an exact value that an adversary benefits from reaching, ask what
> code that assertion forces into existence.

### N11 — Every landed change gets a written retro. No exceptions.

A change is not done when the gates go green. It is done when the retro is
written. This is a standing owner instruction (2026-09-07), not a suggestion for
large changes only.

Write it in three places, each serving a different reader:

| Where | What goes there | Read by |
|---|---|---|
| `AGENT_BOARD.md` | what was tried and REJECTED, wrong turns with their corrections, findings filed but not fixed | the other lanes, this week |
| the relevant skill (`membrane-change-control`, `evm-defi-audit`, `formal-verification`) | the generalizable rule, as a numbered non-negotiable with its incident | every future session |
| `~/.claude/projects/.../memory/` | the behavioral correction — what I did wrong and the trigger that should fire next time | me, cold-start |

The retro must name **what was believed and turned out false**, not just what
shipped. A retro that only lists what worked has no information in it. Record
the wrong turn, the evidence that killed it, and the trigger that should have
caught it earlier.

Bad retro: "Added tracked AUM ledger, all gates green."
Good retro: "Claimed the rounding erred safe; it didn't; a one-sided fuzz bound
hid it; the trigger is N10."

Rule of thumb: if the retro contains no sentence starting with "I was wrong
about", either the change was trivial or the retro is incomplete.

### N12 — A split-off contract inherits the ORIGINAL contract's authorization

Owner ruling 2026-09-17: *"Anytime a contract is split up, we need to only allow
the previous contract authorization to use it, therefore, CDP should be the only
contract that can call engine.liquidate, there is no reason for that to be a
permissionless call."*

When one source contract — a Rust/CosmWasm contract, or a Solidity contract
carved up for EIP-170 — becomes several deployed contracts, every function on
the split-off piece that was INTERNAL to the original (a private fn, a reply
handler, a SubMsg leg, a step in a chain) is now an `external` function with its
own address. Its caller set MUST stay what it was before the split: the
contract(s) that held that authority. The original's entrypoint keeps the user-
facing surface AND its preconditions; the split-off piece is `onlyX`.

The failure this prevents: the precondition (solvency check, ownership check,
pause gate, reentrancy frame) stays behind on the original, the split-off piece
ships `external` with no caller gate, and anyone walks around the precondition by
calling the piece directly. The callee's own `onlyEngine`/`onlyCdp` gates do NOT
help — they authenticate the split-off piece, which is exactly who the attacker
is now driving.

Apply it at three moments:

1. **Splitting or porting**: for every new `external` on the split-off piece,
   write down who could reach that code BEFORE the split. If the answer is "only
   the original contract", it gets a caller gate in the same commit. "Keepers
   need to call it" is not an answer — keepers call the ORIGINAL entrypoint,
   which forwards (`Cdp.liquidate` already forwards the real liquidator via the
   3-arg `engine.liquidate`).
2. **Reviewing**: an unguarded state-mutating `external` on an organ that another
   organ calls is a finding until a register entry says why it is permissionless
   by design. Views are exempt; a permissionless mutator needs its OWN
   preconditions, stated.
3. **Testing**: a unit test that drives the split-off piece directly from an
   arbitrary address is pinning the defect. Drive it through the original, or
   prank as the authorized caller and add one test that an arbitrary caller
   reverts.

> **Incident (2026-09-17).** In Rust, `liquidate` is a CDP entrypoint with the
> solvency check in front (`liquidations.rs:128-130`); the liquidation steps are
> reply handlers. The port made `LiquidationEngine` its own contract with a
> permissionless `liquidate(positionId, owner)` and left the solvency gate on
> `Cdp.liquidate`. `Cdp.accrueAndReadDebt` / `applyVenueRecall` are `onlyEngine`,
> so they accept the engine — which anyone can drive. Calling the engine directly
> on a HEALTHY position (a) recalls the borrower's deployed venue CDT and burns it
> against their debt, force-unwinding a healthy carry position, and (b) falls
> through Step 2 to `TimerStarted`, arming the 8h delay timer so the window is
> pre-consumed before the position ever enters the band. A `Cdp.sol` comment near
> the solvency gate already noted the recall "would persist against a healthy
> position" and routed AROUND it instead of closing it. Green tests pinned both
> behaviours (`test/Stream4/VenueRecall.t.sol` stages `currentLtv = 0` and asserts
> the recall; the delayed control in `test_LE_InstantMode_NeverArmsTimer` arms a
> timer on a solvent position). Found by an adversarial refuter pass on an
> unrelated change. Per N9 this class gets a GATE, not a reminder: an
> unguarded-mutator scan with a `permissionless-by-design` register.

### N13 — A new revert site lists what MUTATED before it; a new fee base or gate cites the formula it mirrors

Two mechanical checks, each from a bug that a "three-line reuse" shipped
(stable-collateral lane, 2026-09-17, both caught only by adversarial refuter
passes):

1. **Before adding — or newly reaching — a `revert`, enumerate every
   state-mutating step that already ran in the same call.** A revert after a
   mutating step discards that step, and if the inputs are unchanged on retry
   the position is dead-ended. Incident: `LiquidationEngine` Step 1.5 (venue
   recall: burns the borrower's CDT against their debt) runs BEFORE Step 2
   classifies; routing zero-window positions through instant mode's
   `TimerStarted ⇒ revert` rolled every curing recall back, identically on
   every retry. The fix is a lane that commits, not a softer revert.
2. **A new fee base, threshold or gate that claims to mirror an existing
   path must be written in the SAME formula as that path — cite the line.**
   Incidents in one change: the cure lane billed the keeper on the WHOLE
   recall (Step 1.5 recalls up to full debt) while the ordinary path bills on
   the restore-to-borrow-LTV target ⇒ ~3x the fee for the same breach; and its
   "was liquidatable" guard used the credit-price-scaled LTV while
   `Cdp.liquidate`'s gate (`CdpInternal.insolvent`) uses the raw ratio ⇒ with
   CDT off-peg the gate admitted calls the lane then reverted — bug 1 again.

Corollary from the same session: a read-only refuter's "no existing-test
regressions" is a hypothesis; the suite is the evidence (it missed one).

### N14 — A lazily-read snapshot is pinned on EVERY write to its source, not only the decreasing ones

If a value is snapshotted lazily ("read the live balance the first time
someone asks about epoch e"), then every code path that can CHANGE that live
value between the event and the first read must materialize the snapshot
first — increases as well as decreases. Grep for every writer of the source
variable (`userTranches[..][..][false] +=` as well as `-=`), not just the exit
path the original author was thinking about. Pair it with a ledger-equality
invariant on the thing the snapshot pays out of (escrow == in − out), which is
the class detector.

Corollary (same session): a weight whose denominator is a COUNT of
permissionless objects (assets, listings, vaults) is attacker-controlled —
anyone who can mint the objects can move the weight. Weight by something that
costs real value to produce.

> **Incident (2026-09-27, global senior tranche).** `claimRefill` read
> `userTranches` lazily; `exitVault`/`drawForLiquidation` materialized before
> DECREASING it, but `enterVault` and `requestTrancheUpdate`'s add leg
> increased it with no materialize. A pre-haircut holder who topped up before
> claiming was paid on the inflated balance and drained other claims' escrow
> until an honest claim underflowed. Found only because the new global-senior
> tranche reused the machinery and its first integrator (the q-racing
> Treasury sink) tops up on every crank — the adversarial review asked
> "what else writes this". Fix: `_materializeBeforeMint` + `_epochPaidTotal`
> clamp; negative control pasted in the commit. The same review killed the
> memo's equal-`G/N` weighting (N inflatable by junk onboarding).

### N15 — A lazy read is not fixed until NO lazy branch is left; and a stamp that gates a snapshot is read only when the snapshot is WRITTEN

N14 pinned the snapshot on every WRITE to the source. That was necessary and
not sufficient: the lazy "read the live value on first touch" branch stayed,
and the thing that decided WHETHER to read it — the join stamp — was itself
mutable. Whenever a derived record is gated by a mutable eligibility field,
either record the gated outcome (including "not eligible → 0") at the moment
it is decided, or make the gate immutable. Then delete the lazy branch; a
truncating loop cap (`MAX_EPOCHS_PER_CALL`) on the materializer is the same
bug in slow motion — it must complete or REVERT, with a batch entrypoint to
clear the backlog, and callers that must never revert (a liquidation walk)
get a skip channel, not a revert (N13).

Checklist before shipping any snapshot/cursor code:
1. `grep` every writer of the SOURCE (N14) AND of every field the read is
   gated on (stamps, cursors, flags) — a gate that moves after the fact
   re-opens old records.
2. A cursor may only advance past records that can never change again.
3. The class detector is an EQUALITY against an independently recorded
   ground truth (the handler ghosts each actor's balance at the event), not a
   ledger identity the clamp already guarantees — `escrow == in − out` stayed
   green through a claimant taking a whole epoch from its holders-of-record.

> **Incident (2026-09-28, global senior follow-up O-GS-1/6).** Designing GS
> transfers surfaced a pre-existing Critical on every senior tranche:
> `transferDepositOwnership` materialized the receiver (skipping, without
> recording, the epochs it was absent for) and THEN lowered its join stamp to
> the sender's; `claimRefill` lazily snapshotted those epochs at the
> receiver's current balance. Pre-fix output: a 1,000-share post-haircut
> holder sent one share took `100e18` of a `100e18` epoch
> (`test_transferCannotReopenAbsentEpochs`: "absent at the haircut: nothing:
> 100000000000000000000 != 0"). The inverse (re-entry RAISES the stamp and
> hides the holder's own old epochs) lost holders their refill. The N14 fix
> had been declared the class closure one day earlier; the escrow-ledger
> invariant could not see either (the per-epoch clamp keeps escrow exact
> while redistributing it). Fix: snapshots written only by a complete-or-
> revert materializer that records the stamp's verdict; `claimRefill` reads
> stored snapshots only; detector `claimRefilled == Σ floor(consumed ·
> ghostTrueShare / snapshotShares)` in `GlobalSeniorInvariants`.
>
> Same session, second lesson: both detectors I first wrote PASSED against the
> buggy contracts — one harness could not create the state at all (no debt ⇒
> `0 == 0`), the other rarely reached it by random walk. Run every new
> detector against the reverted contracts and paste the RED; add targeted
> handler actions (here `rejoin`) until it is red.

---

## 5. How a design decision gets made and recorded

The house pattern is **memo → ruling → register**:

1. **Dated design memo** captures the decision *before* code — and is written even
   for a **negative / deferred** decision. Template: `docs/CDPROUTER-DESIGN.md`
   (dated `2026-07-06`, header states "**This is a memo only. No CdpRouter.sol …
   was written**", with a verdict table and a PROPOSAL diff explicitly "not
   applied"). Commit `42630ed` landed it. Writing down a blocked/parked decision is
   the point — the CdpRouter is parked on an authorization-model decision, not lost.
2. **Protocol-owner ruling** — a dated line, e.g. "Protocol owner decision
   2026-07-06: …" (`04ba404` body) or "(user-confirmed 2026-07-02)" (`SPEC_MAP.md`
   Transmuter port-parity note). No ruling → the decision is not yet made.
3. **Register entry** — fold the ruling into the durable record: a
   `KNOWN-BY-DESIGN.md` row, a `SPEC_MAP` `*.port.*` row, or a
   `CAPITAL_LOSS_SURFACE` row, each carrying its dated provenance and canonical
   source. Templates live in **membrane-docs-and-writing**.

House style for all three: `file:line` citations on every load-bearing claim; dated
provenance; tables over prose; blunt severity language; stable IDs never renumbered.

---

## 6. Change classification — which edits trigger which gates

Use this to know your obligations *before* you push. "Fires" = will run and can
fail; "N/A" = not triggered.

| Change type | foundry.yml | drift.yml | lean.yml | PR_CHECKLIST paste | sync-verbose-specs (N6) | CAPITAL_LOSS row (N2) | Other non-negotiables |
|---|---|---|---|---|---|---|---|
| **Contract logic** (material `contracts/*.sol`) | Fires (build known-red §3; test; deploy-sim; coverage) | Fires if file is SPEC_MAP-referenced | Fires **only** if `contracts/lib/Math.sol` | Yes, if SPEC_MAP-referenced | Yes | Yes if it adds a loss-bearing param | N1 if fixing a bug; N4 if PORT-ONLY; N7 if on a de-scoped contract |
| **Views-only / read aggregator** (e.g. FrontendLens, `pendingRewards` views) | Fires (coverage still applies) | Usually N/A (no invariant-bearing logic) | N/A | Usually no | Judgment: new external function is material; a pure read view often is not — declare the call | No (no loss vector) | N4 (these are typically PORT-ONLY) |
| **Docs** (`docs/`, non-canonical) | N/A | N/A | N/A | No | No | No | Use the memo→ruling→register pattern (§5) for decisions |
| **Canonical spec doc** (`AUTONOMOUS_COLLATERAL`, `BAD_DEBT_WATERFALL`, `CAPITAL_LOSS_SURFACE`, `SOLIDITY_PORT_GUIDE`, `SPEC_MAP`) | N/A | Fires if you edit `SPEC_MAP.md` rows | N/A | No | Yes — hook routes to `00-protocol-architecture.md` + cross-check §N refs | Editing this file IS the N2 gate | — |
| **Quint spec** (`specs/quint/**`) | N/A | **Fires** — `diff -r` vs `membrane-core` baseline (see stale-`main` caveat §2) | N/A | Yes if paired with SPEC_MAP change | N/A | No | Solidity Quint tree is downstream of Rust; only `solidity_lift/` may diverge |
| **Lean spec / Math primitive** (`specs/lean/**`, `contracts/lib/Math.sol`) | Fires if `Math.sol` (it's a contract) | Fires if `Math.sol` is SPEC_MAP-referenced | **Fires** (path filter) | Yes if SPEC_MAP-referenced | Yes if `Math.sol` behavior changes | No | Re-run `cd specs/lean && lake build` locally (PR_CHECKLIST) |
| **Deploy scripts** (`script/Deploy*.s.sol`) | **Fires** — deploy-conformance sims are the point | N/A | N/A | No | No | No | Re-run the conformance sim locally before push; a mis-wire fails the PR here (N-wiring incident) |
| **Tests only** (`test/**`) | Fires (test + coverage) | N/A | N/A | No | No | No | N1 regression/detector tests land here |
| **CI / workflow** (`.github/workflows/**`) | The edited workflow re-runs | — | `lean.yml` edits self-trigger | No | No | No | Do not add a size-override to green-wash EIP-170 (§3) |

> **The wiring incident behind the deploy-conformance gate.** `eb6b349` found
> `liqQueue.initialize(cdp)` wired when the **LiquidationEngine**, not the CDP, is
> the real caller of `q.liquidate` — every queue liquidation would revert
> `NotPositionsContract` on mainnet. Invisible to unit tests (each wires its own
> stack). The full-system deploy script (`eba2123`) separately surfaced two missing
> CDT `BURNER_ROLE` grants. That is why the sims run in CI (`b8ed3af`).

---

## 7. Pre-merge self-check (paste and tick)

```
## Change control
- [ ] Branch is <type>/<slug>; merge message is a real "Merge: <summary>" sentence.
- [ ] Commit body lists changes; PORT-ONLY surfaces named (N4); test count stated.
- [ ] Co-Authored-By trailer present, correct model.
- [ ] forge test -vvv green locally; only red in CI is the known EIP-170 build (§3), confirmed.
- [ ] scripts/coverage.sh: line >=95%, branch >=90%.
- [ ] Deploy-conformance sims pass locally if I touched contracts/ or script/.
- [ ] If SPEC_MAP-referenced code changed: PR_CHECKLIST pasted, .qnt updated, Last synced commit bumped.
- [ ] Material contract edit: sync-verbose-specs run OR "Spec-sync skipped: cosmetic" stated.
- [ ] New loss-bearing param: CAPITAL_LOSS_SURFACE row added BEFORE the handler (N2).
- [ ] Fixed a bug: 3 artifacts shipped and wired (N1), not just the fix.
- [ ] Fixed a bug: PASTED the pre-fix RED test output (revert only contracts/, rebuild, run).
      "It would have failed" is not evidence; the failure text with numbers is.
- [ ] Every ledger/balance/denominator invariant is TWO-SIDED, and the test body
      names which direction an attacker profits from (N10). A bound only in the
      safe direction cannot fail.
- [ ] No unproven error-direction claim ("errs safe", "conservative",
      "self-punishing") in any commit body or NatSpec without a test that drives
      the adversarial direction (N10).
- [ ] Retro written to AGENT_BOARD + the relevant skill + memory, and it names
      what I believed that turned out false (N11).
- [ ] New/changed `interface I*` or cross-contract call: classified in
      scripts/selector-conformance.json; `python3 scripts/check-selector-conformance.py` exits 0.
- [ ] Closed a selector defect: its `waivers` entry DELETED (that file is the defect register).
- [ ] New mock standing in for a contracts/ type: a test drives the REAL contract on that path.
- [ ] Value-moving function touched: a test asserts a BALANCE/STATE DELTA, not a return value or emit.
- [ ] New/split `external` mutator on an organ: caller set == who could reach that code BEFORE
      the split (N12); an arbitrary-caller-reverts test exists; permissionless ⇒ register entry
      in `scripts/unguarded-mutators.json` (gate: `scripts/check-unguarded-mutators.py`).
- [ ] Audit pass: read 03-KNOWN-BY-DESIGN.md first (N3); no known-by-design item flagged.
- [ ] .qnt edit: does not diverge from membrane-core baseline except under solidity_lift/.
```

---

## Provenance and maintenance

Volatile facts are date-stamped **as of 2026-07-08** against the dirty working tree
(HEAD `04ba404`). Re-verify each group before relying on it:

| Claim group | Re-verify command |
|---|---|
| EIP-170 sizes / build known-red (§3) | `forge build --sizes 2>&1 | grep 'Cdp\|LtvDisco\|Transmuter\|EIP-170'` (bare shell `|`; basic-regex `\|` alternation — no `-E`, which would make `\|` a literal) |
| Coverage thresholds 95/90 (§2) | `grep -n 'MIN_LINE\|MIN_BRANCH' .github/workflows/foundry.yml` (BRE `\|` alternation; do NOT add `-E`) |
| Deploy-sim sender + scripts (§2, §6) | `grep -n 'forge script\|--sender' .github/workflows/foundry.yml` |
| drift.yml stale-`main` checkout (§2) | `sed -n '22,44p' .github/workflows/drift.yml` (confirm no `ref:` + `continue-on-error`) |
| Quint parity subtrees (§2) | `sed -n '45,71p' .github/workflows/drift.yml` |
| lean.yml path filter (§2) | `sed -n '4,8p' .github/workflows/lean.yml` |
| certora push-only + secret gate (§2) | `sed -n '3,9p;24,32p' .github/workflows/certora.yml` |
| check_drift Part 1/Part 2 logic (§2) | `sed -n '1,12p;87,103p' specs/scripts/check_drift.sh` |
| CAPITAL_LOSS row-before-handler (N2) | `grep -ni 'before writing\|design review' specs/CAPITAL_LOSS_SURFACE.md specs/README.md` (catches both CAPITAL_LOSS_SURFACE.md:129 and README:233 — the latter's markdown-bold `**before** writing` won't match a bare `BEFORE`, but "design review" is unique to it) |
| KNOWN-BY-DESIGN register (N3, N7) | `sed -n '1,10p;45,81p' audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` |
| bug-to-hardening 3 artifacts (N1) | `sed -n '148,176p' .claude/skills/formal-verification/SKILL.md` |
| mutation-sandbox safety (N5) | `sed -n '1,22p' scripts/mutation-sandbox.sh` |
| spec-sync hook routing (N6) | `sed -n '44,64p' .claude/hooks/check-spec-sync.sh` |
| commit/merge conventions (§1) | `git log --merges --oneline -15` ; `git log -1 --format=%B e1fda69` |
| Rust source-of-truth SHA | `head -8 specs/SPEC_MAP.md` (sentinel `c87c2ff…` = membrane-core `new-age-cdp` tip) |
