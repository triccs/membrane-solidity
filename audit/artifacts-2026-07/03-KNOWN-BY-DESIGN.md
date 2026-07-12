# Known-By-Design Register — DO NOT re-flag

Read this **before** every audit pass. These are intentional design decisions, port-spec changes, or
documented interim states. Flagging them as bugs wastes a review cycle and erodes trust in the report.
Sourced from `specs/` canonical docs, the parity trail, and prior audit resolutions.

Each entry: **what looks wrong → why it's intentional → canonical source.**

## Bad-debt waterfall (LiquidationEngine / Cdp / Transmuter)

- **No MBRN debt auction on bad debt.** The port uses a `reserve → disco → junior → senior` cascade,
  NOT the Rust MBRN-auction model. The senior haircut is refilled from *future revenue* via a
  per-epoch claim ledger that **excludes new entrants**. → This is the canonical port design.
  Source: `specs/BAD_DEBT_WATERFALL.md`. (Don't flag "missing MBRN auction" or the senior-refill
  mechanism.)
- The `debtAuction` sink in LiquidationEngine exists but the **canonical deployment should not wire
  it**. (The *double-booking* risk if multiple sinks ARE wired is a real finding — see M2 — but the
  presence of the unused hook is by design.)

## Transmuter (PSM model)

- **Tranche capital IS the swap inventory.** The B-2/P-19 "siphon" framing is wrong by design intent:
  it's a PSM. Only `seniorRefillEscrow` is reserved from swaps. Composition is steered by
  **deposit-gating** (`cdt_target_ratio` + alignment), never by reserving stake. → Don't flag
  "swaps consume tranche capital" or "tranche capital used as swap inventory."
  Source: `Transmuter-parity.md`, P-19 (2026-07-02) inline comment at `Transmuter.sol:1425-1428`.
- **⚠ Nuance (this pass, C6):** the escrow *reservation itself* being applied to only ONE of three
  withdrawal branches (`CDT` yes; `PROPORTIONAL`/`PAIRED`-fallback no) IS a real bug. The design says
  "reserve `seniorRefillEscrow` from all outflows"; the code only does it in the CDT branch. That
  inconsistency is a finding, not the by-design PSM behavior. Keep the distinction.

## Founder economics (PORT-ONLY — exist only in membrane-solidity)

- **9% proportional founder vest** (`Vesting.sol`) + **1% revenue skim** (RevenueDistributor
  STEP D-2.5 → `FounderRevenue.sol`). These have **no Rust counterpart** and are intentional port
  additions. → Parity audits must NOT flag them as drift. Source: `project_founder_vest_port_only`.

## LtvDisco / Oracle route selection

- Permissionless asset onboarding + stake-weighted oracle-route voting (top-5 active set) is the
  intended autonomous-collateral model. Source: `specs/AUTONOMOUS_COLLATERAL.md`. (The *stale-vote-
  after-unstake* gap M6 and *spot-liquidity ranking* H12 are real bugs within that model, not
  objections to the model.)

## Governance (interim Phase-C stand-in)

- `Governance.sol` currently accepts **caller-supplied voting power / total stake** because Staking
  integration isn't wired yet (`stakingVotingPower` is set but unread). Code comments frame this as a
  deliberate interim state. → It IS a complete bypass primitive as written (C7); the *caveat* is that
  it may not be deployed live. Don't report it as a surprise, but DO gate deployment on wiring real
  stake reads. Verify current deployment status before rating.

## Liquity-inherited precision patterns (LiqQueue)

- Scale-factor "scale-rot" that can zero an unclaimed bid across two `SCALE_FACTOR` bumps
  (`LiqQueue.sol:966-991`) is inherited from Liquity's `S`/`P` scalable pool and explicitly annotated
  `OG_LIQUITY_REF`. → Known accepted precision pattern; only worth noting if a change amplifies bump
  frequency (see L14/C3 interaction).

## Parity gaps are tracked elsewhere — not security findings

- Missing-port items (e.g. per-position interest accrual completeness vs Rust `rates.rs`,
  `execute_transmute` coverage) are catalogued in `audit/PARITY-README.md` and the `*-parity.md`
  set. This artifact folder is **security** (bugs in code that IS present), not coverage. Don't
  duplicate parity findings here.

## Intentionally unwired / dead code (not bugs, but don't build on them)

- `DenomResolver`, `DecimalNormalizer` — present but not imported by live paths (confirmed via grep).
  Latent issues (L9, L12) matter only once wired.
- `Cdp.freezeTimer` (L4), `Acquisition.claim` mint path (Info), `Vesting` clawback burn (part of C5) —
  dead/removed by prior stream reverts. Fails-open where relevant; noted so you don't assume the
  protection is active.

- **Staking contract is NOT IN USE (protocol owner, 2026-07-06)** — it earns nothing in the port.
  `Staking.depositFee` has no production caller (RevenueDistributor never references Staking; revenue
  routes junior/senior/disco/reserve + founder skim only) and `claimRewards` (`Staking.sol:402-416`)
  computes/emits but transfers nothing while consuming `lastIdx` accrual. Both are dead surface, not
  bugs — do NOT flag staking revenue as parity drift, and don't build on the fee-accrual machinery.
  The `pendingRewards*` views (branch `frontend-support-views`) correctly return 0 against this.
  Full analysis: `docs/STAKING-REWARDS-PAYOUT-GAP.md` on that branch.

- **Position operators + owner-targeted payouts (owner-approved, 2026-07-06)** — PORT-ONLY periphery
  enablement, no Rust counterpart: `Cdp.positionOperator` mapping + `setPositionOperator` +
  `_authorizedFor` gate on `withdraw`/`increaseDebt` (both overloads), with CDT mint / collateral
  send / `DebtIncreased`/`Withdraw` events retargeted `msg.sender` → `p.owner` (behavior-identical
  for direct owners; removes router custody). Consumed by `contracts/periphery/CdpRouter.sol`
  (stateless, permit-or-allowance, `_assertNoResidual`). Do NOT flag as parity drift.
