---
name: membrane-port-semantics
description: >
  Orientation layer for the CosmWasm/Rust → Solidity port of Membrane: the
  source-of-truth policy (which Rust ref is canonical, when the Quint SPEC wins
  over Rust), the 4 Quint→Solidity translation rules with their grep
  counterchecks, the PORT-ONLY register (surfaces with NO Rust analogue that are
  exempt from parity audits), how parity is gated in 3 layers, and the known
  parity history. Load this WHEN: porting a Rust/CosmWasm handler to Solidity;
  deciding whether a Solidity divergence from Rust is a bug or intended;
  answering "does the Solidity match the Rust?", "which membrane-core branch is
  canonical?", "is this PORT-ONLY?", "why does the port do X but the Rust does
  Y?"; reviewing a port PR; touching SPEC_MAP.md port rows or check_drift.sh;
  wiring a cross-organ read; or seeing caller-supplied prices / a state mutation
  with no token transfer. It orients you to the doc of record
  (specs/SOLIDITY_PORT_GUIDE.md) and hands off to the right sibling skill for
  the actual audit.
---

# membrane-port-semantics

Membrane is a CDP-based stablecoin protocol originally written as CosmWasm/Rust
contracts (the "membrane-core" repo). This repo, `membrane-solidity`, is a
**port** of that protocol to Solidity/EVM. A "port" here does not mean a
line-by-line transliteration — the port target is a **Quint state-machine spec**
(`specs/quint/`, an Informal-Systems formal spec language) re-derived from the
Rust, and the Rust is consulted as source-of-truth only where Quint doesn't
model the behavior.

This skill is the **orientation layer** for that translation. It tells you the
rules, the exemptions, the gates, and the history. It does NOT replace the doc
of record — **`specs/SOLIDITY_PORT_GUIDE.md` is canonical** for the primitive
mapping, the 4 translation rules, and the 6-step verification workflow. When
this skill and that guide disagree, the guide wins; fix this skill.

## When NOT to use this skill

- **Actually running a parity/coverage audit** (missing handlers, silently-fixed
  Rust bugs, divergent semantics) → use the global **`port-parity-audit`** skill.
  This skill orients you to it; it does the audit.
- **General architecture / organ map / wiring graph** → **`membrane-architecture-contract`**.
- **A pure EVM security audit** (reentrancy, ERC20 quirks, MEV) → **`evm-defi-audit`** (repo-local).
- **How a change is classified/gated/merged** → **`membrane-change-control`**.
- **Keeping `specs/verbose/0[0-4]-*.md` in sync after an edit** → **`sync-verbose-specs`** (repo-local).
- **The formal-verification stack status** (Lean/Quint/Certora/Halmos) → **`formal-verification`** (repo-local).

All commands below run from repo root `/Users/EBmic/membrane-solidity` unless
stated otherwise. Volatile facts are dated `as of 2026-07-08`; re-verify with the
commands in **Provenance and maintenance** at the end.

---

## 1. Source-of-truth policy (owner ruling, 2026-07-08 — bake this in)

There are **three non-identical "Rust source of truth" states on disk right now**.
Getting this wrong routes an entire port decision against the wrong code. The
ruling resolves the ambiguity:

| Candidate | What it is | Canonical? |
|---|---|---|
| `membrane-core` branch **`new-age-cdp`**, tip `c87c2ff70035603998fdb9d7d77d07b68339d8df` | The branch with all recent Rust work (last commit 2026-04-03) | **YES — this is the parity target.** |
| `membrane-core` branch **`main`** | ~11 months stale (last commit 2025-08-07 "MM-Swap Contract addition") | **NO.** Do not compare against it. |
| `membrane-core`'s **dirty uncommitted working tree** | In-flight/orphaned edits with Apr–Jun 2026 mtimes (e.g. a `system_discounts` rewrite; re-adds `MANAGER_PERFORMANCE` storage that `OPEN_QUESTIONS.md` #2 assumes deleted) | **NO. Never treat as canonical.** |

**Where the SPEC wins over the Rust:** the Quint spec work (`specs/quint/`)
deliberately amended some behavior. Where a `specs/SPEC_MAP.md` amendment or a
`specs/quint` module **explicitly** diverges from the Rust, **the SPEC wins**.
The Rust is source-of-truth only for behavior the Quint spec does not model —
this precedence rule is stated inline at `contracts/Transmuter.sol` (search
`Quint` around the `execute_transmute` port note). So the precedence ladder is:

> **Quint spec (where it explicitly amends) > membrane-core `new-age-cdp` tip > (main and dirty tree: never).**

### The `c87c2ff…` double meaning — do not be confused by it

`specs/SPEC_MAP.md:7` defines the literal string
`c87c2ff70035603998fdb9d7d77d07b68339d8df` as a **sentinel** meaning "this row
was authored before the first sync pass; set it to the current `HEAD` once the
organ's Quint module is reviewed end-to-end." **By coincidence that exact hash is
also `new-age-cdp`'s current tip** (verified: `git -C /Users/EBmic/membrane-core
rev-parse new-age-cdp` → `c87c2ff…`). So a `c87c2ff…` in a `Last synced commit`
cell means BOTH "never formally synced" AND "conceptually anchored to
new-age-cdp's tip." Treat any Rust `file:line` citation on such a row as
**unverified against the live Rust** until someone re-walks it. Do not read the
sentinel as evidence of a completed sync.

### KNOWN OPEN CI ISSUE — flag it, do NOT silently "fix" it

`.github/workflows/drift.yml` checks out membrane-core with **no `ref:`**
(`actions/checkout@v4`, `repository: …/membrane-core`, `fetch-depth: 1`). With no
ref this resolves to the remote's **default branch = `origin/main`** (verified:
`git -C /Users/EBmic/membrane-core symbolic-ref refs/remotes/origin/HEAD` →
`refs/remotes/origin/main`). **So CI's automated parity/drift gate compares the
port against the 11-month-stale `main`, not `new-age-cdp`.** This is a real,
open, human-decision issue (should `drift.yml` be re-pointed to `new-age-cdp`?
is the `new-age-cdp`/"Membrane V3" pivot even meant to feed the port?). Per the
owner ruling: **flag it; do not route around it or unilaterally re-point the
checkout.** Re-pointing CI is a change-control decision — see `membrane-change-control`.

Note: the two repos' `specs/` trees (Quint/Lean/canonical docs) are **manually
mirrored, byte-identical** between `main` and `new-age-cdp` and between the two
repos — they are NOT symlinked or submoduled, so an edit in one does not
propagate. The `drift.yml` "Quint baseline-tree parity" step exploits this: it
`diff -r`s `membrane-core/specs/quint/{lib,organs,shared,infrastructure,compositions,tests}`
against this repo's copies and fails on any divergence, while allowing
`specs/quint/solidity_lift/` to exist ONLY on the Solidity side.

---

## 2. The 4 translation rules (distilled — the guide is canonical)

The Quint spec is a **state-machine abstraction**. It elides three categories of
effect that EVM contracts MUST wire inline. Missing them was the source of the
highest-severity bugs in the 2026-05-10 internal audit (**5 "compute-but-no-transfer"
+ 2 "caller-supplied oracle inputs"** across CDP and LiquidationEngine). Full
text: `specs/SOLIDITY_PORT_GUIDE.md:42-75`.

| # | Quint shape | Wrong port | Right port | Grep countercheck |
|---|---|---|---|---|
| **1** | `Msg_BankSend` / `Msg_Tokenfactory_Mint` / `_Burn` pushed on `msg_queue` | mutate state, no transfer/mint/burn | mutate state **+** inline `Tokenfactory.send/pull` / `mint` / `burnFrom` in the same fn | `grep -c 'Msg_BankSend\|Msg_Tokenfactory' specs/quint/organs/<organ>.qnt` vs `grep -c 'safeTransfer\|safeTransferFrom\|Tokenfactory\.\|mint\|burn' contracts/<Organ>.sol` — action counts must reconcile |
| **2** | action signature accepts `prices: List[(Denom,Price)]` (or `elapsed`) as a **parameter** | expose `uint256[] prices` on the external fn | remove the param from the EXTERNAL signature; call `oracle.getPrice(denom)` inline (`_resolvePrices()`); helpers in `lib/*` may still take prices internally | `grep -rnE 'uint256\[\] (calldata|memory) prices|priceDenoms\[' contracts/` (bare `|` alternation because of `-E`) — **any hit on an external function is a CRITICAL attack surface** (attacker quotes price=0 or price=max) |
| **3** | `deps.querier.query_wasm_smart(...)` cross-organ read (`tranche_balance`, `current_ltv`, …) | inline ad-hoc call, or silent no-op on unset callee | interface declared in `contracts/interfaces/IPhaseD.sol`; callee stored as settable field default `address(0)`; **default-zero must REVERT** when the read is safety-critical; only best-effort/UI reads (e.g. points balance) may no-op | `grep -n 'IPhaseD' contracts/<Organ>.sol`; confirm safety-critical reads revert on unset sink, not return 0 |
| **4** | `pending_reply: Option[…]` + N reply actions (CosmWasm SubMsg-reply chain) | storage flag + N external functions | ONE `external` entrypoint + `_step1_*`…`_stepN_*` **private** callees in order; the propagation struct (`LiquidationPropagation`, `WithdrawPropagation`, …) lives in **MEMORY**, passed between callees, not storage. EVM is synchronous; the flag is unnecessary | `grep -n '_step[0-9]' contracts/<Organ>.sol`; propagation struct should be `memory`, not a storage `Item` |

> **Copy the grep counterchecks from the RAW markdown**, not a rendered table:
> the BRE alternations (`\|` in Rules 1/3/4) are correct as written raw, but a GFM
> renderer strips the backslash so a rendered-copy `|` matches nothing and the
> "counts must reconcile" check passes vacuously (a false green).

**Rule-of-thumb tripwire:** if a port introduces (a) caller-supplied prices, (b)
an accounting mutation with no matching transfer, or (c) a permissionless
time-input (`elapsed`), a translation rule is broken — the parity audit will
catch it. These correspond to the audit's Rule-1/Rule-2 bug classes (§4). Note
the count above (**5 + 2**) is verbatim-faithful to `SOLIDITY_PORT_GUIDE.md:46`,
which wins per this skill's own precedence; the `audit/PARITY-README.md` "Bug
class summary" is the *consolidated* security pass and counts MORE sites — Class A
= 8 "compute-but-no-transfer" across Cdp/Auction/LiqQueue/LiquidationEngine, Class B
= 5 oracle/time — so use PARITY-README's 8+5 as the remediation-site list, not 5+2.

### Primitive-mapping table highlights (full table: `SOLIDITY_PORT_GUIDE.md:15-40`)

| CosmWasm | Solidity | Trap |
|---|---|---|
| `SubMsg::reply_on_success` + reply handler | synchronous external call + state update in the same tx; the "reply" is just the fn returning | do not model a reply as async |
| `SubMsg::reply_on_error` (no-op success) | `try { external() } catch { /* graceful */ }` | e.g. `BAD_DEBT_REPLY_ID = 8` in the Liq Engine |
| `Decimal` (10^18 fixed-point) | `uint256` with explicit `1e18` scale | Liq-Queue pro-rata math is precision-sensitive |
| `Uint128` | `uint128` (or `uint256` with overflow guard at boundaries) | |
| `cw_storage_plus::Map<(K1,K2),V>` | nested `mapping(K1 => mapping(K2 => V))` | tuple keys |
| `Option<T>` | `T value; bool isSet;` struct **or** sentinel (`address(0)`) | |
| `Tokenfactory` denom | a deployed `IERC20` token contract | Cosmos-only primitive; no direct EVM analogue |
| `TripCircuitBreaker` (permissionless in Cosmos) | keep permissionless on EVM (keepers) | |

---

## 3. The PORT-ONLY register (exempt from parity audits)

**PORT-ONLY** = a surface that exists in the Solidity port with **no Rust
analogue**. These MUST NOT be flagged as parity drift, and they MUST be tagged as
port-only **at introduction** (a `*P.port.*` SPEC_MAP row with a
`<pending-init-sync>` sha, and/or a KNOWN-BY-DESIGN register entry). The
`<pending-init-sync>` sha is what keeps these rows out of the Rust-drift pass
(§4, Part 1) while still being guarded for file-existence (§4, Part 2).

| PORT-ONLY surface | What / why | Anchor |
|---|---|---|
| **Founder vest** (9% supply-proportional, 4-year) | Rebase-at-claim proportional vest against `totalSupply − founderMinted` basis; permissionless `finalizeFounderVest` crank freezes the entitlement at the 4-year mark | `contracts/Vesting.sol` (`founderVestStart`, `founderVestFinalized`, `finalizeFounderVest`); SPEC_MAP `VS.port.founder_*` rows |
| **Founder revenue skim** (1% of gross) | RevDist STEP D-2.5: 1% off-the-top pre-split skim, strict-`<` auto-expiry at `founderVestStart + 4y`, swept to a minimal owned vault | `contracts/RevenueDistributor.sol` `founder_skim`; `contracts/FounderRevenue.sol`; SPEC_MAP `RDP.port.founder_skim` |
| **`positionOperator` + `CdpRouter`** | Per-position operator approvals (`positionOperator[owner][op]`) enabling a stateless periphery router; owner-approved 2026-07-06 | `contracts/Cdp.sol:538-547,1030-1042`; `contracts/periphery/CdpRouter.sol` |
| **ERC-2612 permit path** | `CdpRouter` probes `permit(...)` via try/catch, falls back to allowance; CDT gains `ERC20Permit` on the `frontend-support-views` branch (W3) | `contracts/periphery/CdpRouter.sol:29-34,58-78` |
| **`FrontendLens`** | Read-only aggregator over public views, no state | `contracts/lens/FrontendLens.sol` |
| **Multicall3 etch** | anvil/local-only helper that etches canonical Multicall3 runtime bytecode at `0xcA11…CA11` (mainnet already has it) | `script/DeployLocalExtras.s.sol` |
| **Revenue-stops + global recap waterfall** | Two documented PORT DIVERGENCES from the Rust bad-debt cascade — see below | `specs/BAD_DEBT_WATERFALL.md` |
| **`ORH.*` / `QG.*` (oracle-route + quote governance)** | Disco-voted V3-route oracle hardening; no Rust origin ("IMPLEMENTED and ON BY DEFAULT") | SPEC_MAP `ORH.*`, `QG.*`; `specs/ORACLE_ROUTE_HEALTH.md` |
| **`DV.port.*` (deployment-vault port rows)** | ERC4626 deployment vaults + adapters, upgrade-delay, conformance probe | SPEC_MAP `DV.port.*`; `contracts/vaults/` |
| **`TRP.port.*` (Transmuter escrow-only bound, composition target)** | Escrow-only swap bound + `setCompositionTarget` — the PSM composition-steering model | SPEC_MAP `TRP.port.*`; `contracts/Transmuter.sol` |

**Bad-debt waterfall — the two named PORT DIVERGENCES** (canonical:
`specs/BAD_DEBT_WATERFALL.md`, which explicitly *supersedes*
`membrane-core/docs/bad-debt-handling.md` for porting):

1. **Revenue stops** (★ steps 2/4/6): before each *capital* tranche is touched,
   the port first drains and burns that tranche's pending epoch revenue. This
   turns the Rust's 5-step cascade into an 8-step interleave. No Rust parity.
   (`BAD_DEBT_WATERFALL.md:13-18, §0.5`.)
2. **Global largest-first recap** (§5.2): the senior haircut is refilled from
   future revenue via `RevenueDistributor.distribute()` →
   `Transmuter.refillLargestFirst(amount)`, **largest-hole-first, protocol-wide**,
   instead of the Rust's per-asset refill. Auto-resumes when
   `totalOutstandingHole == 0`. No Rust parity. (`BAD_DEBT_WATERFALL.md:20, §5.2`.)

> Also note (this cuts the OTHER way): `Transmuter.assignBadDebt` in the port
> ADDS an `onlyCdp` auth that the Rust lacks — i.e. the **port FIXES a Rust
> security bug**. That is a divergence you should surface as "backport to Rust,"
> not silence. A port that silently fixes a source bug is exactly what the
> `port-parity-audit` skill exists to flag.

---

## 4. How parity is checked — three layers

Run the cheap mechanical gate first; escalate to trace then judgment only for
what it cannot see.

### Layer 1 — Mechanical (CI-cheap, deterministic)

- **`specs/scripts/check_drift.sh`** (two parts). Run locally with:
  ```
  DRIFT_BASE=master bash specs/scripts/check_drift.sh
  ```
  (Use `DRIFT_BASE=origin/main` or your PR base as appropriate; default is
  `origin/main` per `check_drift.sh:37`.)
  - **Part 1 — Rust-drift gate:** for each SPEC_MAP row, fails only if BOTH (a)
    the referenced Rust file's last-commit hash ≠ the recorded `Last synced
    commit` AND (b) the PR diff touches that file. Rows with a
    `<pending-init-sync>` sha are **skipped** (this is how PORT-ONLY rows opt out).
  - **Part 2 — Solidity-existence gate:** for each row citing a `.sol` file,
    verifies the file exists and any cited line range is within `wc -l`. Fails
    `SOLIDITY MISSING` / `SOLIDITY OUT-OF-RANGE`. **This is the live port-parity
    gate for Solidity-only rows.**
  - **History trap:** this script had a quote-parsing bug (`echo "$cell" | xargs`
    choked on apostrophes, dying under `set -e` before Part 2 ran) — fixed by
    replacing it with a pure-parameter-expansion `trim()` (`check_drift.sh:21-26`).
    Before that fix the port-parity gate was **silently dormant and had never
    actually executed.** Do not reintroduce shell-word parsing of cells.
- **Quint baseline-tree parity** (`drift.yml`'s second job): `diff -r` of the six
  shared Quint subtrees between the two repos (see §1). Reproduce locally by
  diffing `specs/quint/{lib,organs,shared,infrastructure,compositions,tests}`
  against `membrane-core/specs/quint/…`.

### Layer 2 — Trace (differential replay)

- Fixtures are **ITF JSON traces** generated from the Quint spec and replayed
  through the Solidity via `test/differential/*.t.sol` (e.g.
  `CdpTraceReplay.t.sol`, `LtvDiscoTraceReplay.t.sol`).
- The generator **lives in the sibling repo**, not here:
  `/Users/EBmic/membrane-core/specs/scripts/gen_traces.sh`. **PATH TRAP:** it
  hardcodes `SOLIDITY_ROOT="${SOLIDITY_ROOT:-/Users/EBmic/membrane-solidity}"`
  and writes to `${SOLIDITY_ROOT}/test/differential/traces/`. If your checkout of
  this repo is anywhere other than `/Users/EBmic/membrane-solidity`, you MUST set
  `SOLIDITY_ROOT` explicitly or it will silently write to the wrong tree.
  `gen_traces.sh` does **not** exist under this repo's `specs/scripts/` — a
  downstream status doc that cites `specs/scripts/gen_traces.sh` as a local path
  is stale; the real path is the membrane-core one above (verified as of
  2026-07-08).

### Layer 3 — Judgment (the manual/agent audit)

Mechanical + trace gates cannot catch **missing handlers**, a **silently-fixed
source bug**, or **divergent semantics** where both sides typecheck. For those,
run the global **`port-parity-audit`** skill against a specific contract pair
(Solidity ↔ `new-age-cdp` Rust). That skill is the coverage/parity method; this
skill just tells you which Rust ref to point it at (§1) and what to exempt (§3).

---

## 5. Known parity history — the 4 catastrophic gaps of 2026-05-10

`audit/PARITY-README.md` (undated in the doc itself; the **2026-05-10** parity
pass is dated in the sibling `audit/M1-Cdp-Transmuter-reaudit.md:4` /
`M2-…-parity-recheck.md:4` — PARITY-README's own last commit is 2026-06-10)
enumerates four "catastrophic
gaps" — entire feature sets that were MISSING from the port at that time (tests
passed only because they exercised the implemented surface). **This document is
HISTORICAL; do not cite it as current state.** Their closure is tracked in the
**M1/M2 re-audit docs** (also 2026-05-10, post-remediation re-walks):

| # | Gap (as of 2026-05-10) | Rust source | Closure tracked in |
|---|---|---|---|
| 1 | `Transmuter.execute_transmute` (the CDT↔paired 1:1 swap engine) not ported | `membrane-core/contracts/transmuter/src/contract.rs` (`execute_transmute`) | `audit/M1-Cdp-Transmuter-reaudit.md`, `audit/M2-Cdp-Transmuter-LtvDisco-parity-recheck.md` |
| 2 | CDP per-position interest accrual unimplemented (`RateSegment.rate` hard-`0`) | `membrane-core/contracts/cdp/src/rates.rs` | `audit/M1-Cdp-Transmuter-reaudit.md`, `audit/M2-Cdp-Transmuter-LtvDisco-parity-recheck.md` |
| 3 | RevenueDistributor doesn't route junior/senior tranche credits | `membrane-core/contracts/revenue-distributor/src/` | `audit/M1-LE-LiqQueue-RevDist-reaudit.md`, `audit/M2-Auction-LE-LiqQueue-RevDist-Staking-Oracle-parity-recheck.md` |
| 4 | LtvDisco missing 7 Rust handlers (`updateDeposit`, `addDepositTokenRevenue`, `setAffiliate`, `cleanManagerFee`, `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`, queue-creation pair) + simplified `claimRevenueForUser` | `membrane-core/contracts/ltv_disco/src/execute.rs` | `audit/M1-LtvDisco-Auction-reaudit.md`, `audit/M2-Cdp-Transmuter-LtvDisco-parity-recheck.md` |

The M1/M2 docs use status classes **CLOSED / PARTIAL / OPEN** (M2 header
scoreboard). Spot-checks as of 2026-07-08 corroborate substantial closure — e.g.
`Transmuter.sol` now implements `transmute()`, and `RevenueDistributor.sol`
computes and routes `juniorPortion`/`seniorPortion` via
`creditJuniorRevenue`/`refillSeniorClaim`/`creditSeniorRevenue` — but **formal
retirement of the PARITY-README framing is a human/maintainer decision**, not
something to assert from a code spot-check. Treat any specific "gap N is closed"
claim as requiring the M-doc's own CLOSED verdict, and note that the current
security/parity state-of-record is `audit/artifacts-2026-07/` (2026-07-05), not
the 2026-05-10 PARITY-README.

---

## 6. Explicitly excluded Rust surface (do NOT port; do NOT flag as a gap)

Per `specs/README.md:36-41`, these Rust contracts are **out of scope** — their
absence from the Solidity port is intentional, not a parity gap:

- **`emissions-voting`** (user instruction).
- **`stability-pool`, `stability-pool-vault`** — legacy per `membrane-core/docs/CDP_MODULAR_PARITY.md:163,422` (this file lives in the **Rust** repo, not membrane-solidity; the relative path is inherited from `specs/README.md:38`, a pre-existing README issue).
- **Gaming/experimental contracts:** `rps-engine`, `tournament`, `race-engine`,
  `racing-revenue`, `mars-*`, `byte-minter`, `car`, `vol-earn-vault`,
  `stable-earn-vault`, `range-bound-lp-vault`, `yield-arb`, `launch`,
  `neutron_launch`, `managed-market`, `market-manager`, `mm_*`, `neutron-oracle`,
  `liquidity_check`, `track-manager`.

Caveat from the README itself: "If any of the 'excluded' contracts turns out to
be production, move it back in and add a SPEC_MAP row." Many of these live ONLY
on `new-age-cdp` (the "Membrane V3" pivot). **Whether that pivot is ever meant to
feed the Solidity port is an open human question** (see §1's CI issue) — if the
answer becomes "yes," the port's scope changes materially. Do not assume it in
either direction.

---

## Provenance and maintenance

Rulings are dated **2026-07-08**; verified against the working tree at
`04ba404` (dirty). Re-verify per claim group:

| Claim group | Re-verification command |
|---|---|
| `new-age-cdp` tip is still `c87c2ff…` (parity anchor) | `git -C /Users/EBmic/membrane-core rev-parse new-age-cdp` |
| membrane-core default branch is still `main` (the CI-checkout target) | `git -C /Users/EBmic/membrane-core symbolic-ref refs/remotes/origin/HEAD` |
| `drift.yml` still checks out core with no `ref:` | `grep -n -A3 'membrane-core' .github/workflows/drift.yml` |
| The 4 translation rules + primitive table (doc of record) | `sed -n '13,75p' specs/SOLIDITY_PORT_GUIDE.md` |
| SPEC_MAP sentinel wording + `<pending-init-sync>` PORT-ONLY rows | `sed -n '1,10p' specs/SPEC_MAP.md`; `grep -n '<pending-init-sync>' specs/SPEC_MAP.md` |
| PORT-ONLY surfaces still present | `grep -n 'positionOperator' contracts/Cdp.sol`; `grep -n 'finalizeFounderVest' contracts/Vesting.sol`; `ls contracts/lens contracts/periphery script/DeployLocalExtras.s.sol` |
| Bad-debt PORT DIVERGENCES | `grep -n 'PORT DIVERGENCE' specs/BAD_DEBT_WATERFALL.md` |
| `check_drift.sh` two-part gate + trim fix | `sed -n '1,45p' specs/scripts/check_drift.sh` |
| `gen_traces.sh` sibling-repo path + `SOLIDITY_ROOT` trap | `grep -n 'SOLIDITY_ROOT' /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh` |
| The 4 catastrophic gaps + M1/M2 closure docs | `sed -n '22,58p' audit/PARITY-README.md`; `ls audit/M1-*.md audit/M2-*.md` |
| Excluded Rust surface | `sed -n '36,41p' specs/README.md` |

**Doc-of-record hierarchy this skill must never contradict:**
`specs/SOLIDITY_PORT_GUIDE.md` (translation rules, workflow) > `specs/SPEC_MAP.md`
(invariant→source index + PORT-ONLY rows) > `specs/BAD_DEBT_WATERFALL.md` /
`specs/AUTONOMOUS_COLLATERAL.md` / `specs/ORACLE_ROUTE_HEALTH.md` (per-mechanism
canonical) > `audit/artifacts-2026-07/` (current parity/security state) >
`audit/PARITY-README.md` + M1/M2 (historical). If any of these change, update
this skill; never route around the drift gates, the PR checklist, or
change-control.
